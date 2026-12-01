package com.github.avza_bl.meetingtranscriber.engine

import com.github.avza_bl.meetingtranscriber.core.AndroidWalk
import com.github.avza_bl.meetingtranscriber.core.MadeUpRules
import com.github.avza_bl.meetingtranscriber.core.ModelCatalogue
import com.github.avza_bl.meetingtranscriber.core.SpeedChoice
import com.github.avza_bl.meetingtranscriber.core.SpeedContract
import com.github.avza_bl.meetingtranscriber.core.SpeedResult
import com.github.avza_bl.meetingtranscriber.core.WalkStep
import com.github.avza_bl.meetingtranscriber.core.WalkStop
import java.io.Closeable
import java.util.concurrent.CancellationException

// The speed check (spec 1.7 and 3.4): each model runs the bundled clip (or the user's own 30 s) through the whole
// pipeline (voice detection, language detection, decoding, the made-up screen): one warm-up pass, two timed passes
// (the worse counts), then one pass while a second microphone stream reads into a discard buffer (the live figure).
// The walk goes up the ladder from the bundled tiny model while each model passes and the next one's predicted RTF,
// the phone's RAM and the free space allow it (AndroidWalk in the core).

/** What the phone tells the speed check. */
interface SpeedProbe {
    /** The thermal state's name (speed_contract.json android_thermal), or null. */
    fun thermal(): String?

    fun lowPower(): Boolean?

    /** The memory the process holds now, in MB, or null. */
    fun memoryMb(): Double?

    /** Starts a microphone stream at the meeting's settings into a discard buffer; null when the microphone cannot be
     *  used (no permission): the live figure is then not measured. */
    fun discardRecorder(): Closeable?

    fun totalRamBytes(): Long

    fun freeBytes(): Long
}

/** What one model's row of the speed-check screen says. */
sealed interface SpeedStage {
    data class Downloading(val bytes: Long, val total: Long) : SpeedStage
    data object Preparing : SpeedStage
    data class Measuring(val pass: Int, val passes: Int) : SpeedStage
    data object MeasuringLive : SpeedStage
    data class Done(val result: SpeedResult) : SpeedStage
    data class NotMeasured(val why: String) : SpeedStage
}

