import Foundation
import Observation
import UIKit
import UserNotifications
import MTCoreKit

/// A transcription in progress.
struct JobStatus: Equatable, Sendable {
    let folder: URL
    let title: String
    var stage: String
    var fraction: Double
    /// Seconds left, from the running RTF; nil until a chunk is done.
    var etaS: Double?
}

/// The app's state: the meetings, the recording, the transcription queue and the speed check's result.
@MainActor
@Observable
final class AppModel {
    let paths: AppPaths
    let resources: Resources
    let store: MeetingStore
    let exporter: Exporter
    let settings = Settings()
    @ObservationIgnored let engines = EngineHost()
    @ObservationIgnored let downloader: ModelDownloader
    @ObservationIgnored let continued: ContinuedProcessing

    var meetings: [MeetingSummary] = []
    var recording: RecordingSession?
    var speed: SpeedFile?
    /// Why the stored speed check no longer holds (another iOS version, another engine ...); empty: it holds.
    var remeasure: [RemeasureReason] = []
    var speedCheck: SpeedCheck?
    var job: JobStatus?
    var queue: [URL] = []
    /// "This phone is slower than measured. Use Small for the rest?", with the smaller model.
    var stepDownOffer: (text: String, model: String)?
    /// A message for the person (an alert).
    var message: String?
    /// Not active: the person may not see the screen (notifications are sent then).
    var inBackground = false
    /// In the background itself (scenePhase .background), not merely inactive.
    var sceneInBackground = false

    @ObservationIgnored private var work: Task<[TranscriptLine], Error>?
    @ObservationIgnored private var stepDown: StepDownWatch?
    @ObservationIgnored private var thermalMax = "nominal"
    @ObservationIgnored private var jobModel: String?
    @ObservationIgnored private var cancelRequested = false
    /// The running job's task (startNext), awaited by cancelledJobEnded.
    @ObservationIgnored private var jobRun: Task<Void, Never>?
    /// The running job has its transcript and is writing its files (export, translation).
    @ObservationIgnored private var jobWritingFiles = false
    /// No job starts while a recording is being started (a live one takes the model).
    @ObservationIgnored var jobsHeld = false

    init(paths: AppPaths, resources: Resources) {
        self.paths = paths
        self.resources = resources
        store = MeetingStore(data: paths.data)
        exporter = Exporter(paths: paths)
        let bundle = Bundle.main.bundleIdentifier ?? "meeting-transcriber"
        let files = resources.models
        downloader = ModelDownloader(identifierPrefix: bundle) { url in
            for model in files.catalogue.models {
                for item in (try? files.items(model)) ?? [] where item.source == url {
                    return files.folder(model.id).appendingPathComponent(item.file.path)
                }
            }
            return nil
        }
        continued = ContinuedProcessing(bundleIdentifier: bundle)
        continued.onExpire = { [weak self] in self?.cancelJob() }
    }

    var catalogue: ModelCatalogue { resources.models.catalogue }

    /// The model a new meeting is transcribed with: the speed check's choice.
    var afterModel: String? { speed?.choice.afterModel }

    /// Whether the speed check must run (first use, or the stored one no longer holds).
    var needsSpeedCheck: Bool { speed == nil || !remeasure.isEmpty || afterModel == nil }

    // MARK: start-up

    @ObservationIgnored private var started = false

