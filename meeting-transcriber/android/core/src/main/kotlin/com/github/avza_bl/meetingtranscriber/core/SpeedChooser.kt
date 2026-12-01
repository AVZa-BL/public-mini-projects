package com.github.avza_bl.meetingtranscriber.core

import java.io.File

// The speed check's rules (shared/speed_contract.json "rules", the same on the iPhone and on Android): choose(), the
// walk up the Android ladder and down the iPhone one (both, because the rules and the vectors are shared), the running
// RTF over real jobs, the step-down offer, the live backlog text, when to measure again, and speed.json. Measuring
// itself is the app's.

/** shared/speed_contract.json. */
data class SpeedContract(
    val clipS: Double,
    val warmupPasses: Int,
    val timedPasses: Int,
    val afterMax: Double,
    val liveMax: Double,
    val predictMax: Double,
    /** Model family -> rank: tiny 1, base 2, small 3, turbo 4. */
    val families: Map<String, Int>,
    /** "<next family>/<family>" -> how much slower the next rung is predicted to be (Android). */
    val costRatio: Map<String, Double>,
    val memMarginMb: Double,
    val ramGateGb: Map<String, Double>,
    val spaceFactor: Double,
    val jobEmaAlpha: Double,
    val stepDownRtf: Double,
    val stepDownAfterAudioS: Double,
    val liveBacklogS: Double,
    val thermalStates: List<String>,
    val hotStates: List<String>,
    val androidThermal: Map<String, String>,
    val mb: Double,
    val gb: Double,
    val tolerance: Double,
) {
    companion object {
        fun parse(text: String): SpeedContract {
            val v = Json.parse(text)
            val schema = v["schema"].int
            require(schema == 1) { "speed_contract.json: schema $schema, expected 1" }
            fun d(key: String) = v[key].double ?: throw IllegalArgumentException("speed_contract.json: no $key")
            return SpeedContract(
                clipS = d("clip_s"), warmupPasses = v["warmup_passes"].int!!, timedPasses = v["timed_passes"].int!!,
                afterMax = d("after_max"), liveMax = d("live_max"), predictMax = d("predict_max"),
                families = v["families"].obj.mapValues { it.value.int!! },
                costRatio = v["cost_ratio"].obj.mapValues { it.value.double!! },
                memMarginMb = d("mem_margin_mb"), ramGateGb = v["ram_gate_gb"].obj.mapValues { it.value.double!! },
                spaceFactor = d("space_factor"), jobEmaAlpha = d("job_ema_alpha"), stepDownRtf = d("step_down_rtf"),
                stepDownAfterAudioS = d("step_down_after_audio_s"), liveBacklogS = d("live_backlog_s"),
                thermalStates = v["thermal_states"].strings, hotStates = v["hot_states"].strings,
                androidThermal = v["android_thermal"].obj.mapValues { it.value.string!! },
                mb = v["units"]["mb"].double!!, gb = v["units"]["gb"].double!!, tolerance = d("tolerance"),
            )
        }

        fun read(file: File) = parse(file.readText(Charsets.UTF_8))

        /** The first two dot-separated parts of a version, a missing minor read as 0: "26.1.2" -> "26.1", "16" -> "16.0". */
        fun majorMinor(version: String): String = (version.split(".") + "0").take(2).joinToString(".")
    }

    // Comparisons ("Numbers are compared with an allowance of 'tolerance'")

    /** a <= b, within the tolerance. */
    fun atMost(a: Double, b: Double) = a <= b + tolerance

    /** a > b, beyond the tolerance. */
    fun above(a: Double, b: Double) = a > b + tolerance

    // Results

    /** A pass's rtf is its wall seconds / clip_s; the worse (larger) of the timed passes counts. */
    fun rtf(wallSeconds: List<Double>): Pair<List<Double>, Double?> {
        val passes = wallSeconds.map { it / clipS }
        return Pair(passes, passes.maxOrNull())
    }

    fun passesAfter(r: SpeedResult): Boolean = r.error == null && r.rtf != null && atMost(r.rtf, afterMax)

    fun passesLive(r: SpeedResult): Boolean = r.error == null && r.rtfLive != null && atMost(r.rtfLive, liveMax)

    /** Whether a thermal state name marks a result as measured while hot. */
    fun isHot(state: String?): Boolean = state != null && state in hotStates

    /** Android: PowerManager.getCurrentThermalStatus() (0 to 6) as a state name. */
    fun androidThermalState(status: Int): String? = androidThermal[status.toString()]

    /** choose(results, ladder) of the rules: the model for transcribing after the meeting (never none while a result
     *  has no error), the model for live transcription, and whether live is the default. */
    fun choose(results: List<SpeedResult>, ladder: List<LadderModel>): SpeedChoice {
        val rank = HashMap<String, Int>()
        for (m in ladder) rank.putIfAbsent(m.id, m.rank)
        val ok = results.filter { it.error == null && it.model in rank }
        if (ok.isEmpty()) return SpeedChoice()
        fun highest(items: List<SpeedResult>): SpeedResult? {
            var best: SpeedResult? = null
            for (r in items) if (best == null || rank.getValue(r.model) > rank.getValue(best.model)) best = r
            return best
        }
        fun lowest(items: List<SpeedResult>): SpeedResult? {
            var best: SpeedResult? = null
            for (r in items) if (best == null || rank.getValue(r.model) < rank.getValue(best.model)) best = r
            return best
        }
        val good = highest(ok.filter(::passesAfter))
        val after = good ?: lowest(ok)!!
        val live = highest(ok.filter(::passesLive))
        return SpeedChoice(
            afterModel = after.model, slow = good == null, liveModel = live?.model,
            liveDefault = live != null && live.model == after.model, hot = ok.any { isHot(it.thermalEnd) },
        )
    }

    // Gates

    /** Memory (iPhone): available bytes >= model bytes + mem_margin_mb. */
    fun memoryAllows(model: LadderModel, availableBytes: Long): Boolean =
        availableBytes.toDouble() >= model.bytes.toDouble() + memMarginMb * mb

    /** Space (both): free bytes >= model bytes * space_factor; a model on disk, or bundled, needs none. */
    fun spaceAllows(model: LadderModel, freeBytes: Long, onDisk: Set<String>): Boolean =
        model.bundled || model.id in onDisk || atMost(model.bytes.toDouble() * spaceFactor, freeBytes.toDouble())

    /** RAM (Android): a family named in ram_gate_gb needs that much total RAM. */
    fun ramAllows(model: LadderModel, totalRamBytes: Long): Boolean {
        val need = ramGateGb[model.family] ?: return true
        return totalRamBytes.toDouble() >= need * gb
    }

    // Real jobs

    /** The running RTF of a model over real jobs: the first job sets it, each later one moves it by job_ema_alpha; a job
     *  without audio changes nothing. */
    fun runningRtf(current: Double?, audioS: Double, procS: Double): Double? {
        if (audioS <= 0) return current
        val rtf = procS / audioS
        return if (current == null) rtf else jobEmaAlpha * rtf + (1 - jobEmaAlpha) * current
    }

    /** The record screen's text for a live backlog, or null. */
    fun liveBacklogText(backlogS: Double): String? =
        if (above(backlogS, liveBacklogS)) "Live is ${Math.floor(backlogS).toLong()} s behind: the rest is finished after Stop"
        else null

    /** Why to measure again, in key order; empty: the stored measurement holds. */
    fun remeasureReasons(stored: SpeedKey?, current: SpeedKey): List<RemeasureReason> {
        if (stored == null) return listOf(RemeasureReason.NO_MEASUREMENT)
        val reasons = ArrayList<RemeasureReason>()
        if (stored.device != current.device) reasons.add(RemeasureReason.DEVICE)
        if (majorMinor(stored.os) != majorMinor(current.os)) reasons.add(RemeasureReason.OS)
        if (stored.engine != current.engine) reasons.add(RemeasureReason.ENGINE)
        if (stored.catalogue != current.catalogue) reasons.add(RemeasureReason.CATALOGUE)
        if (stored.compute != current.compute) reasons.add(RemeasureReason.COMPUTE)
        return reasons
    }
}