class SpeedMeasure(
    private val contract: SpeedContract,
    private val rules: MadeUpRules,
    private val settings: TranscribeSettings,
    private val engines: EngineProvider,
    private val probe: SpeedProbe,
    private val clock: () -> Double = ::monotonicSeconds,
) : Measurer {
    /** measure (spec 1.7.4) of one installed model. An error is a result with [SpeedResult.error] set. */
    override fun measure(modelId: String, clip: FloatArray, firstLoad: Boolean?, cancel: Cancel,
                         stage: (SpeedStage) -> Unit): SpeedResult {
        stage(SpeedStage.Preparing)
        val thermalStart = probe.thermal()
        val lease = try {
            engines.unload()                                  // load_s is the model's own load, timed apart
            engines.lease(modelId)
        } catch (e: InterruptedException) {
            throw CancellationException("stopped")
        } catch (e: Exception) {
            return SpeedResult(modelId, error = "did not load: ${e.message}", thermalStart = thermalStart)
        }
        val loadS = lease.loadS
        return lease.use {
            try {
                val pipeline = Pipeline(ChunkDecoder(lease.engine, lease.detector, rules, settings), modelId, clock)
                val audio = MemoryAudio(clip)
                val passes = contract.warmupPasses + contract.timedPasses
                var memory: Double? = null
                fun pass(): Double {
                    cancel.check()
                    val t0 = clock()
                    pipeline.run(audio, cancel = cancel)
                    val wall = clock() - t0
                    probe.memoryMb()?.let { m -> memory = maxOf(memory ?: m, m) }
                    return wall
                }
                for (i in 1..contract.warmupPasses) {
                    stage(SpeedStage.Measuring(i, passes))
                    pass()
                }
                val walls = (1..contract.timedPasses).map { i ->
                    stage(SpeedStage.Measuring(contract.warmupPasses + i, passes))
                    pass()
                }
                val (rtfPasses, rtf) = contract.rtf(walls)
                stage(SpeedStage.MeasuringLive)
                val rtfLive = probe.discardRecorder()?.use { pass() / contract.clipS }
                SpeedResult(
                    model = modelId, rtf = rtf, rtfLive = rtfLive, thermalEnd = probe.thermal(), loadS = loadS,
                    firstLoad = firstLoad, rtfPasses = rtfPasses, thermalStart = thermalStart, lowPower = probe.lowPower(),
                    peakMemMb = memory,
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                SpeedResult(modelId, error = "${e.javaClass.simpleName}: ${e.message}", loadS = loadS,
                            thermalStart = thermalStart, thermalEnd = probe.thermal())
            }
        }
    }
}

/** The outcome of a walk: every result (errors too), the choice, and why it stopped. */
data class SpeedRun(val results: List<SpeedResult>, val choice: SpeedChoice, val stop: WalkStop?, val cancelled: Boolean)

/**
 * The Android walk with its downloads. [install] makes a model installed (downloading it when needed) and throws
 * DownloadException when it cannot; [installed] says which models are on disk.
 */
/** How the walk measures one model (SpeedMeasure.measure; a fake in the tests). */
fun interface Measurer {
    fun measure(modelId: String, clip: FloatArray, firstLoad: Boolean?, cancel: Cancel, stage: (SpeedStage) -> Unit): SpeedResult
}

class SpeedWalker(
    private val catalogue: ModelCatalogue,
    private val contract: SpeedContract,
    private val measure: Measurer,
    private val probe: SpeedProbe,
    private val installed: () -> Set<String>,
    private val install: (modelId: String, Cancel, (Long, Long) -> Unit) -> Unit,
    private val firstLoad: (String) -> Boolean?,
) {
    fun run(clip: FloatArray, cancel: Cancel, stage: (String, SpeedStage) -> Unit): SpeedRun {
        val walk = AndroidWalk(catalogue.ladder, probe.totalRamBytes(), probe.freeBytes(), installed(), contract)
        var stop: WalkStop? = null
        try {
            while (true) {
                walk.freeBytes = probe.freeBytes()
                when (val step = walk.next()) {
                    is WalkStep.Stop -> {
                        stop = step.stop
                        break
                    }
                    is WalkStep.Measure -> {
                        cancel.check()
                        val model = step.model
                        val result = try {
                            if (model !in installed()) {
                                install(model, cancel) { bytes, total -> stage(model, SpeedStage.Downloading(bytes, total)) }
                            }
                            measure.measure(model, clip, firstLoad(model), cancel) { stage(model, it) }
                        } catch (e: DownloadException) {
                            if (e.kind == DownloadException.Kind.CANCELLED) throw CancellationException(e.message)
                            SpeedResult(model, error = e.message)
                        }
                        stage(model, if (result.error == null) SpeedStage.Done(result) else SpeedStage.NotMeasured(result.error!!))
                        walk.record(result)
                    }
                    is WalkStep.Skip, is WalkStep.AskLive -> break        // the iPhone's steps; never on Android
                }
            }
        } catch (_: CancellationException) {
            return SpeedRun(walk.results, walk.choice, null, cancelled = true)
        }
        // The rungs the walk did not reach, and why.
        when (val s = stop) {
            is WalkStop.Predicted -> stage(s.model, SpeedStage.NotMeasured(
                "predicted ${"%.2f".format(java.util.Locale.ROOT, s.predicted)} × real time: too slow"))
            is WalkStop.Ram -> stage(s.model, SpeedStage.NotMeasured("needs more memory than this phone has"))
            is WalkStop.Space -> stage(s.model, SpeedStage.NotMeasured("not enough free space"))
            else -> {}
        }
        return SpeedRun(walk.results, walk.choice, stop, cancelled = false)
    }
}
