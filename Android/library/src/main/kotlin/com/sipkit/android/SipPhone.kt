package com.sipkit.android

import android.content.Context
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

enum class Transport { TLS, UDP }
enum class Codec { OPUS, PCMU, PCMA }
enum class Dtmf { RTP, INFO }
enum class Registration { UNREGISTERED, REGISTERING, REGISTERED, FAILED }
enum class Phase { INCOMING, DIALLING, RINGING, CONNECTING, ACTIVE, RECOVERING, ENDING, ENDED, FAILED }
enum class EndReason { LOCAL, REMOTE, DECLINED, ANSWERED_ELSEWHERE, CANCELLED, FAILURE }

/** One account per phone. No generated toString containing credentials. */
class SipAccount(
    val username: String,
    internal val password: String,
    val domain: String,
    val transport: Transport = Transport.TLS,
    val port: Int = if (transport == Transport.TLS) 5061 else 5060,
    val host: String = domain.removeSurrounding("[", "]"),
    val codecs: List<Codec> = listOf(Codec.OPUS, Codec.PCMU, Codec.PCMA),
    val dtmf: Dtmf = Dtmf.RTP,
    val userAgent: String = "SIPKit/0.1",
    val transactionTimeoutSeconds: Int = 32,
    val legacyTlsContact: Boolean = false,
    val sendOnlyKeepAlive: Boolean = false,
) {
    init {
        require(username.isNotBlank() && domain.isNotBlank() && host.isNotBlank())
        require(port in 1..65535 && transactionTimeoutSeconds in 1..300)
        require(codecs.isNotEmpty() && codecs.distinct().size == codecs.size)
        require(!legacyTlsContact || transport == Transport.TLS)
    }
}

data class SipCall(
    val id: UUID, val dialogID: String, val remoteURI: String, val displayName: String,
    val outgoing: Boolean, val phase: Phase, val localHeld: Boolean, val remoteHeld: Boolean,
    val status: Int, val endReason: EndReason?,
)

sealed interface SipEvent {
    data class CallChanged(val call: SipCall) : SipEvent
    data class RegistrationChanged(val state: Registration, val status: Int, val callID: String) : SipEvent
    data class Media(val id: UUID, val codec: Codec?) : SipEvent
    data class Packets(val id: UUID, val sent: Long, val received: Long) : SipEvent
    data object AudioError : SipEvent
    data object Disconnected : SipEvent
}

class SipException(message: String, val status: Int) : Exception(message)

/** Retain until sign-out. The host owns notification, Telecom, routing and audio focus. */
class SipPhone private constructor(private val audio: CallAudio) {
    private val id = sequence.incrementAndGet()
    private val pending = ConcurrentHashMap<Long, CompletableDeferred<Unit>>()
    private val lifecycle = Mutex()
    private var closed = false
    private val audioQueue = Executors.newSingleThreadExecutor()
    private var audioToken = 0L
    private val currentCalls = MutableStateFlow<List<SipCall>>(emptyList())
    private val state = MutableStateFlow(Registration.UNREGISTERED)
    private val stream = MutableSharedFlow<SipEvent>(extraBufferCapacity = 256,
        onBufferOverflow = kotlinx.coroutines.channels.BufferOverflow.DROP_OLDEST)

    val calls = currentCalls.asStateFlow()
    val registration = state.asStateFlow()
    val events = stream.asSharedFlow()

    companion object {
        private val sequence = AtomicLong()

        @Synchronized private fun instance(context: Context): UUID {
            val file = File(context.noBackupFilesDir, "sipkit-instance")
            File(context.noBackupFilesDir, "sipkit-instance.lock").outputStream().channel.use { channel ->
                channel.lock().use {
                    if (file.exists()) return UUID.fromString(file.readText())
                    val id = UUID.randomUUID()
                    val tmp = File.createTempFile("sipkit", ".tmp", context.noBackupFilesDir)
                    try {
                        tmp.writeText(id.toString())
                        android.system.Os.rename(tmp.path, file.path)
                        return id
                    } finally { tmp.delete() }
                }
            }
        }

        suspend fun open(context: Context, account: SipAccount, audio: CallAudio = AndroidCallAudio()): SipPhone {
            val settings = withContext(Dispatchers.IO) {
                with(account) {
                    JSONObject().put("username", username).put("password", password)
                        .put("domain", domain).put("host", host).put("port", port)
                        .put("instance", instance(context).toString()).put("userAgent", userAgent)
                        .put("udp", transport == Transport.UDP).put("info", dtmf == Dtmf.INFO)
                        .put("codecs", JSONArray(codecs.map { it.name.lowercase() }))
                        .put("timeout", transactionTimeoutSeconds).put("legacyContact", legacyTlsContact)
                        .put("sendOnly", sendOnlyKeepAlive)
                }
            }
            val phone = SipPhone(audio)
            Platform.phones[phone.id] = phone
            try {
                phone.send(JSONObject().put("op", "open").put("settings", settings))
                return phone
            } catch (failure: Throwable) {
                phone.close()
                throw failure
            }
        }
    }