enum class RemeasureReason(val id: String) {
    NO_MEASUREMENT("no_measurement"), DEVICE("device"), OS("os"), ENGINE("engine"), CATALOGUE("catalogue"), COMPUTE("compute")
}

/** One rung of a ladder. [rank] grows with size: tiny 1, base 2, small 3, large/turbo 4. A [bundled] model (Android's
 *  tiny) is inside the app: it needs no download and no space. */
data class LadderModel(val id: String, val rank: Int, val family: String, val bytes: Long, val bundled: Boolean = false)

/** One model's measurement (a `results` entry of speed.json). The choice uses model, rtf, rtfLive, thermalEnd and
 *  error; the rest is reported. [error] null: measured; else why not (a failed download, a model that did not load). */
data class SpeedResult(
    val model: String,
    val rtf: Double? = null,
    /** null when live was not measured. */
    val rtfLive: Double? = null,
    val thermalEnd: String? = null,
    val error: String? = null,
    val loadS: Double? = null,
    val firstLoad: Boolean? = null,
    val rtfPasses: List<Double>? = null,
    val tokensPerS: Double? = null,
    val thermalStart: String? = null,
    val lowPower: Boolean? = null,
    val peakMemMb: Double? = null,
) {
    fun toJson(): Json = Json.obj(
        "model" to Json.Str(model), "load_s" to Json.of(loadS), "first_load" to Json.of(firstLoad),
        "rtf_passes" to (rtfPasses?.let { p -> Json.Arr(p.map { Json.Num(it) }) } ?: Json.Null), "rtf" to Json.of(rtf),
        "rtf_live" to Json.of(rtfLive), "tokens_per_s" to Json.of(tokensPerS), "thermal_start" to Json.of(thermalStart),
        "thermal_end" to Json.of(thermalEnd), "low_power" to Json.of(lowPower), "peak_mem_mb" to Json.of(peakMemMb),
        "error" to Json.of(error),
    )

    companion object {
        fun fromJson(v: Json) = SpeedResult(
            model = v["model"].string!!, rtf = v["rtf"].double, rtfLive = v["rtf_live"].double,
            thermalEnd = v["thermal_end"].string, error = v["error"].string, loadS = v["load_s"].double,
            firstLoad = v["first_load"].bool, rtfPasses = (v["rtf_passes"] as? Json.Arr)?.items?.map { it.double!! },
            tokensPerS = v["tokens_per_s"].double, thermalStart = v["thermal_start"].string, lowPower = v["low_power"].bool,
            peakMemMb = v["peak_mem_mb"].double,
        )
    }
}

