package tech.zmns.kiteclef

import android.media.*
import android.view.Surface
import io.flutter.view.TextureRegistry
import java.nio.ByteBuffer

internal class MobileVideo(registry: TextureRegistry, private val width: Int, private val height: Int) {
    private val entry = registry.createSurfaceTexture()
    val id: Long get() = entry.id()
    private val surface = Surface(entry.surfaceTexture())
    private val info = MediaCodec.BufferInfo()
    private var codec: MediaCodec? = null
    private var sps: ByteArray? = null
    private var pps: ByteArray? = null
    private var dirty = true

    init { entry.surfaceTexture().setDefaultBufferSize(width, height) }

    private fun configure(): MediaCodec {
        codec?.release()
        codec = null
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height)
        format.setByteBuffer("csd-0", ByteBuffer.wrap(checkNotNull(sps)))
        format.setByteBuffer("csd-1", ByteBuffer.wrap(checkNotNull(pps)))
        val next = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        try {
            next.configure(format, surface, null, 0)
            next.start()
        } catch (e: Exception) {
            next.release()
            throw e
        }
        codec = next
        dirty = false
        return next
    }

    // MediaCodec's AVC CSD convention includes a four-byte start code for
    // each parameter set, even when the input Annex B delimiter is shorter.
    private fun observeNals(data: ByteArray): Boolean {
        var start = -1
        var idr = false
        fun observe(end: Int) {
            if (start < 0 || start >= end) return
            when (data[start].toInt() and 31) {
                5 -> idr = true
                7, 8 -> {
                    if (end - start > 65536) throw IllegalArgumentException("H.264 parameter set too large")
                    val value = byteArrayOf(0, 0, 0, 1) + data.copyOfRange(start, end)
                    if ((data[start].toInt() and 31) == 7) {
                        if (!value.contentEquals(sps)) { sps = value; dirty = true }
                    } else if (!value.contentEquals(pps)) { pps = value; dirty = true }
                }
            }
        }
        var zeros = 0
        for (i in data.indices) {
            if (data[i] == 0.toByte()) { zeros++; continue }
            if (data[i] == 1.toByte() && zeros >= 2) {
                observe(i - zeros)
                start = i + 1
            }
            zeros = 0
        }
        observe(data.size)
        return idr
    }

    fun push(data: ByteArray, pts: Long): Boolean {
        require(data.size in 1..4194304)
        val idr = observeNals(data)
        if (dirty && (!idr || sps == null || pps == null)) return false
        val decoder = if (dirty) configure() else checkNotNull(codec)
        drain()
        val index = decoder.dequeueInputBuffer(0)
        if (index < 0) return false
        val buffer = checkNotNull(decoder.getInputBuffer(index))
        buffer.clear()
        if (buffer.remaining() < data.size) {
            decoder.queueInputBuffer(index, 0, 0, pts, 0)
            return false
        }
        buffer.put(data)
        decoder.queueInputBuffer(index, 0, data.size, pts, 0)
        drain()
        return true
    }
    @Suppress("DEPRECATION")
    fun drain() {
        val decoder = codec ?: return
        while (true) {
            val out = decoder.dequeueOutputBuffer(info, 0)
            when {
                out >= 0 -> decoder.releaseOutputBuffer(out, info.size > 0)
                out == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    val fmt = decoder.outputFormat
                    val w = fmt.getInteger(MediaFormat.KEY_WIDTH)
                    val h = fmt.getInteger(MediaFormat.KEY_HEIGHT)
                    check(w in 1..4096 && h in 1..4096)
                    entry.surfaceTexture().setDefaultBufferSize(w, h)
                }
                out != MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED -> return
            }
        }
    }
    fun close() {
        codec?.release()
        codec = null
        surface.release()
        entry.release()
    }
}

internal class MobileAudio {
    private var track: AudioTrack? = null
    private var channelCount = 0
    fun play(bytes: ByteArray, channels: Int): Boolean {
        require(channels in 1..2 && bytes.size in 1..38400 && bytes.size % (2 * channels) == 0)
        if (track == null || channelCount != channels) {
            stop()
            val mask = if (channels == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
            val minimum = AudioTrack.getMinBufferSize(48000, mask, AudioFormat.ENCODING_PCM_16BIT)
            require(minimum > 0)
            track = AudioTrack.Builder().setAudioAttributes(AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
                .setAudioFormat(AudioFormat.Builder().setSampleRate(48000).setChannelMask(mask)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                .setBufferSizeInBytes(maxOf(minimum, 4800 * channels * 2)).setTransferMode(AudioTrack.MODE_STREAM).build()
            channelCount = channels
            track!!.play()
        }
        val count = track!!.write(bytes, 0, bytes.size, AudioTrack.WRITE_NON_BLOCKING)
        check(count >= 0)
        return count == bytes.size
    }
    fun stop() {
        track?.let { runCatching { it.pause(); it.flush() }; it.release() }
        track = null
    }
}
