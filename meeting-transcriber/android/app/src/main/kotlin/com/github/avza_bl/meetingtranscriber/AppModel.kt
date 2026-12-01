package com.github.avza_bl.meetingtranscriber

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import androidx.core.content.ContextCompat
import com.github.avza_bl.meetingtranscriber.audio.Microphone
import com.github.avza_bl.meetingtranscriber.audio.RecorderService
import com.github.avza_bl.meetingtranscriber.audio.RecordingEnd
import com.github.avza_bl.meetingtranscriber.audio.RecordingSession
import com.github.avza_bl.meetingtranscriber.audio.RecordingSnapshot
import com.github.avza_bl.meetingtranscriber.audio.WavAudio
import com.github.avza_bl.meetingtranscriber.core.CatalogueModel
import com.github.avza_bl.meetingtranscriber.core.Chunking
import com.github.avza_bl.meetingtranscriber.core.LanguageTable
import com.github.avza_bl.meetingtranscriber.core.MadeUpRules
import com.github.avza_bl.meetingtranscriber.core.MeetingFiles
import com.github.avza_bl.meetingtranscriber.core.MeetingFolder
import com.github.avza_bl.meetingtranscriber.core.MeetingName
import com.github.avza_bl.meetingtranscriber.core.MeetingState
import com.github.avza_bl.meetingtranscriber.core.MeetingStore
import com.github.avza_bl.meetingtranscriber.core.ModelCatalogue
import com.github.avza_bl.meetingtranscriber.core.PhoneState
import com.github.avza_bl.meetingtranscriber.core.SpeedChoice
import com.github.avza_bl.meetingtranscriber.core.SpeedContract
import com.github.avza_bl.meetingtranscriber.core.SpeedFile
import com.github.avza_bl.meetingtranscriber.core.SpeedKey
import com.github.avza_bl.meetingtranscriber.core.Transcript
import com.github.avza_bl.meetingtranscriber.core.TranscriptDocument
import com.github.avza_bl.meetingtranscriber.core.WavHeader
import com.github.avza_bl.meetingtranscriber.engine.Cancel
import com.github.avza_bl.meetingtranscriber.engine.ChunkDecoder
import com.github.avza_bl.meetingtranscriber.engine.CpuCores
import com.github.avza_bl.meetingtranscriber.engine.ENGINE_NAME
import com.github.avza_bl.meetingtranscriber.engine.EngineHolder
import com.github.avza_bl.meetingtranscriber.engine.LiveTrack
import com.github.avza_bl.meetingtranscriber.engine.LiveUpdate
import com.github.avza_bl.meetingtranscriber.engine.LiveWorker
import com.github.avza_bl.meetingtranscriber.engine.ModelDownloader
import com.github.avza_bl.meetingtranscriber.engine.ModelFiles
import com.github.avza_bl.meetingtranscriber.engine.SpeedMeasure
import com.github.avza_bl.meetingtranscriber.engine.SpeedStage
import com.github.avza_bl.meetingtranscriber.engine.SpeedWalker
import com.github.avza_bl.meetingtranscriber.engine.TranscribeSettings
import com.github.avza_bl.meetingtranscriber.engine.WhisperNative
import com.github.avza_bl.meetingtranscriber.export.Exporter
import com.github.avza_bl.meetingtranscriber.translate.Translator
import com.github.avza_bl.meetingtranscriber.work.Job
import com.github.avza_bl.meetingtranscriber.work.JobRunner
import com.github.avza_bl.meetingtranscriber.work.TranscribeService
import java.io.File
import java.io.IOException
import java.time.Instant
import java.util.concurrent.Executors
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update

/** One row of the meetings list. */
data class MeetingSummary(
    val folder: File,
    val title: String,
    /** The stamp of the folder name, for the date shown. */
    val stamp: String,
    val lengthS: Double,
    /** The languages of the transcript, most lines first. */
    val languages: List<String>,
    val state: MeetingState,
    val live: Boolean,
    val translations: Int,
)

/** The record screen while a recording runs. */
data class RecordingUi(
    val snapshot: RecordingSnapshot,
    val title: String,
    val live: Boolean,
    val liveUpdate: LiveUpdate? = null,
    val liveNote: String? = null,
    val canExtend: Boolean = true,
)