/** What the speed check chose (speed.json "choice"). */
data class SpeedChoice(
    /** The model for transcribing after the meeting; null only when no model could be measured. */
    val afterModel: String? = null,
    /** No model passed after_max: the smallest measured one, which is slow on this phone. */
    val slow: Boolean = false,
    val liveModel: String? = null,
    /** Live transcription is offered by default: the live model is the after model. */
    val liveDefault: Boolean = false,
    /** A result was measured while the phone was hot. */
    val hot: Boolean = false,
    /** The user chose the model in Settings. */
    val manual: Boolean = false,
) {
    fun toJson(): Json = Json.obj(
        "after_model" to Json.of(afterModel), "slow" to Json.Bool(slow), "live_model" to Json.of(liveModel),
        "live_default" to Json.Bool(liveDefault), "hot" to Json.Bool(hot), "manual" to Json.Bool(manual),
    )

    companion object {
        fun fromJson(v: Json) = SpeedChoice(
            afterModel = v["after_model"].string, slow = v["slow"].bool ?: false, liveModel = v["live_model"].string,
            liveDefault = v["live_default"].bool ?: false, hot = v["hot"].bool ?: false, manual = v["manual"].bool ?: false,
        )
    }
}

/** What a measurement was made on; another key means measuring again. */
data class SpeedKey(val device: String, val os: String, val engine: String, val catalogue: String, val compute: String) {
    fun toJson(): Json = Json.obj(
        "device" to Json.Str(device), "os" to Json.Str(os), "engine" to Json.Str(engine), "catalogue" to Json.Str(catalogue),
        "compute" to Json.Str(compute),
    )

    companion object {
        fun fromJson(v: Json) = SpeedKey(
            v["device"].string!!, v["os"].string!!, v["engine"].string!!, v["catalogue"].string!!, v["compute"].string!!,
        )

        /** Android's compute key (spec 3.4): `cpu:<threads>t:<ggml CPU variant>`, e.g. "cpu:4t:android_armv8.2_2". */
        fun androidCompute(threads: Int, cpuVariant: String) = "cpu:${threads}t:$cpuVariant"
    }
}

/** speed.json, in the app's storage: what was measured, on what, and what was chosen. [clip] is "bundled" or
 *  "own-voice"; [rtfJobs] is model -> the running RTF of its real jobs. */