    /// Repairs what a closed app left (spec F5), reads speed.json, lists the meetings. Once per launch.
    func launched() {
        guard !started else { return }
        started = true
        // share/ holds scratch copies made for the share sheet: none is in use at launch.
        try? FileManager.default.removeItem(at: paths.share)
        for folder in [paths.data, paths.support, paths.models, paths.share] {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        // The models are downloaded again when needed and share/ is scratch: both stay out of the iPhone's backup. The
        // meetings and their exports are in it (Exporter.swift, AppPaths).
        for folder in [paths.models, paths.share] {
            var url = folder
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
        for (folder, seconds) in store.repairInterrupted() {
            guard var phone = try? store.readPhone(folder) else { continue }
            phone.state = .unfinished
            phone.recordedS = seconds
            phone.notes.append(Transcript.appClosedNote(recordedS: seconds))
            try? store.writePhone(phone, to: folder)
        }
        for folder in (try? store.folders()) ?? [] {
            if var phone = try? store.readPhone(folder), phone.state == .transcribing {
                phone.state = .unfinished                    // the app was closed during the job
                try? store.writePhone(phone, to: folder)
            }
        }
        loadSpeed()
        refresh()
    }

    func loadSpeed() {
        if let data = try? Data(contentsOf: paths.speedFile), let file = try? JSONDecoder().decode(SpeedFile.self, from: data) {
            speed = file
            remeasure = resources.contract.remeasureReasons(stored: file.key,
                                                            current: DeviceInfo.speedKey(catalogue: catalogue.revision))
        } else {
            speed = nil
            remeasure = [.noMeasurement]
        }
    }

    func saveSpeed(_ file: SpeedFile) {
        speed = file
        remeasure = []
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        try? e.encode(file).write(to: paths.speedFile, options: .atomic)
    }

    func refresh() {
        meetings = ((try? store.folders()) ?? []).map { MeetingSummary.read($0, store: store) }
    }

    /// `background` only for the background itself: an inactive moment (Control Center, the app switcher, a call
    /// banner) keeps the app on screen and its live transcription as in the foreground.
    func scenePhase(active: Bool, background: Bool) {
        inBackground = !active
        sceneInBackground = background
        recording?.live?.setBackground(background)
        if active {
            refresh()
            recording?.offerResumeIfInterrupted()
        }
    }

    // MARK: transcription jobs

    /// Queues a meeting; `byPerson` when a button asked for it, so the system may let it finish in the background.
    func transcribe(_ folder: URL, byPerson: Bool) {
        if byPerson {
            let title = MeetingSummary.read(folder, store: store).title
            continued.begin(title: "Transcribing \(title)", subtitle: "Starting")
        }
        if job?.folder != folder && !queue.contains(folder) { queue.append(folder) }
        startNext()
    }

    func startNext() {
        // A live recording has the model: the queue waits for its Stop (its model may still be loading).
        guard job == nil, !jobsHeld, !(recording?.phone.live ?? false), !queue.isEmpty else {
            if job == nil && queue.isEmpty { continued.end(success: true) }
            return
        }
        let folder = queue.removeFirst()
        jobRun = Task {
            await runJob(folder)
            job = nil
            UIApplication.shared.isIdleTimerDisabled = false
            refresh()
            startNext()
        }
    }

    /// Returns once a job that was cancelled has ended, and with it its hold on its model.
    func cancelledJobEnded() async {
        if job != nil, cancelRequested, let run = jobRun { await run.value }
    }

    /// Stops the running job at its next chunk (or once its model is loaded); the meeting is left unfinished.
    func cancelJob() {
        cancelRequested = true
        work?.cancel()
    }

    /// A job runs and is still loading its model or decoding, so cancelJob stops it before its transcript is written.
    var jobIsTranscribing: Bool { job != nil && !jobWritingFiles }

    private func runJob(_ folder: URL) async {
        guard var phone = try? store.readPhone(folder) else { return }
        let title = MeetingSummary.read(folder, store: store).title
        guard let model = phone.model ?? afterModel, let entry = catalogue.model(model) else {
            message = "No model is chosen yet: run the speed check (Settings > Model)."
            return
        }
        guard resources.models.isInstalled(entry) else {
            message = "\(entry.label) is not downloaded: Settings > Model."
            return
        }
        jobModel = model
        cancelRequested = false
        jobWritingFiles = false
        phone.model = model
        phone.engine = EngineCompute.name
        phone.state = .transcribing
        try? store.writePhone(phone, to: folder)
        refresh()
        job = JobStatus(folder: folder, title: title, stage: "Preparing the model", fraction: 0, etaS: nil)
        UIApplication.shared.isIdleTimerDisabled = true
        thermalMax = DeviceInfo.thermal
        let smaller = catalogue.models.contains { $0.rank < entry.rank }
        stepDown = StepDownWatch(contract: resources.contract, smallerExists: smaller)
        let started = Date()
        do {
            let (engine, fresh) = try await engines.engine(model, folder: resources.models.folder(model))
            if fresh && !settings.loadedModels.contains(model) { settings.loadedModels.append(model) }
            if cancelRequested { throw CancellationError() }
            let decoder = ChunkDecoder(engine: engine, detector: EnergyDetector(), rules: resources.rules,
                                       settings: TranscribeSettings(spoken: phone.spoken, granularity: phone.granularity))
            let pipeline = Pipeline(decoder: decoder, model: model)
            let source = try WavFileAudio(url: folder.appendingPathComponent(MeetingFiles.audio))
            let resume = store.checkpoints(in: folder, model: model)
            let store = self.store
            let latest = Latest<PipelineProgress>()
            let progress: @Sendable (PipelineProgress) -> Void = { p in
                latest.set(p)
                Task { @MainActor in self.jobProgress(p) }
            }
            job?.stage = "Transcribing"
            let work = Task.detached(priority: .userInitiated) {
                try await pipeline.run(source, resume: resume, checkpoint: { try store.writeCheckpoint($0, in: folder) },
                                       progress: progress)
            }
            self.work = work
            let lines = try await work.value
            self.work = nil
            let doc = Pipeline.document(lines: lines, phone: phone, device: DeviceInfo.identifier, model: model,
                                        engine: EngineCompute.note)
            try store.writeTranscript(doc, to: folder)
            try? store.removeCheckpoints(in: folder)
            let stats = latest.value
            phone.state = .done
            phone.jobs.append(PhoneState.Job(started: MeetingFolder.timestamp(started), model: model,
                                             audioS: stats?.decodedS ?? 0, procS: stats?.procS ?? 0,
                                             thermalMax: thermalMax))
            try? store.writePhone(phone, to: folder)
            if let stats, var file = speed {
                file.rtfJobs[model] = resources.contract.runningRtf(file.rtfJobs[model], audioS: stats.decodedS,
                                                                    procS: stats.procS)
                saveSpeed(file)
            }
            jobWritingFiles = true
            job?.stage = phone.translateTo.isEmpty ? "Writing the files" : "Translating"
            continued.update(fraction: 1, subtitle: job?.stage ?? "")
            await export(folder, document: doc, targets: phone.translateTo)
        } catch is CancellationError {
            self.work = nil
            phone.state = .unfinished
            try? store.writePhone(phone, to: folder)
        } catch {
            self.work = nil
            phone.state = .failed
            try? store.writePhone(phone, to: folder)
            message = "\(title) could not be transcribed: \(error.localizedDescription)"
        }
        jobModel = nil
        jobWritingFiles = false
    }

    private func jobProgress(_ p: PipelineProgress) {
        let state = DeviceInfo.thermal
        if (resources.contract.thermalStates.firstIndex(of: state) ?? 0)
            > (resources.contract.thermalStates.firstIndex(of: thermalMax) ?? 0) {
            thermalMax = state
        }
        guard job != nil else { return }
        job?.fraction = p.fraction
        // The ETA from this job's own pace, else from the measured RTF.
        let rtf = p.decodedS > 0 ? p.procS / p.decodedS : (speed?.results.first { $0.model == speed?.choice.afterModel }?.rtf)
        job?.etaS = rtf.map { max(0, p.audioS - p.audioDoneS) * $0 }
        let percent = Int((p.fraction * 100).rounded())
        continued.update(fraction: p.fraction, subtitle: "\(percent) %")
        if var watch = stepDown, p.decodedS > 0 {
            if watch.update(audioS: p.decodedS, procS: p.procS), let smaller = nextSmaller(than: jobModel) {
                stepDownOffer = ("This phone is slower than measured. Use \(smaller.label) for the next meetings?",
                                 smaller.id)
            }
            stepDown = watch
        }
    }

    func nextSmaller(than model: String?) -> CatalogueModel? {
        guard let model, let rank = catalogue.model(model)?.rank else { return nil }
        return catalogue.models.filter { $0.rank < rank }.max { $0.rank < $1.rank }
    }

    /// The step-down offer was accepted: the smaller model from the next meeting on.
    func acceptStepDown() {
        guard let offer = stepDownOffer, var file = speed else { return }
        file.choice.afterModel = offer.model
        if let live = file.choice.liveModel, let liveRank = catalogue.model(live)?.rank,
           let rank = catalogue.model(offer.model)?.rank, liveRank > rank {
            file.choice.liveModel = offer.model
        }
        file.choice.liveDefault = file.choice.liveModel == file.choice.afterModel
        saveSpeed(file)
        stepDownOffer = nil
    }

    // MARK: export and translation

    /// Writes the export folder: the transcript, a translation for each target, the audio.
    func export(_ folder: URL, document: TranscriptDocument, targets: [String], audio: Bool = true) async {
        var translations: [Translation] = []
        var problems: [String] = []
        let translator = Translator(table: resources.languages)
        for name in targets {
            guard let target = resources.languages.languages.first(where: { $0.name == name }) else { continue }
            do {
                translations.append(try await translator.translate(document, to: target))
            } catch {
                problems.append(error.localizedDescription)
            }
        }
        do {
            try exporter.export(folder, document: document, translations: translations, audio: audio)
        } catch {
            problems.append("The files could not be written: \(error.localizedDescription)")
        }
        if !problems.isEmpty { message = problems.joined(separator: "\n") }
    }

    /// Translates a finished meeting into more languages (the meeting screen's "Translate to").
    func translate(_ folder: URL, to targets: [String]) async {
        guard let doc = try? store.readTranscript(folder) else { return }
        if var phone = try? store.readPhone(folder) {
            phone.translateTo = Array(Set(phone.translateTo).union(targets)).sorted()
            try? store.writePhone(phone, to: folder)
        }
        await export(folder, document: doc, targets: targets, audio: false)
    }

    // MARK: meetings

    /// The meeting records, is transcribed or waits in the queue (which holds its folder's path): it cannot be renamed
    /// or deleted now.
    func isBusy(_ meeting: MeetingSummary) -> Bool {
        meeting.state == .recording || job?.folder == meeting.folder || queue.contains(meeting.folder)
    }

    func delete(_ meeting: MeetingSummary) {
        guard !isBusy(meeting) else {   // it became busy after the confirmation was shown
            message = "This meeting is recording, being transcribed or waiting for it. Delete it when that is done."
            return
        }
        let exported = exporter.exported(meeting.folder)
        // The exported files and the copies made for the share sheet (both found by the meeting's stem).
        for url in exported.text + [exported.audio].compactMap({ $0 }) + exporter.shareCopies(meeting.folder) {
            try? FileManager.default.removeItem(at: url)
        }
        exporter.forget(meeting.folder)
        try? FileManager.default.removeItem(at: meeting.folder)
        refresh()
    }

    /// Renames a meeting: its folder takes the new name (the time stamp stays). Its exported files keep their stem,
    /// which moves to the new folder name, so a later export replaces them and Delete removes them.
    func rename(_ meeting: MeetingSummary, to name: String) throws {
        let clean = MeetingName.clean(name)
        if let problem = MeetingName.problem(clean) { throw RenameProblem(text: problem) }
        guard let stamp = MeetingFolder.parse(meeting.id)?.stamp else { return }
        let target = paths.data.appendingPathComponent(MeetingFolder.name(stamp: stamp, name: clean.isEmpty ? nil : clean),
                                                       isDirectory: true)
        guard target != meeting.folder else { return }
        if FileManager.default.fileExists(atPath: target.path) { throw RenameProblem(text: "A meeting of that second has that name.") }
        try FileManager.default.moveItem(at: meeting.folder, to: target)
        exporter.move(from: meeting.folder, to: target)
        refresh()
    }

    struct RenameProblem: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    // MARK: notifications

    func notify(_ text: String) {
        let content = UNMutableNotificationContent()
        content.title = "Meeting Transcriber"
        content.body = text
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}

/// The last value a task reported, readable from any thread.
final class Latest<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    func set(_ value: Value) {
        lock.lock(); defer { lock.unlock() }
        stored = value
    }

    var value: Value? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
}
