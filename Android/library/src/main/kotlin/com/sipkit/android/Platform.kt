package com.sipkit.android

import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetSocketAddress
import java.net.Socket
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import org.json.JSONObject

/** Only this class crosses JNI. All network calls run on the native I/O queues. */
internal class Platform private constructor(
    private val tls: SSLSocket?,
    private val udp: DatagramSocket?,
) {
    @JvmField val address = (tls?.localAddress ?: udp!!.localAddress).hostAddress!!.substringBefore('%')
    @JvmField val port = tls?.localPort ?: udp!!.localPort
    private val buffer = ByteArray(65536)

    fun read(): ByteArray? {
        val count = if (tls != null) {
            tls.inputStream.read(buffer)
        } else {
            val packet = DatagramPacket(buffer, buffer.size)
            udp!!.receive(packet)
            packet.length
        }
        return if (count < 0) null else buffer.copyOf(count)
    }

    fun write(data: ByteArray) {
        if (tls != null) tls.outputStream.write(data)
        else udp!!.send(DatagramPacket(data, data.size, udp.remoteSocketAddress))
    }

    fun close() {
        udp?.close()
        tls?.close()
    }

    companion object {
        val phones = ConcurrentHashMap<Long, SipPhone>()
        val playback = ConcurrentHashMap<Long, CallAudio>()

        init { System.loadLibrary("sipkit") }

        @JvmStatic external fun command(id: Long, token: Long, payload: ByteArray)
        @JvmStatic external fun capture(token: Long, samples: FloatArray)

        @JvmStatic fun event(id: Long, payload: ByteArray) {
            phones[id]?.receive(JSONObject(payload.toString(Charsets.UTF_8)))
        }

        @JvmStatic fun play(token: Long, samples: FloatArray) {
            playback[token]?.play(samples)
        }

        @JvmStatic fun digest(sha: Boolean, data: ByteArray): ByteArray =
            MessageDigest.getInstance(if (sha) "SHA-256" else "MD5").digest(data)

        @JvmStatic fun connect(host: String, port: Int, datagram: Boolean): Platform {
            val peer = InetSocketAddress(host, port)
            if (datagram) {
                val udp = DatagramSocket()
                try {
                    udp.connect(peer)
                    return Platform(null, udp)
                } catch (failure: Throwable) {
                    udp.close()
                    throw failure
                }
            }
            val socket = Socket()
            try {
                socket.connect(peer, 15_000)
                val factory = SSLSocketFactory.getDefault() as SSLSocketFactory
                val tls = factory.createSocket(socket, host, port, true) as SSLSocket
                tls.soTimeout = 15_000
                tls.enabledProtocols = tls.enabledProtocols.filter { it == "TLSv1.2" || it == "TLSv1.3" }.toTypedArray()
                tls.sslParameters = tls.sslParameters.apply { endpointIdentificationAlgorithm = "HTTPS" }
                tls.startHandshake()
                tls.soTimeout = 0
                return Platform(tls, null)
            } catch (failure: Throwable) {
                socket.close()
                throw failure
            }
        }
    }
}