/** A job's progress, for the banner and the meeting screen. */
data class JobUi(val folder: File, val title: String, val phase: String, val fraction: Double?, val etaS: Double?) {
    val text: String get() = Texts.jobText(title, phase, fraction, etaS)
}

/** "This phone is slower than measured. Use <to> for the rest?" (spec 1.7.4). */
data class StepDownOffer(val from: String, val to: String)

/** The speed-check screen. */
data class SpeedCheckUi(
    val running: Boolean = false,
    val rows: Map<String, SpeedStage> = emptyMap(),
    /** The own-voice clip being recorded: seconds so far. */
    val ownVoiceS: Double? = null,
    val message: String? = null,
    val finished: Boolean = false,
)

/** The app's state and actions, shared by the screens and the two services (one process). It holds the application
 *  context only (init takes applicationContext), which lives as long as the process: no activity leaks through it. */
@SuppressLint("StaticFieldLeak")
object AppModel {
    private const val TAG = "MeetingTranscriber"

    lateinit var context: Context
        private set
    lateinit var prefs: Prefs
        private set
    lateinit var phone: PhoneInfo
        private set
    lateinit var store: MeetingStore
        private set
    lateinit var models: ModelFiles
        private set
    lateinit var exporter: Exporter
        private set

    val catalogue: ModelCatalogue by lazy { ModelCatalogue.bundled() }
    val rules: MadeUpRules by lazy { MadeUpRules.parse(asset("shared/made_up.json")) }
    val languages: LanguageTable by lazy { LanguageTable.parse(asset("shared/languages.json")) }
    val contract: SpeedContract by lazy { SpeedContract.parse(asset("shared/speed_contract.json")) }
    val translator: Translator by lazy { Translator { prefs.wifiOnly } }
    val threads: Int by lazy { CpuCores.threads() }
    val engines: EngineHolder by lazy {
        EngineHolder({ id -> modelFile(id) }, { models.ensureBundled(catalogue.vad) }, { threads })
    }
    val downloader: ModelDownloader by lazy {
        ModelDownloader(models, { canDownload() }, { phone.freeBytes() }, contract.spaceFactor)
    }

    val meetings = MutableStateFlow<List<MeetingSummary>>(emptyList())
    val recording = MutableStateFlow<RecordingUi?>(null)
    val job = MutableStateFlow<JobUi?>(null)
    val queue = MutableStateFlow<List<Job>>(emptyList())
    val speed = MutableStateFlow<SpeedFile?>(null)
    val speedCheck = MutableStateFlow(SpeedCheckUi())
    val stepDown = MutableStateFlow<StepDownOffer?>(null)
    val message = MutableStateFlow<String?>(null)
    val translationModels = MutableStateFlow<Set<String>>(emptySet())
    /** Bumped when files of a meeting change (a translation written), so an open meeting screen reads them again. */
    val revision = MutableStateFlow(0)

    private val background = Executors.newSingleThreadExecutor { Thread(it, "app-model") }
    private val speedThread = Executors.newSingleThreadExecutor { Thread(it, "speed-check") }
    private var speedCancel: Cancel? = null

    @Volatile
    var session: RecordingSession? = null
        private set
    private var liveWorker: LiveWorker? = null
    private var liveSource: WavAudio? = null

    @Volatile
    var jobCancel: Cancel? = null

    fun init(app: Context) {
        context = app.applicationContext
        prefs = Prefs(context)
        phone = PhoneInfo(context)
        store = MeetingStore(File(context.filesDir, "data"))
        models = ModelFiles(File(context.filesDir, "models"), catalogue) { path ->
            runCatching { context.assets.open("models/$path") }.getOrNull()
        }
        exporter = Exporter(File(context.filesDir, "export/${MeetingFiles.EXPORT_FOLDER}"), File(context.filesDir, "export-stems.json"))
        phone.contract = contract
        speed.value = readSpeed()
        background.execute {
            repairAtStart()
            refreshMeetingsNow()
            translationModels.value = runCatching { translator.downloaded() }.getOrDefault(emptySet())
        }
    }

    fun asset(path: String): String = context.assets.open(path).use { it.readBytes().toString(Charsets.UTF_8) }

