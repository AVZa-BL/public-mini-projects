package com.github.avza_bl.meetingtranscriber.export

import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.net.Uri
import androidx.core.content.FileProvider
import com.github.avza_bl.meetingtranscriber.audio.WavAudio
import com.github.avza_bl.meetingtranscriber.engine.Cancel
import java.io.File
import java.io.IOException
import kotlin.math.roundToInt

/** The share sheet for a meeting's files (spec 1.3 and 3.3): every file goes out through the app's FileProvider. */
object Sharing {
    fun authority(context: Context) = "${context.packageName}.files"

    fun uri(context: Context, file: File): Uri = FileProvider.getUriForFile(context, authority(context), file)

    /** The chooser for one or more files of one type ("text/plain", "audio/wav", "audio/mp4", "application/zip"). */
    fun intent(context: Context, files: List<File>, type: String, title: String): Intent {
        require(files.isNotEmpty()) { "nothing to share" }
        val uris = files.map { uri(context, it) }
        val send = if (uris.size == 1) {
            Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, uris[0])
        } else {
            Intent(Intent.ACTION_SEND_MULTIPLE).putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(uris))
        }
        send.type = type
        send.clipData = ClipData.newRawUri(files[0].name, uris[0]).apply { for (u in uris.drop(1)) addItem(ClipData.Item(u)) }
        send.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        return Intent.createChooser(send, title).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }

    /**
     * The "smaller copy" of a meeting's audio for messaging apps: AAC-LC, 64 kbit/s, mono, 16 kHz, in an MPEG-4 file
     * (`<stem>.m4a`). The Mac reads it through ffmpeg. [progress] gets 0..1.
     */
    fun smallerCopy(wav: File, out: File, cancel: Cancel = Cancel(), progress: (Double) -> Unit = {}): File {
        out.parentFile?.mkdirs()
        out.delete()
        val tmp = File(out.parentFile, out.name + ".tmp")
        tmp.delete()
        WavAudio(wav).use { audio ->
            val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, 16000, 1).apply {
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                setInteger(MediaFormat.KEY_BIT_RATE, 64000)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16384)
            }
            val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            val muxer = MediaMuxer(tmp.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            var track = -1
            var muxing = false
            try {
                codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                codec.start()
                val total = audio.sampleCount
                var fed = 0L
                var inputDone = false
                val info = MediaCodec.BufferInfo()
                while (true) {
                    cancel.check()
                    if (!inputDone) {
                        val index = codec.dequeueInputBuffer(10_000)
                        if (index >= 0) {
                            val buffer = codec.getInputBuffer(index)!!
                            buffer.clear()
                            val n = minOf((buffer.capacity() / 2).toLong(), 8192L, total - fed).toInt()
                            val time = fed * 1_000_000L / 16000
                            if (n <= 0) {
                                codec.queueInputBuffer(index, 0, 0, time, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                inputDone = true
                            } else {
                                val samples = audio.samples(fed, fed + n)
                                for (s in samples) {
                                    val v = (s * 32768f).roundToInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt())
                                    buffer.put((v and 0xFF).toByte())
                                    buffer.put((v shr 8 and 0xFF).toByte())
                                }
                                codec.queueInputBuffer(index, 0, n * 2, time, 0)
                                fed += n
                                if (total > 0) progress(fed.toDouble() / total)
                            }
                        }
                    }
                    val out = codec.dequeueOutputBuffer(info, 10_000)
                    when {
                        out == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            track = muxer.addTrack(codec.outputFormat)
                            muxer.start()
                            muxing = true
                        }
                        out >= 0 -> {
                            val data = codec.getOutputBuffer(out)!!
                            if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) info.size = 0
                            if (info.size > 0 && muxing) {
                                data.position(info.offset)
                                data.limit(info.offset + info.size)
                                muxer.writeSampleData(track, data, info)
                            }
                            codec.releaseOutputBuffer(out, false)
                            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
                        }
                    }
                }
            } finally {
                runCatching { codec.stop() }
                codec.release()
                if (muxing) runCatching { muxer.stop() }
                muxer.release()
            }
        }
        if (!tmp.renameTo(out)) throw IOException("cannot write ${out.name}")
        return out
    }
}
