package com.sipkit.android

import androidx.test.platform.app.InstrumentationRegistry
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.SocketException
import java.net.ServerSocket
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import kotlin.math.abs
import kotlin.math.sin
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Test

class LoopbackTest {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    @Test fun registerCallAndExchangeG711() = exerciseCall(listOf(Codec.PCMA, Codec.PCMU))
    @Test fun registerCallAndExchangeOpus() = exerciseCall(listOf(Codec.OPUS))

    private fun exerciseCall(codecs: List<Codec>) = runBlocking {
        Registrar().use { server ->
            fun account(name: String) = SipAccount(name, "test-only", "127.0.0.1",
                Transport.UDP, server.port, codecs = codecs,
                dtmf = Dtmf.INFO, transactionTimeoutSeconds = 5)
            val left = Tone()
            val right = Tone()
            val alice = SipPhone.open(context, account("100"), left)
            val bob = SipPhone.open(context, account("200"), right)
            try {
                withTimeout(25_000) {
                    alice.register()
                    bob.register()
                    alice.registration.first { it == Registration.REGISTERED }
                    bob.registration.first { it == Registration.REGISTERED }
                    assertTrue(server.repeated)
                    assertTrue(server.authenticated >= 2)
                    val outgoing = alice.call("sip:200@127.0.0.1", initiallyMuted = true)
                    val incoming = bob.awaitCall(Phase.INCOMING)
                    assertTrue(incoming.remoteURI.contains("100@"))
                    bob.ring(incoming.id)
                    alice.awaitCall(Phase.RINGING)
                    bob.answer(incoming.id)
                    assertEquals(outgoing, alice.awaitCall(Phase.ACTIVE).id)
                    assertEquals(incoming.dialogID, bob.awaitCall(Phase.ACTIVE).dialogID)
                    assertFalse(left.running || right.running)
                    alice.audioDidActivate()
                    bob.audioDidActivate()
                    waitFor { left.received.get() >= 5 && right.silent.get() >= 6 }
                    assertEquals(0, right.received.get())
                    alice.setMuted(outgoing, false)
                    waitFor { right.received.get() >= 5 }
                    withTimeout(3000) {
                        alice.events.first { it is SipEvent.Packets && it.id == outgoing && it.sent > 0 && it.received > 0 }
                    }
                    alice.setMuted(outgoing, true)
                    waitFor { right.silent.get() >= 6 }
                    val before = right.received.get()
                    alice.setMuted(outgoing, false)
                    waitFor { right.received.get() > before + 4 }
                    alice.sendDTMF(outgoing, "#1")
                    assertEquals(listOf("Signal=#\r\nDuration=250\r\n", "Signal=1\r\nDuration=250\r\n"), server.digits)
                    alice.setHeld(outgoing, true)
                    waitFor { !left.running && bob.calls.value.singleOrNull()?.remoteHeld == true }
                    alice.setHeld(outgoing, false)
                    waitFor { left.running && bob.calls.value.singleOrNull()?.remoteHeld == false }
                    alice.hangUp(outgoing)
                    bob.calls.first { it.isEmpty() }
                    alice.calls.first { it.isEmpty() }
                    waitFor { !left.running && !right.running }
                    alice.unregister()
                    bob.unregister()
                }
            } finally {
                alice.close()
                bob.close()
                assertTrue(Platform.playback.isEmpty())
                assertTrue(Platform.phones.isEmpty())
            }
        }
    }

