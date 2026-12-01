package com.github.avza_bl.meetingtranscriber.work

import android.util.Log
import com.github.avza_bl.meetingtranscriber.AppModel
import com.github.avza_bl.meetingtranscriber.JobUi
import com.github.avza_bl.meetingtranscriber.Notifications
import com.github.avza_bl.meetingtranscriber.StepDownOffer
import com.github.avza_bl.meetingtranscriber.Texts
import com.github.avza_bl.meetingtranscriber.audio.WavAudio
import com.github.avza_bl.meetingtranscriber.core.ChunkCheckpoint
import com.github.avza_bl.meetingtranscriber.core.MeetingFiles
import com.github.avza_bl.meetingtranscriber.core.MeetingFolder
import com.github.avza_bl.meetingtranscriber.core.MeetingState
import com.github.avza_bl.meetingtranscriber.core.PhoneState
import com.github.avza_bl.meetingtranscriber.core.StepDownWatch
import com.github.avza_bl.meetingtranscriber.core.TranscriptDocument
import com.github.avza_bl.meetingtranscriber.engine.Cancel
import com.github.avza_bl.meetingtranscriber.engine.ChunkDecoder
import com.github.avza_bl.meetingtranscriber.engine.ENGINE_NAME
import com.github.avza_bl.meetingtranscriber.engine.ENGINE_NOTE
import com.github.avza_bl.meetingtranscriber.engine.Pipeline
import com.github.avza_bl.meetingtranscriber.engine.PipelineProgress
import com.github.avza_bl.meetingtranscriber.engine.TranscribeSettings
import com.github.avza_bl.meetingtranscriber.engine.monotonicSeconds
import java.io.File
import java.time.Instant
import java.util.concurrent.CancellationException
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/** A queued piece of work on one meeting. */
data class Job(
    val folder: File,
    val kind: Kind,
    /** AGAIN: the model to transcribe with. */
    val model: String? = null,
    /** TRANSLATE: the targets' English names. */
    val targets: List<String> = emptyList(),
) {
    enum class Kind {
        /** Transcribe, or continue an unfinished transcription (the finished chunks are reused). */
        TRANSCRIBE,

        /** Transcribe again from the start, with [model]. */
        AGAIN,

        /** Translate the finished transcript into [targets] (added to the meeting's translate_to). */
        TRANSLATE,
    }
}

/**
 * One job (spec 2.5, the same steps on Android): the pipeline over audio.wav with the meeting's finished chunks reused,
 * then transcript.json, the export folder files, and the translations the meeting asks for. A cancel (the system's
 * time limit, a live recording that needs the engine, a delete) leaves the meeting unfinished with its checkpoint, so
 * Continue goes on where it stopped.
 */
object JobRunner {
    private const val TAG = "JobRunner"

    /**
     * One job at a time in the process. After onTimeout the stopped service's worker may still be ending its job
     * (a VAD window, a decode until the abort lands, an ML Kit call) when a new service starts one: the new job waits.
     */
    private val one = ReentrantLock()

    fun run(job: Job) = one.withLock { runOne(job) }

    private fun runOne(job: Job) {
        val app = AppModel
        val cancel = Cancel()
        app.jobCancel = cancel
        val title = Texts.meetingTitle(job.folder.name)
        var transcribed = false
        try {
            if (job.kind != Job.Kind.TRANSLATE) {
                transcribe(job, title, cancel)
                transcribed = true
            }
            translate(job, title, cancel)
        } catch (e: CancellationException) {
            // The writes here can fail as the job's did (the storage is full): logged, never thrown on the jobs thread.
            runCatching {
                setState(job.folder, MeetingState.UNFINISHED, onlyIf = MeetingState.TRANSCRIBING)
                if (cancel.reason == AppModel.LIVE) {
                    when {
                        // The transcript is written and its checkpoints removed: only the translation is left.
                        transcribed -> app.phoneState(job.folder)?.translateTo?.takeIf { it.isNotEmpty() }?.let {
                            app.requeue(Job(job.folder, Job.Kind.TRANSLATE, targets = it))
                        }
                        job.kind == Job.Kind.AGAIN -> app.requeue(job.copy(kind = Job.Kind.TRANSCRIBE))
                        else -> app.requeue(job)
                    }
                }
            }.onFailure { Log.w(TAG, "after the cancel of ${job.folder.name}", it) }
        } catch (e: Exception) {
            Log.w(TAG, "job ${job.kind} of ${job.folder.name}", e)
            runCatching { setState(job.folder, MeetingState.FAILED, onlyIf = MeetingState.TRANSCRIBING) }
                .onFailure { Log.w(TAG, "state of ${job.folder.name}", it) }
            app.message.value = "$title: ${e.message ?: e.javaClass.simpleName}"
        } finally {
            if (app.jobCancel === cancel) {
                app.jobCancel = null
                app.job.value = null
            }
            app.refreshMeetings()
            app.revision.value++
        }
    }

    /** After a job that did not finish: [state], or Done when an earlier transcript still stands (Transcribe again). */
    private fun setState(folder: File, state: MeetingState, onlyIf: MeetingState? = null) {
        val p = AppModel.phoneState(folder) ?: return
        if (onlyIf != null && p.state != onlyIf) return
        AppModel.store.writePhone(p.copy(state = if (AppModel.store.hasTranscript(folder)) MeetingState.DONE else state), folder)
    }