    fun clip(): FloatArray = WavAudio.readAll(context.assets.open("shared/speedcheck/clip.wav").use { it.readBytes() })

    /** Loads the native libraries and the best ggml CPU variant (once); its name, or "" when no CPU backend loaded. */
    fun native(): String = WhisperNative.load(context.applicationInfo.nativeLibraryDir)

    fun modelFile(id: String): File {
        val model = catalogue.model(id) ?: throw IOException("unknown model $id")
        native()
        if (model.bundled) return models.ensureBundled(model)
        if (!models.isInstalled(model)) throw IOException("${model.label} is not on this phone: download it in Settings")
        return models.file(model)
    }

    fun label(id: String?): String = id?.let { catalogue.model(it)?.label?.substringBefore(",") } ?: "none"

    fun bundledModel(): CatalogueModel = catalogue.bundledModel ?: catalogue.models.first()

    // ---- the speed check's results ----

    private val speedFile: File get() = File(context.filesDir, "speed.json")

    private fun readSpeed(): SpeedFile? = runCatching { SpeedFile.parse(speedFile.readText()) }.getOrNull()

    fun writeSpeed(file: SpeedFile) {
        MeetingStore.writeAtomically(speedFile, file.toJson().write())
        speed.value = file
    }

    fun currentKey(): SpeedKey = SpeedKey(phone.device, phone.os, ENGINE_NAME, catalogue.revision,
                                          SpeedKey.androidCompute(threads, native().ifEmpty { "none" }))

    /** Why the speed check should run again; empty: the stored one holds. */
    fun remeasureReasons() = contract.remeasureReasons(speed.value?.key, currentKey())

    val choice: SpeedChoice get() = speed.value?.choice ?: SpeedChoice()

    /** The model for transcribing after a meeting: the speed check's choice, or the bundled model. */
    fun afterModel(): String = choice.afterModel?.takeIf { catalogue.model(it) != null } ?: bundledModel().id

    fun setChoice(after: String?, live: String?) {
        val s = speed.value ?: SpeedFile(currentKey(), MeetingFolder.timestamp(Instant.now()), "bundled", contract.clipS,
                                         emptyList(), SpeedChoice())
        writeSpeed(s.copy(choice = s.choice.copy(afterModel = after, liveModel = live, liveDefault = live != null && live == after,
                                                 manual = true)))
    }

    // ---- meetings ----

    fun refreshMeetings() = background.execute { refreshMeetingsNow() }

    private fun refreshMeetingsNow() {
        val list = store.folders().mapNotNull { folder ->
            val state = runCatching { store.readPhone(folder) }.getOrNull()
            val doc = if (store.hasTranscript(folder)) runCatching { store.readTranscript(folder) }.getOrNull() else null
            if (state == null && doc == null) return@mapNotNull null
            val langs = doc?.lines?.mapNotNull { it.lang }?.groupingBy { it }?.eachCount()?.entries
                ?.sortedByDescending { it.value }?.map { it.key } ?: emptyList()
            val audio = File(folder, MeetingFiles.AUDIO)
            val length = state?.recordedS?.takeIf { it > 0 } ?: WavHeader.seconds(WavHeader.dataBytes(audio.length()))
            MeetingSummary(
                folder = folder, title = Texts.meetingTitle(folder.name),
                stamp = MeetingFolder.parse(folder.name)?.first ?: "", lengthS = length, languages = langs,
                state = state?.state ?: MeetingState.DONE, live = state?.live ?: false,
                translations = exporter.translations(folder).size,
            )
        }
        meetings.value = list
    }

    /** At start-up (spec 1.2, flow F5): a recording cut short gets its header repaired and a note, and becomes
     *  unfinished; a job that was running when the app was closed waits for Continue. */
    private fun repairAtStart() {
        if (session != null) return
        for ((folder, seconds) in store.repairInterrupted()) {
            runCatching {
                val p = store.readPhone(folder)
                store.writePhone(p.copy(state = MeetingState.UNFINISHED, recordedS = seconds,
                                        notes = p.notes + Transcript.appClosedNote(seconds)), folder)
            }.onFailure { Log.w(TAG, "repair of $folder", it) }
        }
        for (folder in store.folders()) {
            val p = runCatching { store.readPhone(folder) }.getOrNull() ?: continue
            if (p.state == MeetingState.TRANSCRIBING) store.writePhone(p.copy(state = MeetingState.UNFINISHED), folder)
        }
    }