data class SpeedFile(
    val key: SpeedKey,
    val measuredAt: String,
    val clip: String,
    val clipS: Double,
    val results: List<SpeedResult>,
    val choice: SpeedChoice,
    val rtfJobs: Map<String, Double> = emptyMap(),
    val schema: Int = 1,
) {
    fun toJson(): Json = Json.obj(
        "schema" to Json.of(schema), "key" to key.toJson(), "measured_at" to Json.Str(measuredAt), "clip" to Json.Str(clip),
        "clip_s" to Json.Num(clipS), "results" to Json.Arr(results.map { it.toJson() }), "choice" to choice.toJson(),
        "rtf_jobs" to Json.Obj(rtfJobs.mapValues { Json.Num(it.value) }),
    )

    companion object {
        fun parse(text: String): SpeedFile {
            val v = Json.parse(text)
            return SpeedFile(
                key = SpeedKey.fromJson(v["key"]), measuredAt = v["measured_at"].string ?: "", clip = v["clip"].string ?: "",
                clipS = v["clip_s"].double ?: 0.0, results = v["results"].array.map(SpeedResult::fromJson),
                choice = SpeedChoice.fromJson(v["choice"]), rtfJobs = v["rtf_jobs"].obj.mapValues { it.value.double!! },
                schema = v["schema"].int ?: 1,
            )
        }
    }
}

// Walking the ladder

enum class SkipReason(val id: String) { MEMORY("memory"), SPACE("space") }

sealed interface WalkStop {
    /** iPhone: a model passed after and live. */
    data object Passed : WalkStop

    /** iPhone: the user did not want a smaller model measured for live. */
    data object Declined : WalkStop

    data object LadderEnd : WalkStop

    /** Android: the model's measurement failed. */
    data class Error(val model: String) : WalkStop

    /** Android: the model did not pass after. */
    data class Slow(val model: String) : WalkStop

    /** Android: the next model's predicted RTF is above predict_max. */
    data class Predicted(val model: String, val predicted: Double) : WalkStop

    data class Ram(val model: String) : WalkStop

    data class Space(val model: String) : WalkStop
}

/** One step of a walk. */
sealed interface WalkStep {
    /** Download (if needed) and measure the model, then call record. Android gives the predicted RTF. */
    data class Measure(val model: String, val predicted: Double? = null) : WalkStep

    /** iPhone: a candidate left out by a gate. */
    data class Skip(val model: String, val reason: SkipReason) : WalkStep

    /** iPhone: ask "Live transcription needs a smaller model (download N MB). Measure it?", then call answer. */
    data class AskLive(val model: String) : WalkStep

    data class Stop(val stop: WalkStop) : WalkStep
}

/**
 * Android's walk, bottom-up (the tiny model is bundled): measure, then climb while each measured model passes after and
 * the next one's predicted RTF, RAM and space allow it. Call [next]; after [WalkStep.Measure] call [record].
 * [totalRamBytes] and [freeBytes] can be updated before each [next].
 */
class AndroidWalk(
    val ladder: List<LadderModel>,
    var totalRamBytes: Long,
    var freeBytes: Long,
    onDisk: Set<String>,
    val contract: SpeedContract,
) {
    val rungs: List<LadderModel> = ladder.sortedBy { it.rank }          // stable: the first of a rank stays first
    val onDisk: MutableSet<String> = onDisk.toMutableSet()
    private val measured = ArrayList<SpeedResult>()
    val results: List<SpeedResult> get() = measured.toList()
    private var pending: Pair<LadderModel, Double?>? = rungs.firstOrNull()?.let { Pair(it, null) }
    private var position = 0
    private var stopped: WalkStop? = if (rungs.isEmpty()) WalkStop.LadderEnd else null

    fun next(): WalkStep {
        stopped?.let { return WalkStep.Stop(it) }
        pending?.let { return WalkStep.Measure(it.first.id, it.second) }
        return WalkStep.Stop(WalkStop.LadderEnd)
    }

    fun record(result: SpeedResult) {
        val current = pending ?: return
        val last = current.first
        val r = result.copy(model = last.id)
        measured.add(r)
        pending = null
        onDisk.add(last.id)
        if (r.error != null) {
            stopped = WalkStop.Error(last.id)
            return
        }
        if (!contract.passesAfter(r)) {
            stopped = WalkStop.Slow(last.id)
            return
        }
        position++
        if (position >= rungs.size) {
            stopped = WalkStop.LadderEnd
            return
        }
        val next = rungs[position]
        val ratio = contract.costRatio["${next.family}/${last.family}"]
        val rtf = r.rtf
        if (ratio == null || rtf == null) {
            stopped = WalkStop.LadderEnd                       // no prediction for this pair: the climb ends
            return
        }
        val predicted = rtf * ratio
        stopped = when {
            contract.above(predicted, contract.predictMax) -> WalkStop.Predicted(next.id, predicted)
            !contract.ramAllows(next, totalRamBytes) -> WalkStop.Ram(next.id)
            !contract.spaceAllows(next, freeBytes, onDisk) -> WalkStop.Space(next.id)
            else -> {
                pending = Pair(next, predicted)
                null
            }
        }
    }

    val choice: SpeedChoice get() = contract.choose(measured, ladder)
}