    private fun transcribe(job: Job, title: String, cancel: Cancel) {
        val app = AppModel
        val store = app.store
        val folder = job.folder
        var phone = store.readPhone(folder)
        val model = job.model ?: phone.model ?: app.afterModel()
        val audio = File(folder, MeetingFiles.AUDIO)
        if (!audio.isFile) throw java.io.IOException("the meeting has no audio")
        if (job.kind == Job.Kind.AGAIN) {
            store.removeCheckpoints(folder)
        } else {
            removeOtherModels(folder, model)                    // a different model restarts from zero
        }
        phone = phone.copy(state = MeetingState.TRANSCRIBING, model = model, engine = ENGINE_NAME)
        store.writePhone(phone, folder)
        app.refreshMeetings()
        app.job.value = JobUi(folder, title, "Waiting for the speech engine:", null, null)
        app.modelFile(model)
        val started = Instant.now()
        val lease = app.engines.lease(model)
        cancel.onCancel { lease.abort() }                       // a cancel stops the chunk being decoded, too
        lease.use {
            cancel.check()
            val settings = TranscribeSettings.of(phone.spoken, phone.granularity)
            val pipeline = Pipeline(ChunkDecoder(lease.engine, lease.detector, app.rules, settings), model)
            val smaller = app.catalogue.models.filter { m -> m.rank < (app.catalogue.model(model)?.rank ?: 0) }
                .maxByOrNull { it.rank }
            val watch = StepDownWatch(app.contract, smaller != null)
            val estimate = app.speed.value?.rtfJobs?.get(model)
                ?: app.speed.value?.results?.firstOrNull { it.model == model && it.error == null }?.rtf
            var thermalMax = app.phone.thermalStatus()
            var last: PipelineProgress? = null
            val t0 = monotonicSeconds()
            app.job.value = JobUi(folder, title, "Transcribing", 0.0, null)
            val lines = WavAudio(audio).use { source ->
                pipeline.run(
                    source, store.checkpoints(folder, model),
                    checkpoint = { store.writeCheckpoint(it, folder) },
                    progress = { p ->
                        last = p
                        app.phone.thermalStatus()?.let { s -> thermalMax = maxOf(thermalMax ?: s, s) }
                        val rtf = if (p.decodedS > 0) p.procS / p.decodedS else estimate
                        val eta = rtf?.let { (p.audioS - p.audioDoneS) * it }
                        val ui = JobUi(folder, title, "Transcribing", p.fraction, eta)
                        app.job.value = ui
                        if (!cancel.cancelled) Notifications.job(app.context, ui)   // a stopped service's notice stays gone
                        if (p.decodedS > 0 && watch.update(p.decodedS, p.procS) && smaller != null) {
                            app.stepDown.value = StepDownOffer(model, smaller.id)
                        }
                    },
                    cancel = cancel,
                )
            }
            val wall = monotonicSeconds() - t0
            phone = store.readPhone(folder)
            val document = Pipeline.document(lines, phone, app.phone.device, model, ENGINE_NOTE)
            store.writeTranscript(document, folder)
            store.removeCheckpoints(folder)
            // The job's RTF: its wall time over the audio it decoded (chunks reused from the live transcript or an
            // earlier run cost nothing and are not counted).
            val decodedS = last?.decodedS ?: 0.0
            val record = PhoneState.Job(MeetingFolder.timestamp(started), model, decodedS, wall,
                                        thermalMax?.let { app.contract.androidThermalState(it) })
            phone = phone.copy(state = MeetingState.DONE, jobs = phone.jobs + record)
            store.writePhone(phone, folder)
            app.speed.value?.let { s ->
                val rtf = app.contract.runningRtf(s.rtfJobs[model], decodedS, wall)
                if (rtf != null) app.writeSpeed(s.copy(rtfJobs = s.rtfJobs + (model to rtf)))
            }
            app.exporter.export(folder, document)
        }
        app.refreshMeetings()
    }

    /** Checkpoint files of another model are left over from an earlier run: removed, so they are not mixed in. */
    private fun removeOtherModels(folder: File, model: String) {
        val dir = File(folder, MeetingFiles.CHECKPOINT)
        for (f in dir.listFiles() ?: return) {
            val keep = runCatching { ChunkCheckpoint.parse(f.readText()).model == model }.getOrDefault(false)
            if (!keep) f.delete()
        }
    }

    private fun translate(job: Job, title: String, cancel: Cancel) {
        val app = AppModel
        val folder = job.folder
        var phone = app.store.readPhone(folder)
        if (job.targets.isNotEmpty()) {
            phone = phone.copy(translateTo = (phone.translateTo + job.targets).distinct())
            app.store.writePhone(phone, folder)
        }
        val targets = if (job.kind == Job.Kind.TRANSLATE) job.targets else phone.translateTo
        if (targets.isEmpty()) return
        val document: TranscriptDocument = app.transcript(folder) ?: return
        val failures = ArrayList<String>()
        for (name in targets) {
            cancel.check()
            val target = app.languages.languages.firstOrNull { it.name == name } ?: continue
            try {
                val translation = app.translator.translate(document.lines, target, app.languages, cancel, app.canDownload()) { done, total ->
                    val ui = JobUi(folder, title, "Translating to $name:", if (total > 0) done.toDouble() / total else null, null)
                    app.job.value = ui
                    if (!cancel.cancelled) Notifications.job(app.context, ui)
                }
                app.exporter.writeTranslation(folder, document, translation)
                app.revision.value++
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "translation to $name", e)
                failures.add("$name (${e.message ?: e.javaClass.simpleName})")
            }
        }
        if (failures.isNotEmpty()) {
            app.message.value = "$title: not translated into ${failures.joinToString(", ")}. " +
                "Settings > Translation languages downloads the languages (on Wi-Fi unless mobile data is allowed)."
        }
    }
}