    @Test fun tlsRejectsPlaintextWithoutSendingRegistration() = runBlocking {
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
            server.soTimeout = 5000
            val firstByte = AtomicInteger(-1)
            val worker = thread {
                server.accept().use { peer ->
                    peer.soTimeout = 5000
                    firstByte.set(peer.getInputStream().read())
                    peer.getOutputStream().write("SIP/2.0 200 OK\r\n\r\n".toByteArray())
                }
            }
            val phone = SipPhone.open(context, SipAccount("100", "test-only", "127.0.0.1", port = server.localPort))
            try {
                val result = withTimeout(8000) { runCatching { phone.register() } }
                assertTrue(result.exceptionOrNull() is SipException)
                worker.join()
                assertEquals(22, firstByte.get()) // TLS handshake, never a plaintext REGISTER.
            } finally { phone.close() }
        }
    }

    @Test fun repeatedChallengeDoesNotLoop() = runBlocking {
        Registrar(reject = true).use { server ->
            val phone = SipPhone.open(context, SipAccount("100", "wrong", "127.0.0.1", Transport.UDP,
                server.port, transactionTimeoutSeconds = 4))
            try {
                withTimeout(8_000) {
                    val failure = runCatching { phone.register() }.exceptionOrNull()
                    assertTrue(failure is SipException)
                    assertFalse(failure.toString().contains("wrong"))
                    phone.registration.first { it == Registration.FAILED }
                    assertEquals(1, server.authenticated)
                    assertEquals(401, (failure as SipException).status)
                }
            } finally { phone.close() }
        }
    }

    private suspend fun SipPhone.awaitCall(phase: Phase): SipCall =
        withTimeout(5000) { calls.first { it.any { c -> c.phase == phase } }.single { it.phase == phase } }

    private suspend fun waitFor(ready: () -> Boolean) = withTimeout(4000) {
        while (!ready()) delay(20)
    }

    private class Tone : CallAudio {
        val received = AtomicInteger()
        val silent = AtomicInteger()
        @Volatile var running = false
        private var source: Thread? = null

        override fun start(capture: (FloatArray) -> Unit, onError: () -> Unit) {
            running = true
            source = thread {
                val samples = FloatArray(960) { sin(it * 2 * Math.PI * 500 / 48000).toFloat() * 0.3f }
                while (running) {
                    capture(samples)
                    Thread.sleep(20)
                }
            }
        }

        override fun play(samples: FloatArray) {
            if (samples.any { abs(it) > 0.05f }) {
                received.incrementAndGet()
                silent.set(0)
            } else silent.incrementAndGet()
        }

        override fun stop() { running = false; source?.join() }
    }

    /** A fixed loopback peer. Drop the first REGISTER, challenge each account,
     * terminate INFO, and proxy all dialog traffic between the two phones.
     */
    private class Registrar(private val reject: Boolean = false) : AutoCloseable {
        private val address = InetAddress.getByName("127.0.0.1")
        private val socket = DatagramSocket(0, address)
        val port = socket.localPort
        val digits = CopyOnWriteArrayList<String>()
        @Volatile var repeated = false
        @Volatile var authenticated = 0
        private var dropped: String? = null
        private val clients = mutableSetOf<Int>()
        private val worker = thread {
            try {
                while (!socket.isClosed) {
                    val packet = DatagramPacket(ByteArray(65536), 65536)
                    socket.receive(packet)
                    process(packet.port, String(packet.data, 0, packet.length, Charsets.UTF_8))
                }
            } catch (error: SocketException) { if (!socket.isClosed) throw error }
        }

        private fun process(from: Int, text: String) {
            fun send(port: Int, value: String) {
                val payload = value.toByteArray()
                socket.send(DatagramPacket(payload, payload.size, address, port))
            }
            fun header(key: String) = text.lineSequence().first { it.startsWith("$key:", true) }
            fun reply(status: String, extra: List<String>) {
                val headers = listOf("SIP/2.0 $status", header("Via"), header("From"), header("To"),
                    header("Call-ID"), header("CSeq")) + extra + "Content-Length: 0"
                send(from, headers.joinToString("\r\n", postfix = "\r\n\r\n"))
            }
            when (text.substringBefore(' ')) {
                "REGISTER" -> {
                    check(header("Via").contains("SIP/2.0/UDP"))
                    check(header("Contact").contains("transport=udp"))
                    if (dropped == null) { dropped = text; return }
                    if (dropped == text) repeated = true
                    val auth = text.contains("\r\nAuthorization: Digest ")
                    if (auth) authenticated++
                    if (reject || !auth) {
                        reply("401 Unauthorized", listOf("WWW-Authenticate: Digest realm=\"local\", " +
                            "nonce=\"test\", algorithm=SHA-256, qop=\"auth\""))
                    } else {
                        clients += from
                        reply("200 OK", listOf(header("Contact"), header("Expires")))
                    }
                }
                "INFO" -> {
                    digits += text.substringAfter("\r\n\r\n")
                    reply("200 OK", emptyList())
                }
                else -> clients.firstOrNull { it != from }?.let { send(it, text) }
            }
        }
        override fun close() { socket.close(); worker.join() }
    }
}
