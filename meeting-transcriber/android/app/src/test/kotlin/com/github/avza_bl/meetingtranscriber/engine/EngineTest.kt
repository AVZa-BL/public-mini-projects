package com.github.avza_bl.meetingtranscriber.engine

import com.github.avza_bl.meetingtranscriber.core.MadeUpRules
import com.github.avza_bl.meetingtranscriber.core.ModelCatalogue
import com.github.avza_bl.meetingtranscriber.core.SampleSpan
import com.github.avza_bl.meetingtranscriber.core.SpeedResult
import com.github.avza_bl.meetingtranscriber.core.WalkStop
import java.io.Closeable
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The JNI results as the core's segments, the thread count, and the speed check's measuring and walk. */
class EngineTest {
    private fun seg(t0: Double, t1: Double, text: String, lp: Float, temp: Float) =
        Segment(t0, t1, text.toByteArray(Charsets.UTF_8), lp, temp, 0.01f)

    @Test
    fun segmentsOfOneWindowShareTheWindowsCompressionRatio() {
        val native = listOf(seg(0.0, 2.0, " Hello", -0.3f, 0f), seg(2.0, 4.0, " there.", -0.3f, 0f),
                            seg(30.0, 31.0, " Next window.", -0.5f, 0.2f))
        val out = WhisperEngine.segments(native)
        val first = MadeUpRules.windowCompressionRatio(listOf(" Hello", " there."))
        assertEquals(listOf(first, first, MadeUpRules.compressionRatio("Next window.")), out.map { it.compression })
        assertEquals(listOf(-0.3, -0.3, -0.5), out.map { (it.logprob!! * 10).let(Math::round) / 10.0 })
        assertEquals(0.2, out[2].temperature!!, 1e-6)
        assertEquals(" there.", out[1].text)
        assertEquals(listOf(SampleSpan(0, 16000), SampleSpan(32000, 40000)),
                     WhisperEngine.toSpans(intArrayOf(0, 16000, 32000, 40100, 48000, 48000), 40000))
    }

    @Test
    fun bigCoresAreThoseAboveTheLowestClock() {
        val sys = Shared.temp()
        val freqs = listOf(1800000, 1800000, 1800000, 1800000, 2400000, 2400000, 2400000, 3200000)
        freqs.forEachIndexed { n, f -> File(sys, "cpu$n/cpufreq").apply { mkdirs() }.resolve("cpuinfo_max_freq").writeText("$f\n") }
        val cpuinfo = File(sys, "cpuinfo").apply { writeText((0 until 8).joinToString("\n") { "processor\t: $it\nCPU variant\t: 0x${if (it < 4) 1 else 2}" }) }
        assertEquals(4, CpuCores.threads(sys, cpuinfo, 8))
        assertEquals(4, CpuCores.byVariant(cpuinfo.readLines()))
        File(sys, "cpu0/cpufreq/cpuinfo_max_freq").delete()       // no clock files: the variant decides
        assertEquals(4, CpuCores.threads(sys, cpuinfo, 8))
        assertEquals(2, CpuCores.threads(sys, File(sys, "missing"), 4))  // never below 2
    }

    private class FakeProvider(val load: Double = 1.5) : EngineProvider {
        var leases = 0
        override fun lease(modelId: String): EngineLease {
            leases++
            return object : EngineLease {
                override val engine: SpeechEngine = FakeEngine()
                override val detector: VoiceDetector = FakeVoiceDetector()
                override val loadS = load
                override fun close() {}
            }
        }
    }

    private class FakeProbe(var liveAllowed: Boolean = true) : SpeedProbe {
        override fun thermal() = "nominal"
        override fun lowPower() = false
        override fun memoryMb() = 120.0
        override fun discardRecorder(): Closeable? = if (liveAllowed) Closeable {} else null
        override fun totalRamBytes() = 8_000_000_000L
        override fun freeBytes() = 10_000_000_000L
    }