    fun phoneState(folder: File): PhoneState? = runCatching { store.readPhone(folder) }.getOrNull()

    fun transcript(folder: File): TranscriptDocument? =
        if (store.hasTranscript(folder)) runCatching { store.readTranscript(folder) }.getOrNull() else null

    /** Deletes the meeting's folder and its exported files. */
    fun delete(folder: File) {
        if (session?.folder == folder) return
        jobCancelFor(folder)
        queue.update { q -> q.filter { it.folder != folder } }
        background.execute {
            exporter.delete(folder)
            folder.deleteRecursively()
            refreshMeetingsNow()
        }
    }

    /** Renames a meeting: its folder `<stamp>-<name>` and its exported files. Returns why not, or null. */
    fun rename(folder: File, newName: String): String? {
        val name = MeetingName.clean(newName)
        MeetingName.problem(name)?.let { return it }
        val stamp = MeetingFolder.parse(folder.name)?.first ?: return "This meeting's folder has no time stamp."
        if (session?.folder == folder || job.value?.folder == folder) return "Wait until the recording or the job ends."
        val target = File(folder.parentFile, MeetingFolder.name(stamp, name.ifEmpty { null }))
        if (target == folder) return null
        if (target.exists()) return "Another meeting of that second has this name."
        if (!folder.renameTo(target)) return "The folder could not be renamed."
        runCatching { exporter.rename(folder, target) }.onFailure { message.value = "Exported files: ${it.message}" }
        queue.update { q -> q.map { if (it.folder == folder) it.copy(folder = target) else it } }
        refreshMeetings()
        return null
    }

    // ---- recording ----

    /**
     * Makes the meeting folder and starts the recorder service (from the visible screen: a microphone service cannot
     * start in the background). Returns why it did not start, or null.
     */
    fun startRecording(name: String, spoken: List<String>, translateTo: List<String>, live: Boolean, limitH: Int): String? {
        if (session != null) return "A recording is already running."
        if (!Microphone.permitted(context)) return "Allow the microphone first."
        val clean = MeetingName.clean(name)
        MeetingName.problem(clean)?.let { return it }
        val limitS = (limitH.coerceIn(1, 8) * 3600).toDouble()
        val need = RecordingSession.bytesNeeded(limitS)
        val free = phone.freeBytes()
        if (free < need) return "Not enough space for ${limitH} h: ${Texts.size(need)} needed, ${Texts.size(free)} free. " +
            "Choose a shorter limit or free some space."
        val model = if (live) choice.liveModel ?: afterModel() else afterModel()
        val folder = try {
            store.makeFolder(clean.ifEmpty { null })
        } catch (e: IOException) {
            return "The meeting folder could not be made: ${e.message}"
        }
        val state = PhoneState(
            state = MeetingState.RECORDING, created = MeetingFolder.timestamp(Instant.now()), limitS = limitS,
            spoken = spoken, translateTo = translateTo, model = model, engine = ENGINE_NAME, live = live,
        )
        store.writePhone(state, folder)
        if (live) jobCancel?.cancel(LIVE)                       // the engine goes to the live transcript
        recording.value = RecordingUi(RecordingSnapshot(folder, 0.0, limitS, 0f, false, null), Texts.meetingTitle(folder.name), live)
        val intent = Intent(context, RecorderService::class.java).setAction(RecorderService.ACTION_START)
            .putExtra(RecorderService.EXTRA_FOLDER, folder.path)
        return try {
            ContextCompat.startForegroundService(context, intent)
            refreshMeetings()
            null
        } catch (e: Exception) {
            recording.value = null
            folder.deleteRecursively()
            "The recording could not start: ${e.message}"
        }
    }

    /** Called by RecorderService on its start command. */
    fun beginSession(folder: File): RecordingSession? {
        session?.let { return it }
        val state = phoneState(folder) ?: return null
        val s = RecordingSession(context, folder, store, state, sessionListener)
        session = s
        s.start()
        return s
    }

    fun pauseRecording() = session?.pause()
    fun resumeRecording() = session?.resume()
    fun extendRecording() = session?.extend()
    fun stopRecording() = session?.stop()

