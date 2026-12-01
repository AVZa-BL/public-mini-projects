package com.github.avza_bl.meetingtranscriber.audio

import com.github.avza_bl.meetingtranscriber.core.WavHeader
import com.github.avza_bl.meetingtranscriber.engine.AudioSource
import java.io.Closeable
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.channels.FileChannel
import java.nio.file.StandardOpenOption

// audio.wav of a meeting: 16 kHz, mono, 16-bit PCM (FORMAT.md section 2). The recorder appends samples and rewrites
// the header's sizes every 5 s, then flushes the file to the disk, so a crash loses at most about 5 s; at start-up a
// file whose meeting still says "recording" is repaired from its length (MeetingStore.repairInterrupted).

/** Appends 16-bit samples to a new audio.wav. Not thread-safe: the recorder thread owns it. */
class WavWriter(val file: File, private val flushEveryS: Double = 5.0, private val clock: () -> Double) : Closeable {
    private val channel: FileChannel =
        FileChannel.open(file.toPath(), StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE)
    private var buffer = ByteBuffer.allocate(64 * 1024).order(ByteOrder.LITTLE_ENDIAN)
    private var lastFlush = clock()

    /** Samples written so far. */
    var samples: Long = 0
        private set

    init {
        channel.write(ByteBuffer.wrap(WavHeader.make(0)), 0)
        channel.position(WavHeader.SIZE.toLong())
        channel.force(false)
    }

    val seconds: Double get() = samples.toDouble() / WavHeader.SAMPLE_RATE

    fun write(pcm: ShortArray, count: Int = pcm.size) {
        if (buffer.capacity() < count * 2) buffer = ByteBuffer.allocate(count * 2).order(ByteOrder.LITTLE_ENDIAN)
        buffer.clear()
        for (k in 0 until count) buffer.putShort(pcm[k])
        buffer.flip()
        while (buffer.hasRemaining()) channel.write(buffer)
        samples += count
        if (clock() - lastFlush >= flushEveryS) flush()
    }

    /** The header gets the sizes written so far; then everything goes to the disk. */
    fun flush() {
        WavHeader.patch(channel, samples * 2)
        channel.force(false)
        lastFlush = clock()
    }

    override fun close() {
        if (channel.isOpen) {
            flush()
            channel.close()
        }
    }
}

/**
 * A WAV file of this layout read by sample range. [growing] gives the samples written so far while the recorder still
 * writes (the live worker); otherwise the count comes from the header, or from the length when the header says 0.
 */
class WavAudio(val file: File, private val growing: (() -> Long)? = null) : AudioSource, Closeable {
    private val raf = RandomAccessFile(file, "r")
    private val fixed: Long

    init {
        val info = WavHeader.parse(file) ?: throw java.io.IOException("${file.name} is not a 16 kHz mono 16-bit WAV file")
        if (info.sampleRate != WavHeader.SAMPLE_RATE.toLong() || info.channels != 1 || info.bitsPerSample != 16) {
            throw java.io.IOException("${file.name}: ${info.sampleRate} Hz, ${info.channels} channels, ${info.bitsPerSample} bits")
        }
        val byLength = WavHeader.dataBytes(file.length()) / 2
        fixed = if (info.dataBytes in 1..(byLength * 2)) info.dataBytes / 2 else byLength
    }

    override val sampleCount: Long get() = growing?.invoke() ?: fixed

    override fun samples(from: Long, to: Long): FloatArray {
        val a = from.coerceIn(0, sampleCount)
        val b = to.coerceIn(a, sampleCount)
        val n = (b - a).toInt()
        val bytes = ByteArray(n * 2)
        synchronized(raf) {
            raf.seek(WavHeader.SIZE + a * 2)
            raf.readFully(bytes)
        }
        val shorts = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
        return FloatArray(n) { shorts.get(it) / 32768f }
    }

    override fun close() = raf.close()

    companion object {
        /** A whole small file in memory (the speed-check clip). */
        fun readAll(bytes: ByteArray): FloatArray {
            val info = WavHeader.parse(bytes) ?: throw java.io.IOException("not a 16 kHz mono 16-bit WAV file")
            if (info.sampleRate != WavHeader.SAMPLE_RATE.toLong() || info.channels != 1 || info.bitsPerSample != 16) {
                throw java.io.IOException("not a 16 kHz mono 16-bit WAV file")
            }
            val n = (minOf(info.dataBytes, (bytes.size - WavHeader.SIZE).toLong()) / 2).toInt()
            val shorts = ByteBuffer.wrap(bytes, WavHeader.SIZE, n * 2).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
            return FloatArray(n) { shorts.get(it) / 32768f }
        }
    }
}