    @Test
    fun aMeasurementIsOneWarmUpTwoTimedPassesAndOneLivePass() {
        // A clock that moves 6 s per pass: rtf 0.2 for a 30 s clip.
        var now = 0.0
        val measure = SpeedMeasure(Shared.contract, Shared.rules, TranscribeSettings.of(emptyList(), "auto"), FakeProvider(),
                                   FakeProbe(), clock = { now.also { now += 3.0 } })
        val stages = ArrayList<SpeedStage>()
        val clip = Speech.audio("en" to 9.0, null to 1.0, "de" to 9.0, null to 1.0, "ru" to 9.0, null to 1.0)
        val r = measure.measure("ggml-tiny-q5_1.bin", clip, true, Cancel()) { stages.add(it) }
        assertNull(r.error)
        assertEquals(listOf(SpeedStage.Preparing, SpeedStage.Measuring(1, 3), SpeedStage.Measuring(2, 3), SpeedStage.Measuring(3, 3),
                            SpeedStage.MeasuringLive), stages)
        assertEquals(2, r.rtfPasses!!.size)
        assertTrue(r.rtf!! > 0 && r.rtfLive != null)
        assertEquals(1.5, r.loadS!!, 0.0)
        assertEquals("nominal", r.thermalEnd)
        assertEquals(true, r.firstLoad)
        // Without the microphone the live figure is not measured.
        val noLive = SpeedMeasure(Shared.contract, Shared.rules, TranscribeSettings.of(emptyList(), "auto"), FakeProvider(),
                                  FakeProbe(liveAllowed = false)).measure("ggml-tiny-q5_1.bin", clip, false, Cancel()) {}
        assertNull(noLive.rtfLive)
    }

    @Test
    fun theWalkClimbsWhilePredictionsAllowAndDownloadsWhatIsMissing() {
        val catalogue = ModelCatalogue.bundled()
        val rtfs = mapOf("ggml-tiny-q5_1.bin" to 0.05, "ggml-base-q5_1.bin" to 0.12, "ggml-small-q5_1.bin" to 0.5)
        val installed = mutableSetOf("ggml-tiny-q5_1.bin")
        val downloads = ArrayList<String>()
        val stages = ArrayList<Pair<String, SpeedStage>>()
        val walker = SpeedWalker(
            catalogue, Shared.contract,
            measure = { id, _, _, _, _ -> SpeedResult(id, rtf = rtfs[id], rtfLive = rtfs[id]!! * 1.2, thermalEnd = "nominal") },
            probe = FakeProbe(), installed = { installed },
            install = { id, _, progress -> downloads.add(id); progress(1, 1); installed.add(id) },
            firstLoad = { null },
        )
        val run = walker.run(FloatArray(0), Cancel()) { id, s -> stages.add(id to s) }
        // tiny 0.05 -> base predicted 0.10; base 0.12 -> small predicted 0.42; small 0.5 -> turbo predicted 1.5 > 1.2.
        assertEquals(listOf("ggml-base-q5_1.bin", "ggml-small-q5_1.bin"), downloads)
        assertEquals(listOf("ggml-tiny-q5_1.bin", "ggml-base-q5_1.bin", "ggml-small-q5_1.bin"), run.results.map { it.model })
        assertTrue(run.stop is WalkStop.Predicted)
        assertEquals("ggml-small-q5_1.bin", run.choice.afterModel)
        assertEquals("ggml-base-q5_1.bin", run.choice.liveModel)         // small's live 0.6 > 0.5; base's 0.144 passes
        assertFalse(run.choice.liveDefault)
        assertTrue(stages.any { it.first == "ggml-large-v3-turbo-q5_0.bin" && it.second is SpeedStage.NotMeasured })
    }

    @Test
    fun aDownloadThatCannotHappenEndsTheWalkWithWhatWasMeasured() {
        val catalogue = ModelCatalogue.bundled()
        val walker = SpeedWalker(
            catalogue, Shared.contract,
            measure = { id, _, _, _, _ -> SpeedResult(id, rtf = 0.05, rtfLive = 0.06) },
            probe = FakeProbe(), installed = { setOf("ggml-tiny-q5_1.bin") },
            install = { _, _, _ -> throw DownloadException("Connect to Wi-Fi", DownloadException.Kind.WIFI) },
            firstLoad = { null },
        )
        val run = walker.run(FloatArray(0), Cancel()) { _, _ -> }
        assertEquals("ggml-tiny-q5_1.bin", run.choice.afterModel)
        assertEquals("Connect to Wi-Fi", run.results.last().error)
        assertTrue(run.stop is WalkStop.Error)
    }

    @Test
    fun aCancelledWalkKeepsWhatWasMeasured() {
        val cancel = Cancel()
        val walker = SpeedWalker(
            ModelCatalogue.bundled(), Shared.contract,
            measure = { id, _, _, _, _ -> SpeedResult(id, rtf = 0.05, rtfLive = 0.06).also { cancel.cancel("test") } },
            probe = FakeProbe(), installed = { setOf("ggml-tiny-q5_1.bin", "ggml-base-q5_1.bin") },
            install = { _, _, _ -> }, firstLoad = { null },
        )
        val run = walker.run(FloatArray(0), cancel) { _, _ -> }
        assertTrue(run.cancelled)
        assertEquals(listOf("ggml-tiny-q5_1.bin"), run.results.map { it.model })
        assertEquals("ggml-tiny-q5_1.bin", run.choice.afterModel)
    }
}