    suspend fun register() = command("register")
    suspend fun unregister() = command("unregister")
    suspend fun disconnect() = command("disconnect")
    suspend fun recoverConnection() = command("recover")
    suspend fun audioDidActivate() = command("activate")
    suspend fun audioDidDeactivate() = command("deactivate")
    suspend fun call(destination: String, id: UUID = UUID.randomUUID(), initiallyMuted: Boolean = false): UUID {
        command("call", id, value = destination, enabled = initiallyMuted)
        return id
    }
    suspend fun ring(id: UUID) = command("ring", id)
    suspend fun answer(id: UUID) = command("answer", id)
    suspend fun reject(id: UUID, status: Int = 486) = command("reject", id, status = status)
    suspend fun hangUp(id: UUID) = command("hangUp", id)
    suspend fun setHeld(id: UUID, held: Boolean) = command("hold", id, enabled = held)
    suspend fun setMuted(id: UUID, muted: Boolean) = command("mute", id, enabled = muted)
    suspend fun focusCall(id: UUID) = command("focus", id)
    suspend fun sendDTMF(id: UUID, digits: String) = command("dtmf", id, value = digits)

    private suspend fun command(op: String, call: UUID? = null, value: String? = null,
                                enabled: Boolean? = null, status: Int? = null) =
        send(JSONObject().put("op", op).put("call", call?.toString()).put("value", value)
            .put("enabled", enabled).put("status", status))

    private suspend fun send(json: JSONObject) {
        val reply = lifecycle.withLock {
            check(!closed) { "Phone has been closed" }
            submit(json)
        }
        reply.await()
    }

    private fun submit(json: JSONObject): CompletableDeferred<Unit> {
        val token = sequence.incrementAndGet()
        val reply = CompletableDeferred<Unit>()
        pending[token] = reply
        Platform.command(id, token, json.toString().toByteArray())
        return reply
    }

    /** Release resources. Call unregister first if the server binding should be removed. */
    suspend fun close() = withContext(NonCancellable) {
        lifecycle.withLock {
            if (closed) return@withLock
            closed = true
            try { submit(JSONObject().put("op", "close")).await() }
            catch (_: SipException) { /* open may have failed before allocating a native phone */ }
            finally {
                Platform.phones.remove(id)
                pending.values.forEach { it.completeExceptionally(SipException("Phone closed", 0)) }
                pending.clear()
                withContext(Dispatchers.IO) { audioQueue.submit { switchAudio(0) }.get() }
                audioQueue.shutdown()
                currentCalls.value = emptyList()
                state.value = Registration.UNREGISTERED
            }
        }
    }

    private fun switchAudio(token: Long) {
        if (audioToken != 0L) {
            Platform.playback.remove(audioToken)
            audio.stop()
        }
        audioToken = token
        if (token != 0L) {
            Platform.playback[token] = audio
            try {
                audio.start({ samples -> Platform.capture(token, samples) }, { stream.tryEmit(SipEvent.AudioError) })
            } catch (_: Exception) {
                switchAudio(0)
                stream.tryEmit(SipEvent.AudioError)
            }
        }
    }

    internal fun receive(message: JSONObject) = with(message) {
        when (getString("event")) {
            "result" -> {
                val reply = pending.remove(getLong("token")) ?: return@with
                if (has("error")) reply.completeExceptionally(SipException(getString("error"), getInt("status")))
                else reply.complete(Unit)
            }
            "audio" -> audioQueue.execute { switchAudio(getLong("token")) }
            "audioError" -> stream.tryEmit(SipEvent.AudioError)
            "registration" -> {
                state.value = Registration.valueOf(getString("state").uppercase())
                stream.tryEmit(SipEvent.RegistrationChanged(state.value, getInt("status"), getString("callID")))
            }
            "disconnected" -> {
                state.value = Registration.UNREGISTERED
                stream.tryEmit(SipEvent.Disconnected)
            }
            "packets" -> stream.tryEmit(SipEvent.Packets(UUID.fromString(getString("id")),
                getLong("sent"), getLong("received")))
            "media" -> stream.tryEmit(SipEvent.Media(UUID.fromString(getString("id")),
                getString("codec").takeIf { it.isNotEmpty() }?.let { Codec.valueOf(it.uppercase()) }))
            "call" -> {
                val call = SipCall(UUID.fromString(getString("id")), getString("dialogID"),
                    getString("remoteURI"), getString("displayName"), getBoolean("outgoing"),
                    Phase.valueOf(getString("phase").uppercase()), getBoolean("localHeld"),
                    getBoolean("remoteHeld"), getInt("status"), when (val reason = getString("reason")) {
                        "" -> null
                        "answeredElsewhere" -> EndReason.ANSWERED_ELSEWHERE
                        else -> EndReason.valueOf(reason.uppercase())
                    })
                val others = currentCalls.value.filterNot { it.id == call.id }
                currentCalls.value = if (call.phase == Phase.ENDED || call.phase == Phase.FAILED) others else others + call
                stream.tryEmit(SipEvent.CallChanged(call))
            }
        }
        Unit
    }
}
