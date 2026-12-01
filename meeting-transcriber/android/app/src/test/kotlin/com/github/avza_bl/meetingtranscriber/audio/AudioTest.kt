package com.github.avza_bl.meetingtranscriber.audio

import com.github.avza_bl.meetingtranscriber.audio.RecordingSession.Companion.limitText
import com.github.avza_bl.meetingtranscriber.core.WavHeader
import com.github.avza_bl.meetingtranscriber.engine.Shared
import java.io.File
import java.io.RandomAccessFile
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin
import kotlin.math.sqrt
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The recorder's file: the WAV writer, the header flushed every 5 s, the repair of a file cut short, the reader. */
class AudioTest {
    @Test
    fun theHeaderGetsTheSizesEveryFiveSecondsAndAtClose() {
        val file = File(Shared.temp(), "audio.wav")
        var now = 0.0
        val writer = WavWriter(file, 5.0) { now }
        assertEquals(0L, WavHeader.parse(file)!!.dataBytes)
        writer.write(ShortArray(16000) { 100 })
        now = 4.9
        writer.write(ShortArray(16000) { 200 })
        assertEquals(0L, WavHeader.parse(file)!!.dataBytes)     // not yet: 5 s have not passed
        now = 5.0
        writer.write(ShortArray(8000) { 300 })
        assertEquals(80000L, WavHeader.parse(file)!!.dataBytes)
        writer.write(ShortArray(8000) { -300 })
        writer.close()
        val info = WavHeader.parse(file)!!
        assertEquals(96000L, info.dataBytes)
        assertEquals(36 + 96000L, info.riffSize)
        assertEquals(16000L, info.sampleRate)
        assertEquals(1, info.channels)
        assertEquals(44 + 96000L, file.length())
        WavAudio(file).use { a ->
            assertEquals(48000L, a.sampleCount)
            assertEquals(100 / 32768f, a.samples(0, 1)[0], 0f)
            assertEquals(-300 / 32768f, a.samples(47999, 48000)[0], 0f)
        }
    }

    @Test
    fun aFileCutShortIsRepairedFromItsLength() {
        val file = File(Shared.temp(), "audio.wav")
        val writer = WavWriter(file, 5.0) { 0.0 }
        writer.write(ShortArray(32000) { 7 })
        // The app was killed: the header still says 0 and half a sample was written.
        RandomAccessFile(file, "rw").use { it.seek(it.length()); it.write(1) }
        assertEquals(0L, WavHeader.parse(file)!!.dataBytes)
        WavAudio(file).use { assertEquals(32000L, it.sampleCount) }    // the reader goes by the length
        assertEquals(64000L, WavHeader.repair(file))
        assertEquals(64000L, WavHeader.parse(file)!!.dataBytes)
        assertEquals(44 + 64000L, file.length())
        assertEquals(2.0, WavHeader.seconds(64000), 0.0)
    }

    @Test
    fun aGrowingFileIsReadAsFarAsItIsWritten() {
        val file = File(Shared.temp(), "audio.wav")
        val writer = WavWriter(file, 5.0) { 0.0 }
        WavAudio(file) { writer.samples }.use { live ->
            assertEquals(0L, live.sampleCount)
            writer.write(ShortArray(1600) { 1000 })
            assertEquals(1600L, live.sampleCount)
            assertEquals(1000 / 32768f, live.samples(1599, 1600)[0], 0f)
        }
        writer.close()
    }

    @Test
    fun theSpeedCheckClipReadsAsThirtySeconds() {
        val clip = WavAudio.readAll(File(Shared.dir, "speedcheck/clip.wav").readBytes())
        assertEquals(480000, clip.size)
    }

    @Test
    fun fortyEightKilohertzBecomesSixteenWithoutAliasing() {
        fun rms(x: ShortArray, from: Int) = sqrt(x.drop(from).sumOf { it.toDouble() * it } / (x.size - from))
        fun tone(hz: Double) = ShortArray(48000) { (10000 * sin(2 * PI * hz * it / 48000)).toInt().toShort() }
        val pass = Decimator3().process(tone(1000.0), 48000)
        assertEquals(16000, pass.size)
        assertEquals(10000 / sqrt(2.0), rms(pass, 100), 300.0)    // 1 kHz passes
        val stop = Decimator3().process(tone(12000.0), 48000)
        assertTrue(rms(stop, 100) < 100)                            // 12 kHz would fold to 4 kHz: removed
        val dc = Decimator3().process(ShortArray(4800) { 1234 }, 4800)
        assertTrue(abs(dc.last() - 1234) <= 1)
        // Blocks in a row give what one block gives.
        val d = Decimator3()
        val joined = d.process(tone(1000.0).copyOf(24000), 24000) + d.process(tone(1000.0).copyOfRange(24000, 48000), 24000)
        assertTrue(joined.contentEquals(pass))
    }

    @Test
    fun limitsAreWrittenAsMtPyWritesThem() {
        assertEquals("4 h", limitText(14400.0))
        assertEquals("5 h", limitText(18000.0))
        assertEquals("90 min", limitText(5400.0))
        assertEquals(4 * 115_200_000L + 500_000_000L, RecordingSession.bytesNeeded(14400.0))
    }
}
