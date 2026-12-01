package com.github.avza_bl.meetingtranscriber.core

import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.channels.FileChannel

// The 44-byte header of the phone's audio.wav: 16 kHz, mono, 16-bit PCM, the format mt.py reads and Whisper wants. A
// port of the Mac app's WavWriter.header (app/Sources/Core/WavWriter.swift:83-92). The recorder writes the header with
// size 0, then patches the sizes every 5 s; at start-up a recording that was cut short gets its sizes repaired from the
// file's length (FORMAT.md section 2).

/** What a 44-byte header says. [riffSize] is 36 + [dataBytes]. */
data class WavInfo(
    val format: Int,
    val channels: Int,
    val sampleRate: Long,
    val byteRate: Long,
    val blockAlign: Int,
    val bitsPerSample: Int,
    val riffSize: Long,
    val dataBytes: Long,
)

object WavHeader {
    const val SIZE = 44
    const val SAMPLE_RATE = 16000
    const val CHANNELS = 1
    const val BITS_PER_SAMPLE = 16

    /** 32,000: 115.2 MB an hour. */
    const val BYTES_PER_SECOND = SAMPLE_RATE * CHANNELS * BITS_PER_SAMPLE / 8

    private const val SAMPLE_BYTES = CHANNELS * BITS_PER_SAMPLE / 8

    /** WavWriter.header(dataBytes:): RIFF, WAVE, a 16-byte fmt chunk (PCM 1, mono, 16 kHz, 32,000 B/s, block 2, 16 bits),
     *  then the data chunk's header. The sizes are unsigned 32-bit numbers. */
    fun make(dataBytes: Long): ByteArray {
        require(dataBytes in 0..(0xFFFFFFFFL - 36)) { "a WAV file holds at most 4 GB: $dataBytes" }
        val b = ByteBuffer.allocate(SIZE).order(ByteOrder.LITTLE_ENDIAN)
        b.put("RIFF".toByteArray(Charsets.US_ASCII)).putInt((36 + dataBytes).toInt()).put("WAVE".toByteArray(Charsets.US_ASCII))
        b.put("fmt ".toByteArray(Charsets.US_ASCII)).putInt(16).putShort(1).putShort(CHANNELS.toShort()).putInt(SAMPLE_RATE)
            .putInt(BYTES_PER_SECOND).putShort(SAMPLE_BYTES.toShort()).putShort(BITS_PER_SAMPLE.toShort())
        b.put("data".toByteArray(Charsets.US_ASCII)).putInt(dataBytes.toInt())
        return b.array()
    }

    /** Reads a header in exactly this layout (RIFF/WAVE, fmt of 16 bytes, then data); null for anything else. */
    fun parse(data: ByteArray): WavInfo? {
        if (data.size < SIZE) return null
        val b = ByteBuffer.wrap(data, 0, SIZE).order(ByteOrder.LITTLE_ENDIAN)
        fun tag(at: Int) = String(data, at, 4, Charsets.ISO_8859_1)
        fun u32(at: Int) = b.getInt(at).toLong() and 0xFFFFFFFFL
        fun u16(at: Int) = b.getShort(at).toInt() and 0xFFFF
        if (tag(0) != "RIFF" || tag(8) != "WAVE" || tag(12) != "fmt " || u32(16) != 16L || tag(36) != "data") return null
        return WavInfo(u16(20), u16(22), u32(24), u32(28), u16(32), u16(34), u32(4), u32(40))
    }

    fun parse(file: File): WavInfo? = RandomAccessFile(file, "r").use { f ->
        val head = ByteArray(minOf(SIZE.toLong(), f.length()).toInt())
        f.readFully(head)
        parse(head)
    }

    /** The data size a file of [fileSize] bytes holds: everything after the header, rounded down to whole samples. */
    fun dataBytes(fileSize: Long): Long {
        val after = maxOf(0L, fileSize - SIZE)
        return after - after % SAMPLE_BYTES
    }

    fun seconds(dataBytes: Long): Double = dataBytes.toDouble() / BYTES_PER_SECOND

    /** Writes the sizes into the header of an open file without moving its position (the recorder's patch every 5 s;
     *  the recorder then calls channel.force(false)). */
    fun patch(channel: FileChannel, dataBytes: Long) {
        val header = ByteBuffer.wrap(make(dataBytes))
        var at = 0L
        while (header.hasRemaining()) at += channel.write(header, at)
    }

    /** Repairs the audio.wav of a recording that was cut short: the sizes from the file's length, a partial sample at the
     *  end cut off, a missing or short header written. Returns the data bytes the file now holds. */
    fun repair(file: File): Long = RandomAccessFile(file, "rw").use { f ->
        val length = f.length()
        val data = dataBytes(length)
        if (length > SIZE + data) f.setLength(SIZE + data)
        f.seek(0)
        f.write(make(data))
        f.fd.sync()
        data
    }
}
