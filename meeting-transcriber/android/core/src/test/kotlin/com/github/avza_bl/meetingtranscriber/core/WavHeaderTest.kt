package com.github.avza_bl.meetingtranscriber.core

import java.io.File
import java.io.RandomAccessFile
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Test

/** The 44-byte header against the Mac app's WavWriter layout, its round trip, and the repair of a file cut short. */
class WavHeaderTest {
    @Test
    fun theEmptyHeaderIsTheMacAppsBytes() {
        // WavWriter.header(dataBytes: 0): RIFF 36 WAVE, fmt 16 PCM mono 16000 32000 2 16, data 0.
        val want = intArrayOf(
            0x52, 0x49, 0x46, 0x46, 0x24, 0, 0, 0, 0x57, 0x41, 0x56, 0x45,
            0x66, 0x6D, 0x74, 0x20, 0x10, 0, 0, 0, 0x01, 0, 0x01, 0, 0x80, 0x3E, 0, 0, 0x00, 0x7D, 0, 0, 0x02, 0, 0x10, 0,
            0x64, 0x61, 0x74, 0x61, 0, 0, 0, 0,
        ).map { it.toByte() }.toByteArray()
        assertArrayEquals(want, WavHeader.make(0))
        assertEquals(32000, WavHeader.BYTES_PER_SECOND)
    }

    @Test
    fun roundTrip() {
        for (bytes in listOf(0L, 2L, 32000L, 115_200_000L, 921_600_000L, 3_000_000_000L)) {
            assertEquals(WavInfo(1, 1, 16000, 32000, 2, 16, 36 + bytes, bytes), WavHeader.parse(WavHeader.make(bytes)))
        }
        assertNull(WavHeader.parse(ByteArray(44)))
        assertNull(WavHeader.parse(WavHeader.make(0).copyOf(43)))
        assertEquals(3600.0, WavHeader.seconds(115_200_000))
    }

    @Test
    fun dataBytesAreWholeSamples() {
        assertEquals(0, WavHeader.dataBytes(0))
        assertEquals(0, WavHeader.dataBytes(44))
        assertEquals(0, WavHeader.dataBytes(45))
        assertEquals(2, WavHeader.dataBytes(46))
        assertEquals(32000, WavHeader.dataBytes(44 + 32001))
    }

    @Test
    fun patchWritesTheSizesAndKeepsWriting() {
        val file = File(Fixtures.temporaryFolder(), "audio.wav")
        file.writeBytes(WavHeader.make(0))
        RandomAccessFile(file, "rw").use { f ->
            val channel = f.channel
            channel.position(channel.size())
            f.write(ByteArray(6400) { 1 })
            WavHeader.patch(channel, 6400)
            f.write(ByteArray(100) { 2 })                       // still at the end
        }
        val data = file.readBytes()
        assertEquals(44 + 6500, data.size)
        assertEquals(6400L, WavHeader.parse(data)?.dataBytes)
    }

    @Test
    fun repairOfARecordingCutShort() {
        val folder = Fixtures.temporaryFolder()
        // A crash before the first patch: the header says 0, the samples are there, the last one half written.
        val cut = File(folder, "cut.wav")
        cut.writeBytes(WavHeader.make(0) + ByteArray(32001) { 7 })
        assertEquals(32000L, WavHeader.repair(cut))
        val data = cut.readBytes()
        assertEquals(44 + 32000, data.size)
        assertEquals(32000L, WavHeader.parse(data)?.dataBytes)
        assertEquals(36L + 32000, WavHeader.parse(data)?.riffSize)
        assertArrayEquals(ByteArray(32000) { 7 }, data.copyOfRange(44, data.size))
        // A header written only in part.
        val short = File(folder, "short.wav")
        short.writeBytes(WavHeader.make(0).copyOf(10))
        assertEquals(0L, WavHeader.repair(short))
        assertArrayEquals(WavHeader.make(0), short.readBytes())
    }

    @Test
    fun theSpeedCheckClipHasThisHeader() {
        val data = Fixtures.file("speedcheck/clip.wav").readBytes()
        val info = WavHeader.parse(data)!!
        assertEquals(16000L, info.sampleRate)
        assertEquals(1, info.channels)
        assertEquals(16, info.bitsPerSample)
        assertEquals(data.size - 44L, info.dataBytes)
        assertEquals(Fixtures.contract.clipS, WavHeader.seconds(info.dataBytes))
    }
}
