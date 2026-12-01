package com.github.avza_bl.meetingtranscriber

import androidx.test.ext.junit.runners.AndroidJUnit4
import com.github.avza_bl.meetingtranscriber.audio.WavAudio
import com.github.avza_bl.meetingtranscriber.core.ChunkCheckpoint
import com.github.avza_bl.meetingtranscriber.core.Transcript
import com.github.avza_bl.meetingtranscriber.engine.ChunkDecoder
import com.github.avza_bl.meetingtranscriber.engine.MemoryAudio
import com.github.avza_bl.meetingtranscriber.engine.Pipeline
import com.github.avza_bl.meetingtranscriber.engine.TranscribeSettings
import com.github.avza_bl.meetingtranscriber.engine.WhisperNative
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * The native engine on the emulator (spec 3.6): the libraries and a ggml CPU variant load, and the bundled tiny model
 * with the Silero voice detector transcribes the speed-check clip through the app's own pipeline in 3 chunks. Measured
 * on an x86_64 host build of the same code: tiny gives en (0.96) for the English stretch and de (0.90) for the German
 * one, but de (0.95) for the synthetic Russian one, so the third language is printed, not required.
 */
@RunWith(AndroidJUnit4::class)
class WhisperSmokeTest {
    @Test
    fun theTinyModelTranscribesTheClip() {
        val variant = AppModel.native()
        println("ggml CPU variant: $variant; ${WhisperNative.systemInfo()}")
        assertNotEquals("", variant)
        assertEquals(100, WhisperNative.languageCodes().size)

        val model = AppModel.bundledModel()
        val lease = AppModel.engines.lease(model.id)
        val written = ArrayList<ChunkCheckpoint>()
        val lines = lease.use {
            val pipeline = Pipeline(ChunkDecoder(lease.engine, lease.detector, AppModel.rules, TranscribeSettings.of(emptyList(), "auto")),
                                    model.id)
            pipeline.run(MemoryAudio(AppModel.clip()), checkpoint = { written.add(it) })
        }
        println(Transcript.render(lines))
        assertEquals(3, written.size)
        assertTrue(written.all { c -> c.lines.any { it.isSpeech && !it.text.isNullOrBlank() } })
        // Each chunk's own language decision.
        val clip = AppModel.clip()
        val top = AppModel.engines.lease(model.id).use { l ->
            written.map { c -> l.engine.languages(clip.copyOfRange(c.a.toInt(), c.b.toInt())).first() }
        }
        println("chunk languages: $top")
        assertEquals("en", top[0].code)
        assertEquals("de", top[1].code)
        // tiny knows 99 languages: no "yue", whose token would be <|translate|>, in detection or decoding.
        AppModel.engines.lease(model.id).use { l ->
            val probs = l.engine.languages(clip.copyOfRange(0, 160000))
            assertEquals(99, probs.size)
            assertTrue(probs.none { it.code == "yue" })
            assertEquals(1.0, probs.sumOf { it.p }, 1e-3)
            assertThrows(IllegalArgumentException::class.java) { l.engine.decode(clip.copyOfRange(0, 160000), "yue") }
        }
        // The clip's WAV reads the same through the file reader.
        val file = java.io.File(AppModel.context.cacheDir, "clip.wav")
        AppModel.context.assets.open("shared/speedcheck/clip.wav").use { input -> file.outputStream().use { input.copyTo(it) } }
        WavAudio(file).use { assertEquals(480000L, it.sampleCount) }
    }
}