    private val sessionListener = object : RecordingSession.Listener {
        override fun onSnapshot(snapshot: RecordingSnapshot) {
            val s = session ?: return
            recording.update { r ->
                (r ?: RecordingUi(snapshot, Texts.meetingTitle(snapshot.folder.name), false))
                    .copy(snapshot = snapshot, canExtend = s.canExtend)
            }
            RecorderService.update(context, snapshot)
        }

        override fun onNearLimit(session: RecordingSession) = Notifications.nearLimit(context, session.folder)

        override fun onStarted(session: RecordingSession) {
            val state = phoneState(session.folder) ?: return
            if (!state.live) return
            startLive(session, state)
        }

        override fun onEnded(session: RecordingSession, end: RecordingEnd, error: Throwable?) {
            liveWorker?.stop()
            liveWorker = null
            liveSource?.close()
            liveSource = null
            this@AppModel.session = null
            recording.value = null
            if (error != null) Log.w(TAG, "recording ended: $end", error)
            when (end) {
                RecordingEnd.FAILED -> message.value = "The recording failed: ${error?.message ?: "the microphone did not open"}"
                RecordingEnd.STORAGE -> message.value = "The recording stopped: the phone's storage is almost full."
                RecordingEnd.LIMIT -> message.value = "The recording stopped at its limit."
                RecordingEnd.STOPPED -> {}
            }
            val audio = File(session.folder, MeetingFiles.AUDIO)
            if (end != RecordingEnd.FAILED && audio.isFile) enqueue(Job(session.folder, Job.Kind.TRANSCRIBE), first = true)
            refreshMeetings()
        }
    }

    private fun startLive(session: RecordingSession, state: PhoneState) {
        val model = state.model ?: afterModel()
        val settings = TranscribeSettings.of(state.spoken, state.granularity)
        val source = WavAudio(session.audioFile) { session.samplesWritten }
        liveSource = source
        val track = LiveTrack(settings.granularity, source)
        val worker = LiveWorker(
            track, rules, model,
            openDecoder = {
                val lease = engines.lease(model)
                Pair(ChunkDecoder(lease.engine, lease.detector, rules, settings), lease)
            },
            checkpoint = { store.writeCheckpoint(it, session.folder) },
            publish = { update ->
                recording.update { r -> r?.copy(liveUpdate = update, liveNote = contract.liveBacklogText(update.backlogS)) }
            },
            onError = { e ->
                Log.w(TAG, "live", e)
                recording.update { r ->
                    r?.copy(liveNote = "Live transcription stopped: ${e.message ?: e.javaClass.simpleName}. The recording " +
                        "goes on; after Stop, the job transcribes what the live transcript has not.")
                }
            },
        )
        liveWorker = worker
        worker.start()
    }

    // ---- jobs ----

    const val LIVE = "live"

    /** Queues a job and starts the job service. [first]: ahead of the others (the meeting just recorded). */
    fun enqueue(job: Job, first: Boolean = false) {
        queue.update { q ->
            val rest = q.filter { it.folder != job.folder || it.kind != job.kind }
            if (first) listOf(job) + rest else rest + job
        }
        kick()
    }

    /** Whether a queued job can run now: none while a live recording holds the engine ([nextJob]). */
    fun canRunJob(): Boolean = queue.value.isNotEmpty() && !(session != null && recording.value?.live == true)

    /** Starts the job service when jobs wait (it cannot start from the background on Android 12 and later: then the
     *  jobs wait until the app is opened again). */
    fun kick() {
        if (!canRunJob()) return
        try {
            ContextCompat.startForegroundService(context, Intent(context, TranscribeService::class.java))
        } catch (e: Exception) {
            Log.w(TAG, "job service not started", e)
        }
    }

    /** The next job, or null; none while a live recording holds the engine. */
    fun nextJob(): Job? {
        if (session != null && recording.value?.live == true) return null
        var taken: Job? = null
        queue.update { q ->
            taken = q.firstOrNull()
            if (q.isEmpty()) q else q.drop(1)
        }
        return taken
    }

    fun requeue(job: Job) = queue.update { q -> q + job }

    private fun jobCancelFor(folder: File) {
        if (job.value?.folder == folder) jobCancel?.cancel("deleted")
    }