/**
 * The iPhone's walk, top-down: the ladder's models WhisperKit lists as supported, largest first, each through the memory
 * and space gates; it stops at the first model that passes after and live. Ported because the rules and the vectors
 * are shared; the Android app uses [AndroidWalk].
 */
class IPhoneWalk(
    val ladder: List<LadderModel>,
    supported: List<String>,
    var availableBytes: Long,
    var freeBytes: Long,
    onDisk: Set<String>,
    val contract: SpeedContract,
) {
    val candidates: List<LadderModel> = ladder.filter { it.id in supported }.sortedByDescending { it.rank }
    val onDisk: MutableSet<String> = onDisk.toMutableSet()
    private val measured = ArrayList<SpeedResult>()
    val results: List<SpeedResult> get() = measured.toList()
    private var index = 0
    private var pendingMeasure: LadderModel? = null
    private var pendingAsk: LadderModel? = null
    private var stopped: WalkStop? = null

    fun next(): WalkStep {
        stopped?.let { return WalkStep.Stop(it) }
        pendingMeasure?.let { return WalkStep.Measure(it.id) }
        pendingAsk?.let { return WalkStep.AskLive(it.id) }
        if (index >= candidates.size) {
            stopped = WalkStop.LadderEnd
            return WalkStep.Stop(WalkStop.LadderEnd)
        }
        val m = candidates[index]
        if (!contract.memoryAllows(m, availableBytes)) {
            index++
            return WalkStep.Skip(m.id, SkipReason.MEMORY)
        }
        if (!contract.spaceAllows(m, freeBytes, onDisk)) {
            index++
            return WalkStep.Skip(m.id, SkipReason.SPACE)
        }
        if (measured.any(contract::passesAfter)) {                 // only a live model is still wanted
            pendingAsk = m
            return WalkStep.AskLive(m.id)
        }
        pendingMeasure = m
        return WalkStep.Measure(m.id)
    }

    /** The user's answer to [WalkStep.AskLive]. */
    fun answer(yes: Boolean) {
        val m = pendingAsk ?: return
        pendingAsk = null
        if (yes) pendingMeasure = m else stopped = WalkStop.Declined
    }

    /** The measurement asked for by [WalkStep.Measure]. */
    fun record(result: SpeedResult) {
        val m = pendingMeasure ?: return
        val r = result.copy(model = m.id)
        measured.add(r)
        pendingMeasure = null
        index++
        onDisk.add(m.id)
        if (contract.passesAfter(r) && contract.passesLive(r)) stopped = WalkStop.Passed
    }

    val choice: SpeedChoice get() = contract.choose(measured, ladder)
}

/** The step-down offer within one job: when the running RTF stays above step_down_rtf for step_down_after_audio_s of
 *  audio, offer the next smaller model (once; it applies from the next job). */
class StepDownWatch(private val contract: SpeedContract, private val smallerExists: Boolean) {
    var offered = false
        private set
    private var streakStart: Double? = null
    private var previousAudioS = 0.0

    /** One cumulative update of the job (audio seconds done, processing seconds spent). True: offer it now. */
    fun update(audioS: Double, procS: Double): Boolean {
        try {
            if (audioS <= 0 || !contract.above(procS / audioS, contract.stepDownRtf)) {
                streakStart = null
                return false
            }
            val start = streakStart ?: previousAudioS.also { streakStart = it }
            if (offered || !smallerExists || !contract.atMost(contract.stepDownAfterAudioS, audioS - start)) return false
            offered = true
            return true
        } finally {
            previousAudioS = audioS
        }
    }
}
