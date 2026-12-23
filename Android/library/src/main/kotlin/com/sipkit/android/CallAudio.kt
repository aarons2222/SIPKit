package com.sipkit.android

import android.annotation.SuppressLint
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Process
import java.util.concurrent.ArrayBlockingQueue
import kotlin.concurrent.thread

/** Mono, 48 kHz float PCM, 960 samples per frame. play must not block.
 * start/stop are serialized off the main thread. stop must release capture before returning.
 */
interface CallAudio {
    fun start(capture: (FloatArray) -> Unit, onError: () -> Unit)
    fun play(samples: FloatArray)
    fun stop()
}

internal class AndroidCallAudio : CallAudio {
    private val queue = ArrayBlockingQueue<FloatArray>(3)
    private var input: AudioRecord? = null
    private var output: AudioTrack? = null
    private var reader: Thread? = null
    private var writer: Thread? = null
    @Volatile private var running = false

    @SuppressLint("MissingPermission") // Host grants RECORD_AUDIO before audioDidActivate.
    override fun start(capture: (FloatArray) -> Unit, onError: () -> Unit) {
        val pcm = AudioFormat.ENCODING_PCM_FLOAT
        val format = AudioFormat.Builder().setEncoding(pcm).setSampleRate(48000)
        val mic = AudioRecord.Builder().setAudioSource(MediaRecorder.AudioSource.VOICE_COMMUNICATION)
            .setAudioFormat(format.setChannelMask(AudioFormat.CHANNEL_IN_MONO).build())
            .setBufferSizeInBytes(maxOf(960 * 4 * 3,
                AudioRecord.getMinBufferSize(48000, AudioFormat.CHANNEL_IN_MONO, pcm))).build()
        input = mic
        val speaker = AudioTrack.Builder().setAudioAttributes(AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            .setAudioFormat(format.setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
            .setBufferSizeInBytes(maxOf(960 * 4 * 3,
                AudioTrack.getMinBufferSize(48000, AudioFormat.CHANNEL_OUT_MONO, pcm))).build()
        output = speaker
        speaker.play()
        mic.startRecording()
        check(mic.recordingState == AudioRecord.RECORDSTATE_RECORDING)
        running = true
        reader = worker("SIPKit capture", onError) {
            val frame = FloatArray(960)
            while (running) {
                var offset = 0
                while (running && offset < frame.size) {
                    val read = mic.read(frame, offset, frame.size - offset, AudioRecord.READ_BLOCKING)
                    check(read > 0)
                    offset += read
                }
                if (running) capture(frame)
            }
        }
        writer = worker("SIPKit playback", onError) {
            while (running) {
                val frame = queue.take()
                var offset = 0
                while (running && offset < frame.size) {
                    val written = speaker.write(frame, offset, frame.size - offset, AudioTrack.WRITE_BLOCKING)
                    check(written > 0)
                    offset += written
                }
            }
        }
    }

    private fun worker(name: String, onError: () -> Unit, block: () -> Unit) = thread(name = name) {
        try {
            Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
            block()
        } catch (_: Exception) {
            if (running) onError()
        }
    }

    override fun play(samples: FloatArray) {
        if (running && !queue.offer(samples)) {
            queue.poll()
            queue.offer(samples)
        }
    }

    override fun stop() {
        running = false
        runCatching { input?.stop() }
        runCatching { output?.pause() }
        runCatching { output?.flush() }
        reader?.interrupt()
        writer?.interrupt()
        reader?.join()
        writer?.join()
        input?.release()
        output?.release()
        reader = null
        writer = null
        input = null
        output = null
        queue.clear()
    }
}