    fun cancelJob() = jobCancel?.cancel("by the user")

    /** Runs one job on the service's thread. */
    fun run(job: Job) = JobRunner.run(job)

    // ---- the speed check ----

    fun startSpeedCheck(ownVoice: Boolean) {
        if (speedCheck.value.running) return
        if (session != null || this.job.value != null) {
            speedCheck.value = speedCheck.value.copy(message = "Wait until the recording and the job end: they use the same processor.")
            return
        }
        val cancel = Cancel()
        speedCancel = cancel
        speedCheck.value = SpeedCheckUi(running = true)
        speedThread.execute {
            try {
                val clip = if (ownVoice) recordOwnVoice(cancel) else clip()
                runSpeedCheck(clip, if (ownVoice) "own-voice" else "bundled", cancel)
            } catch (e: Exception) {
                speedCheck.update { it.copy(running = false, ownVoiceS = null, message = "The speed check stopped: ${e.message}") }
            }
        }
    }

    fun cancelSpeedCheck() = speedCancel?.cancel("by the user")

    /** "Use my own voice (30 s)": 30 s from the microphone at the meeting's settings. */
    private fun recordOwnVoice(cancel: Cancel): FloatArray {
        val n = (contract.clipS * Chunking.RATE).toInt()
        val out = FloatArray(n)
        var have = 0
        Microphone.open(context).use { mic ->
            while (have < n) {
                cancel.check()
                val block = mic.read() ?: continue
                val k = minOf(block.size, n - have)
                for (i in 0 until k) out[have + i] = block[i] / 32768f
                have += k
                speedCheck.update { it.copy(ownVoiceS = have.toDouble() / Chunking.RATE) }
            }
        }
        speedCheck.update { it.copy(ownVoiceS = null) }
        return out
    }

    private fun runSpeedCheck(clip: FloatArray, clipName: String, cancel: Cancel) {
        native()
        val settings = TranscribeSettings.of(prefs.defaultSpoken, "auto")
        val measure = SpeedMeasure(contract, rules, settings, engines, phone)
        val walker = SpeedWalker(
            catalogue, contract, measure, phone, installed = { models.installed() },
            install = { id, c, progress -> downloader.install(catalogue.model(id)!!, c, progress) },
            firstLoad = { id -> id !in prefs.loadedModels },
        )
        val run = walker.run(clip, cancel) { model, stage ->
            if (stage is SpeedStage.Done) prefs.loadedModels = prefs.loadedModels + model
            speedCheck.update { it.copy(rows = it.rows + (model to stage)) }
        }
        if (run.results.any { it.error == null }) {
            val old = speed.value
            writeSpeed(SpeedFile(currentKey(), MeetingFolder.timestamp(Instant.now()), clipName, contract.clipS, run.results,
                                 run.choice, old?.rtfJobs ?: emptyMap()))
        }
        engines.unload()
        speedCheck.update {
            it.copy(running = false, finished = !run.cancelled,
                    message = if (run.cancelled) "Stopped: what was measured is kept." else null)
        }
    }

    // ---- models ----

    fun downloadModel(id: String, progress: (Long, Long) -> Unit): String? = try {
        downloader.install(catalogue.model(id)!!, Cancel(), progress)
        null
    } catch (e: Exception) {
        e.message ?: "Download failed"
    }

    /** Whether downloads may run now: an unmetered network, or any network when mobile data is allowed. */
    fun canDownload(): Boolean = phone.unmetered() || (!prefs.wifiOnly && phone.online())

    /** Downloads one ML Kit language; returns why not, or null. */
    fun downloadTranslation(code: String): String? {
        if (!canDownload()) return "Connect to Wi-Fi to download, or allow mobile data in Settings."
        translator.download(code)
        translationModels.value = runCatching { translator.downloaded() }.getOrDefault(translationModels.value)
        return null
    }

    fun deleteModel(id: String) {
        val model = catalogue.model(id) ?: return
        if (engines.isBusy) {
            message.value = "Wait until the speech engine is free."
            return
        }
        engines.unload()
        models.delete(model)
    }

    fun deviceSummary(): String = "${phone.device}, Android ${phone.os} (API ${Build.VERSION.SDK_INT})"
}
