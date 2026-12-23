import Foundation
import AppKit
import Combine

/// Runs mt.py and the one-time engine setup, and turns their output into RunState. Two things can run at once: a
/// recording (its own slot: a record-only mt.py process, or the in-app call capture with its live follower) and one
/// processing job from the queue (a transcription, a translation, the setup) that was already running when the recording
/// started; no job starts while a recording is in progress (pump). A stopped recording queues its transcription.
final class Runner: ObservableObject {
    static let shared = Runner()

    enum EngineStatus: Equatable {
        case needsSetup
        case settingUp
        case ready
        case failed(String)
    }

    private struct Step {
        let executable: String
        let arguments: [String]
        let environment: [String: String]
        let label: String
        var optional = false          // a failure is reported and skipped (the Apple-GPU engine on a Mac that cannot take it)
    }

    /// A job waiting in the queue, with what it runs and the state it starts from (a call's live lines and notes).
    private struct Work {
        let job: QueuedJob
        let steps: [Step]
        let seed: RunState?
        let targets: [String]          // the languages the job translates into: the only ones its pane offers
    }

    /// The running processing job (a transcription, a translation, the setup).
    @Published private(set) var state: RunState? = nil
    /// The recording in progress, or the one that just ended.
    @Published private(set) var recordingState: RunState? = nil
    /// The job whose result the alert shows.
    @Published private(set) var lastFinished: RunState? = nil
    @Published private(set) var queue = JobQueue()
    @Published private(set) var engineStatus: EngineStatus = .needsSetup
    @Published private(set) var ffmpegMissing = false
    @Published private(set) var recordings: [Recordings.Entry] = []     // what the data folder holds
    @Published private(set) var hasAPIKey = false
    /// Whether Hy-MT3 and TranslateGemma can run here: Apple silicon with mlx-lm in the engine (the setup's Apple-GPU step).
    @Published private(set) var gpuTranslators = false
    @Published private(set) var hasHFToken = false        // the Hugging Face token the optional pyannote backend needs once
    @Published private(set) var lastFolder: String? = nil // the data folder of the last finished job (its speakers can be named)
    @Published private(set) var keySource = ""
    @Published private(set) var recordingSince: Date? = nil
    @Published private(set) var recordingPaused = false
    /// Whether this build keeps its permissions across updates (its code signature names a certificate) or not (ad-hoc).
    let signing: SigningIdentity.Kind = SigningIdentity.kind(ofRequirement: CodeSignature.designatedRequirement())
    /// The window's settings as they are now: a recording's transcription takes from them what only matters afterwards.
    /// nil when there is no window (its settings were released): the transcription then keeps the Start settings
    /// (JobSettings.atStop(now: nil)), never the defaults, which would drop the languages, the granularity and the targets.
    var currentSettings: (() -> JobSettings?)?
    private var pauseClock = PauseClock()
    @Published private(set) var startupError: String? = nil
    @Published var showOutcomeAlert = false

    let engine = Engine(home: FileManager.default.homeDirectoryForCurrentUser)

    private let lock = NSLock()
    private var current: Process? = nil           // the processing job's process
    private var recordProcess: Process? = nil     // the record-only mt.py process
    private var works: [UUID: Work] = [:]
    private var activity: NSObjectProtocol?
    private var sleepObservers: [NSObjectProtocol] = []
    private var sleptAt: Date?
    private var stopRequested = false             // the processing job
    private var recordingCancelled = false        // the recording
    private var stopSent = false
    private var recordingSettings: JobSettings?   // the settings a recording started with (its transcription uses them)
    /// The data folder of the recording in progress (a call's from the start; mt.py names its own with @@FOLDER, which
    /// comes right after its signal handlers are in place: a Pause or Extend sent before that line would be lost).
    @Published private(set) var recordingFolder: String?
    // A call recorded here (microphone + the sound this Mac plays), before mt.py transcribes it.
    private var recorder: CallRecorder?
    private var callTracks: CallRecorder.Tracks?
    private var callScript: URL?
    private var callTimer: Timer?
    private var callFolder: URL?
    private var follower: Process?                // mt.py follow: transcribes the call's files while they are written
    private var callLimit: TimeInterval = 0       // recorded seconds after which the call recording stops by itself
    private var callNoticed = false               // the 10-minute notice was given for the current limit
    private static let noticeBefore: TimeInterval = 600
    private var callNote: String?          // something to tell about the call (a capture that stopped), shown with its result
    @Published private var recordingHeld = false      // the "Recording" automatic-termination hold, taken and released exactly once
    /// mt.py's live.lock, held with the recording slot: a processing job already running pauses until the recording ends
    /// (mt.py pause_for_recording), also for a call the app records itself and before a recording's own mt.py has started.
    private let recordingMarker = RecordingMarker()

    // Telemetry (C5): their own ObservableObjects, plain `let`s here (not @Published), so a STAT or a LEVEL never
    // publishes this Runner and never re-evaluates the window's transcript; only the views that show them observe them.
    let telemetry = TelemetryStore()
    let levelMeter = LevelMeter()
    private let sampler = SystemSampler()
    private var telemetryShown = LayoutPrefs.shared.showTelemetry
    private var layoutWatch: AnyCancellable?
    /// The recording's tracks as the telemetry names them: one microphone, or the two sides of a call.
    @Published private(set) var recordingTrackNames: [String] = []

    init() {
        sampler.pids = { [weak self] in self?.processIDs() ?? ([], []) }
        sampler.onReading = { [weak self] reading in
            guard let self = self else { return }
            self.telemetry.ingest(reading, recordingActive: self.isRecording, processingActive: self.isProcessing)
        }
        // The sampler runs every 2 s while something runs, every 10 s when idle with the Telemetry column shown, and not
        // at all otherwise. $showTelemetry sends the new value before it is stored, so the value is taken from the sink.
        layoutWatch = LayoutPrefs.shared.$showTelemetry.sink { [weak self] shown in
            self?.telemetryShown = shown
            self?.updateSampler()
        }
        gpuTranslators = Runner.machine == "arm64" && engine.gpuTranslatorsInstalled()   // before the window's first look
    }

    /// MT_BUSINESS=1 in the environment the app was started with (launchctl, a shell): business use whatever the tick says,
    /// as mt.py would take it anyway (BusinessUse.isOn).
    static let businessInherited = BusinessUse.isOn(ticked: false, environment: ProcessInfo.processInfo.environment)

    /// Business use now: the window's "Business use" tick (stored under "businessUse") or MT_BUSINESS=1 inherited.
    static var businessUse: Bool { return UserDefaults.standard.bool(forKey: "businessUse") || businessInherited }

    /// The recording slot is taken from Start until the recording's transcription is queued (or its end reported): the
    /// follower may still be finishing after the capture stopped, and a second recording must not touch its fields meanwhile.
    var isRecording: Bool { return recordingHeld }
    var isProcessing: Bool { return queue.current != nil }
    var isRunning: Bool { return isRecording || !queue.isIdle }

    // MARK: - Bundle

    static var appVersion: String {
        return (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
    }

    /// Contents/Resources/engine: mt.py, VERSION and requirements.txt.
    static var engineFolder: URL? {
        return Bundle.main.url(forResource: "engine", withExtension: nil)
    }

    static func bundleIsComplete() -> Bool {
        guard let folder = engineFolder else { return false }
        return ["mt.py", "VERSION", "requirements.txt", "requirements-mlx.txt", "requirements-pyannote.txt"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }

    // MARK: - Status

    func refresh() {
        switch engineStatus {
        case .settingUp, .failed:
            break                      // keep the message until the user tries again
        default:
            let marker = engine.marker
            let ready = engine.isReady(appVersion: Runner.appVersion, readMarker: { try? String(contentsOf: marker, encoding: .utf8) })
            engineStatus = ready ? .ready : .needsSetup
        }
        gpuTranslators = Runner.machine == "arm64" && engine.gpuTranslatorsInstalled()      // a setup may have changed it
        // ffmpeg: the engine fetches it at setup when the system has none, so only a failed fetch (reported by `prepare`) matters.
        recordings = Recordings.scan(data: engine.data)
        hasHFToken = KeyStore.load(KeyStore.hfAccount) != nil
        if let saved = KeyStore.load() {
            hasAPIKey = true
            keySource = saved.place == .keychain ? "the Keychain" : "a private file"
        } else if !(ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] ?? "").isEmpty {
            hasAPIKey = true
            keySource = "the environment"
        } else {
            hasAPIKey = false
            keySource = ""
        }
    }

    /// Saves (or, for an empty key, removes) the key. The outcome says where it went or why it could not be saved.
    @discardableResult
    func saveAPIKey(_ key: String) -> KeyStore.Outcome {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        var outcome = KeyStore.Outcome.saved(.keychain, note: nil)
        if trimmed.isEmpty { KeyStore.delete() } else { outcome = KeyStore.save(trimmed) }
        refresh()
        return outcome
    }

    private var apiKey: String? {
        return KeyStore.load()?.key ?? ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"]
    }

    /// Saves (or, for an empty token, removes) the Hugging Face token the pyannote backend needs for its one-time download.
    @discardableResult
    func saveHFToken(_ token: String) -> KeyStore.Outcome {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        var outcome = KeyStore.Outcome.saved(.keychain, note: nil)
        if trimmed.isEmpty { KeyStore.delete(KeyStore.hfAccount) } else { outcome = KeyStore.save(trimmed, KeyStore.hfAccount) }
        refresh()
        return outcome
    }

    /// Names the speakers of a stored meeting (Speaker 1 → Anna): a queued job that rewrites its files.
    func renameSpeakers(folder: String, names: [String: String]) {
        guard engineStatus == .ready, let engineFolder = Runner.engineFolder else { return }
        let arguments = JobSettings.renameArguments(scriptPath: engineFolder.appendingPathComponent("mt.py").path, folder: folder, names: names)
        guard arguments.count > 3 else { return }                  // nothing to rename
        let step = Step(executable: engine.python.path, arguments: arguments,
                        environment: JobSettings().environment(home: engine.data.path, apiKey: nil), label: "")
        enqueue([step], kind: .translate, label: "Naming the speakers of " + URL(fileURLWithPath: folder).lastPathComponent, folder: folder)
    }

    /// The environment of a job. A recording (or a call's follower) started beside a processing job leaves half the cores
    /// to it (`yield` says so). A processing job never starts beside a recording (pump), so it takes all of them: one
    /// queued during a recording starts only after it, and a cap set when it was queued would slow it for nothing.
    private func environment(_ settings: JobSettings, apiKey key: String?, yield: Bool) -> [String: String] {
        var env = settings.environment(home: engine.data.path, apiKey: key, hfToken: KeyStore.load(KeyStore.hfAccount)?.key)
        let cores = ProcessInfo.processInfo.activeProcessorCount
        if yield && cores > 1 { env["MT_THREADS"] = String(max(1, cores / 2)) }
        if let out = env["MT_OUT"] {                 // the default output folder is made on first use (a chosen one must exist)
            try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        }
        return env
    }

    /// The data folders something is being done with right now: the recording's and those of the queued jobs.
    var busyFolders: Set<String> {
        var set = queue.folders
        if isRecording, let f = recordingFolder { set.insert(f) }
        return set
    }

    // MARK: - Jobs

    /// The window's Start button: a recording starts in its own slot; a transcription or translation joins the queue.
    func start(_ settings: JobSettings) {
        guard engineStatus == .ready, let folder = Runner.engineFolder else {
            startupError = "The speech engine is not set up yet."
            return
        }
        startupError = nil
        let script = folder.appendingPathComponent("mt.py")
        switch settings.mode {
        case .record:
            guard !isRecording else { return }
            if settings.captureSystem { startCall(settings, script: script) } else { startRecordingProcess(settings, script: script) }
        case .files, .translate:
            let step = Step(executable: engine.python.path, arguments: settings.arguments(scriptPath: script.path),
                            environment: environment(settings, apiKey: apiKey, yield: false), label: "")
            let what = settings.mode == .files ? "Transcribing \(settings.files.count) file\(settings.files.count == 1 ? "" : "s")"
                                                : "Translating \(settings.files.count) file\(settings.files.count == 1 ? "" : "s")"
            enqueue([step], kind: settings.mode == .files ? .transcribe : .translate, label: what, targets: settings.translatedTargets)
        }
    }

    /// Transcribes a recording left in the data folder (continuing its checkpoint, if any).
    func transcribeRecording(_ entry: Recordings.Entry, settings: JobSettings) {
        guard engineStatus == .ready, let folder = Runner.engineFolder else { return }
        let step = Step(executable: engine.python.path,
                        arguments: settings.transcribeRecordingArguments(scriptPath: folder.appendingPathComponent("mt.py").path, entry: entry),
                        environment: environment(settings, apiKey: apiKey, yield: false), label: "")
        enqueue([step], kind: .transcribe, label: "Transcribing " + entry.label, folder: entry.folder, targets: settings.translatedTargets)
    }

    /// Translates a stored meeting into the languages chosen in the window (not at all when nothing may translate it
    /// offline in business use: JobSettings.offlineBlocked).
    func translateStored(_ entry: Recordings.Entry, settings: JobSettings) {
        guard engineStatus == .ready, let folder = Runner.engineFolder, !settings.translatedTargets.isEmpty else { return }
        let step = Step(executable: engine.python.path,
                        arguments: settings.translateStoredArguments(scriptPath: folder.appendingPathComponent("mt.py").path, entry: entry),
                        environment: environment(settings, apiKey: apiKey, yield: false), label: "")
        enqueue([step], kind: .translate, label: "Translating " + entry.label, folder: entry.folder, targets: settings.translatedTargets)
    }

    /// Takes a waiting job out of the queue.
    func removeQueued(_ id: UUID) {
        if queue.remove(id: id) { works[id] = nil }
    }

    func moveQueued(_ id: UUID, up: Bool) {
        queue.move(id: id, up: up)
    }

    // MARK: - The recording slot (record-only mt.py process)

    private func startRecordingProcess(_ settings: JobSettings, script: URL) {
        recordingSettings = settings
        recordingCancelled = false
        stopSent = false
        recordingState = RunState(kind: .record)
        recordingState?.targets = settings.translatesLive ? settings.translatedTargets : []
        startTelemetry(settings)
        recordingSince = Date()
        pauseClock = PauseClock()
        recordingPaused = false
        holdRecording()
        updateActivity()
        recordingFolder = nil                             // mt.py names its folder (@@FOLDER) as soon as it exists
        if !settings.microphone.isDefault && settings.microphoneName.isEmpty {      // chosen, but not connected now
            addNote(settings.microphone.notConnectedNote(what: "microphone", instead: "the Mac's current sound input"))
        }
        // The key goes along for the live translation with Claude (the environment adds it only when that is asked for).
        let step = Step(executable: engine.python.path, arguments: settings.recordingArguments(scriptPath: script.path),
                        environment: environment(settings, apiKey: settings.translatesLive ? apiKey : nil, yield: isProcessing), label: "")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let status = self.run(step, slot: .recording)
            DispatchQueue.main.async { self.finishRecordingProcess(status: status) }
        }
    }

    /// A recording starts with empty telemetry and a still level meter; its tracks are named as the transcript names them.
    private func startTelemetry(_ settings: JobSettings) {
        telemetry.reset(recording: true)
        levelMeter.set(0)
        if settings.captureSystem {
            let me = settings.meName.trimmingCharacters(in: .whitespaces)
            let them = settings.themName.trimmingCharacters(in: .whitespaces)
            recordingTrackNames = [me.isEmpty ? "You" : me, them.isEmpty ? "Them" : them]
        } else {
            recordingTrackNames = ["Microphone"]
        }
    }

    private func finishRecordingProcess(status: Int32) {
        defer { releaseRecording(); updateActivity() }   // the slot is free only once the transcription is queued
        recordingSince = nil
        recordingPaused = false
        guard var s = recordingState else { updateActivity(); return }
        s.finish(exitStatus: status, stopRequested: recordingCancelled)
        recordingState = s
        recordings = Recordings.scan(data: engine.data)
        let folder = s.outputs.first
        // Languages, who spoke, translation … as chosen now; with no window, as chosen at Start (currentSettings gives nil).
        let settings = recordingSettings?.atStop(now: currentSettings?())
        // The transcription is a queued job on the folder mt.py named: it continues what was transcribed live.
        if status == 0, !recordingCancelled, let folder = folder, let settings = settings, !settings.transcribeLater,
           let engineFolder = Runner.engineFolder, let entry = recordings.first(where: { $0.folder == folder }) {
            var arguments = settings.transcribeRecordingArguments(scriptPath: engineFolder.appendingPathComponent("mt.py").path, entry: entry)
            for note in s.notes { arguments += ["--note", note] }        // what happened goes at the top of the transcript
            let step = Step(executable: engine.python.path, arguments: arguments,
                            environment: environment(settings, apiKey: apiKey, yield: false), label: "")
            var seed = RunState(kind: .transcribe)
            seed.lines = s.lines                      // the live lines stay on screen; the final pass refines them in place
            seed.notes = s.notes
            if let note = settings.untranslatedNote { seed.notes.append(note) }   // with the result, not in the transcript
            if queue.isIdle { recordingState = nil }  // the recording panel gives way to the job (pump() does it when the job waited)
            enqueue([step], kind: .transcribe, label: "Transcribing " + entry.label, seed: seed, folder: entry.folder,
                    targets: settings.translatedTargets)
        } else {
            if status == 0, !recordingCancelled, folder != nil, settings?.transcribeLater == false {
                s.apply(.note("The recording could not be found in the data folder, so it was not transcribed."))
                recordingState = s
            }
            lastFinished = s
            NSSound(named: NSSound.Name(status == 0 ? "Glass" : "Basso"))?.play()
            showOutcomeAlert = true
        }
    }

    /// Records stop with Ctrl-C semantics: mt.py saves the recording; its transcription is then queued.
    func stopRecording() {
        if let rec = recorder {
            // Still starting (a permission prompt is open): there is nothing to transcribe yet, so stopping is cancelling.
            if let tracks = callTracks { finishCall(rec, tracks) } else { cancelCall(rec) }
            return
        }
        lock.lock(); let p = recordProcess; lock.unlock()
        guard let p = p, !stopSent else { return }
        stopSent = true
        kill(p.processIdentifier, SIGINT)
    }

    /// Cancels the recording: the audio stays in the data folder, nothing is transcribed.
    func cancelRecording() {
        if let rec = recorder {
            cancelCall(rec)
            return
        }
        lock.lock(); let p = recordProcess; lock.unlock()
        guard let p = p else { return }
        recordingCancelled = true
        kill(p.processIdentifier, SIGTERM)
        terminateLater(p)
    }

    /// Cancels the processing job that runs now; the waiting ones stay queued.
    func cancelProcessing() {
        lock.lock(); let p = current; lock.unlock()
        guard let p = p else { return }
        stopRequested = true
        kill(p.processIdentifier, SIGTERM)
        terminateLater(p)
    }

    /// "Go on anyway" for the running job while it waits for a recording another process makes (RecordingPause; mt.py's
    /// pause_for_recording): SIGUSR1 lets it go on beside that recording, and it waits again only for a recording another
    /// process starts later. mt.py only sets a flag on it (on_go_on), read while the job is paused, so a job that has just
    /// gone on by itself is not harmed; the window offers it only for that stage and never during its own recording.
    func goOnBesideRecording() {
        lock.lock(); let p = current; lock.unlock()
        guard let p = p, p.isRunning else { return }
        kill(p.processIdentifier, SIGUSR1)
    }

    /// Everything: the recording, the running job and the queue (Quit).
    func cancel() {
        for id in queue.pending.map({ $0.id }) { works[id] = nil }
        queue.removeAll()
        cancelRecording()
        cancelProcessing()
        // A call's follower is told now, not only once the call's files are closed (cancelCall and finishCall wait for
        // that, up to the capture's own stop plus 3 s for its queue): Quit waits 5 s at most. The SIGTERM stopFollower
        // sends later changes nothing; mt.py follow takes every stop signal as the one stop.
        lock.lock(); let f = follower; lock.unlock()
        if let f = f, f.isRunning { kill(f.processIdentifier, SIGTERM) }
    }

    private func terminateLater(_ p: Process) {
        let pid = p.processIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            if p.isRunning { ProcessTree.terminate(rootPID: pid) }
        }
    }

    // MARK: - Awake while anything runs

    /// While a job runs the Mac must not go to sleep by itself (a closed lid still sleeps it; that is reported on wake).
    private func updateActivity() {
        if isRunning { holdActivity() } else { releaseActivity() }
        updateSampler()
    }

    private func updateSampler() {
        sampler.setInterval(isRunning ? 2 : (telemetryShown ? 10 : nil))
    }

    /// The pids of the recording's processes (record-only mt.py, the call's follower) and of the job's (the sampler's
    /// queue calls this, hence the lock).
    private func processIDs() -> (recording: [Int32], processing: [Int32]) {
        lock.lock(); defer { lock.unlock() }
        let recording = [recordProcess, follower].compactMap { $0?.processIdentifier }
        let processing = [current].compactMap { $0?.processIdentifier }
        return (recording, processing)
    }

    private func holdActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                         reason: "Recording or transcribing a meeting")
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                self?.sleptAt = Date()
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self = self, let since = self.sleptAt else { return }
                self.sleptAt = nil
                let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
                self.addNote("The Mac slept from \(f.string(from: since)) to \(f.string(from: Date())); nothing was recorded or processed meanwhile.")
            },
        ]
    }

    private func releaseActivity() {
        if let activity = activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        for observer in sleepObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        sleepObservers = []
        sleptAt = nil
    }

    private func holdRecording() {
        guard !recordingHeld else { return }
        recordingHeld = true
        recordingMarker.take()
        ProcessInfo.processInfo.disableAutomaticTermination("Recording")
    }

    /// Every end of a recording comes here (stopped and queued, record only, cancelled, failed, not started): the slot is
    /// free, and the jobs the recording held start (pump; a recording's own transcription is queued just before).
    private func releaseRecording() {
        guard recordingHeld else { return }
        telemetry.end(recording: true)
        recordingHeld = false
        recordingMarker.free()                           // before pump: the jobs it starts see no recording
        ProcessInfo.processInfo.enableAutomaticTermination("Recording")
        pump()
    }

    /// A note goes to the recording when one runs, else to the processing job.
    private func addNote(_ text: String) {
        if isRecording, var s = recordingState { s.apply(.note(text)); recordingState = s }
        else if var s = state { s.apply(.note(text)); state = s }
    }

    // MARK: - Calls: the microphone and the sound this Mac plays

    private func startCall(_ settings: JobSettings, script: URL) {
        recordingSettings = settings
        recordingFolder = nil                             // set once the call's folder is made (a failed start names none)
        recordingCancelled = false
        stopSent = false
        callNote = nil
        recordingState = RunState(kind: .record)
        recordingState?.targets = settings.translatesLive ? settings.translatedTargets : []
        startTelemetry(settings)
        recordingSince = Date()
        pauseClock = PauseClock()
        recordingPaused = false
        holdRecording()
        // Named and numbered as mt.py names its own data folders: another job of this name begun in the same second (a
        // file named like the call, transcribed from the queue) keeps its folder, and the call takes -2 (DataFolder).
        let folder: URL
        do {
            folder = try DataFolder.make(in: engine.data, name: settings.recordName)
        } catch {
            callNotStarted("The call's folder could not be made in \(engine.data.path): \(error.localizedDescription)")
            return
        }
        let rec = CallRecorder()
        recorder = rec
        callScript = script
        callFolder = folder
        recordingFolder = folder.path
        callLimit = Double(settings.recordHours) * 3600
        callNoticed = false
        updateActivity()
        rec.onFailure = { [weak self, weak rec] message in
            guard let self = self, let rec = rec, self.recorder === rec else { return }     // not for a recorder that is over
            self.callStoppedByItself(rec, message)
        }
        rec.onNotice = { [weak self, weak rec] message in
            guard let self = self, let rec = rec, self.recorder === rec else { return }
            self.addNote(message)                      // kept for the result and the transcript, not only the log
        }
        rec.onLevel = { [weak self, weak rec] level in
            guard let self = self, let rec = rec, self.recorder === rec else { return }
            self.levelMeter.set(level)                 // the meter alone observes it: no publish of the recording's state
        }
        let microphone = settings.microphone.isDefault ? nil : (uid: settings.microphone.uid, name: settings.microphone.label)
        let output = settings.output.isDefault ? nil : (uid: settings.output.uid, name: settings.output.label)
        rec.start(in: folder, microphone: microphone, output: output) { [weak self] result in
            guard let self = self, self.recorder === rec else { return }                  // cancelled meanwhile: ignore
            switch result {
            case .success(let tracks):
                // A failure told just before this (onFailure, queued first) or a Stop or Cancel meanwhile is closing the
                // files already: no tracks, no timer and above all no follower, which nothing would stop (it holds the
                // recording's lock, and every job would wait for it).
                guard !self.stopSent else { return }
                self.callTracks = tracks
                self.recordingSince = Date()          // the panel's timer counts from here, not from the permission prompts
                self.pauseClock = PauseClock()
                self.callTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak rec] _ in
                    guard let self = self, let rec = rec else { return }
                    self.checkCallLimit(rec)
                }
                if settings.live && !settings.transcribeLater { self.startFollower(settings, script: script, tracks: tracks, folder: folder) }
            case .failure(let error):
                self.callFailed(rec, error.localizedDescription)
            }
        }
    }

    private static func limitText(_ seconds: TimeInterval) -> String {
        let hours = seconds / 3600
        return hours == hours.rounded() ? "\(Int(hours)) h" : String(format: "%.1f h", hours)
    }

    /// Once a second while a call is recorded: the 10-minute notice, then the stop at the limit (recorded time, not wall time).
    private func checkCallLimit(_ rec: CallRecorder) {
        guard recorder === rec, callTracks != nil, !stopSent else { return }
        let recorded = rec.recordedSeconds
        if !callNoticed && recorded >= callLimit - Runner.noticeBefore {
            callNoticed = true
            addNote("The recording stops in 10 minutes (\(Runner.limitText(callLimit)) limit)")
        }
        if recorded >= callLimit {
            addNote("Recording stopped at the \(Runner.limitText(callLimit)) limit")
            stopRecording()
        }
    }

    /// Whether the recording can take a Pause or an Extend now: a call recording once its tracks are open, a plain
    /// recording once mt.py has named its folder (before that its handlers are not in place and the signal would be lost,
    /// while the window would show the state it never reached).
    var recordingReady: Bool {
        guard isRecording, !stopSent, recordingFolder != nil else { return false }
        return recorder == nil || callTracks != nil
    }

    /// "Pause": nothing is recorded until "Resume"; the recording and its transcript leave the pause out, and a timed note
    /// says where it was and how long. A call recording pauses in the app; a plain recording tells mt.py (SIGUSR2).
    func pauseRecording() {
        guard recordingReady, !recordingPaused else { return }
        if let rec = recorder {
            rec.pause()
        } else {
            lock.lock(); let p = recordProcess; lock.unlock()
            guard let p = p else { return }
            kill(p.processIdentifier, SIGUSR2)
        }
        pauseClock.pause()
        recordingPaused = true
    }

    func resumeRecording() {
        guard recordingPaused else { return }
        if let rec = recorder {
            rec.resume()
        } else {
            lock.lock(); let p = recordProcess; lock.unlock()
            if let p = p { kill(p.processIdentifier, SIGUSR2) }
        }
        pauseClock.resume()
        recordingPaused = false
    }

    /// Seconds recorded so far by the window's clock (wall time without the pauses), for the timer next to the level bar.
    func recordedTime(at now: Date) -> TimeInterval? {
        return recordingSince.map { pauseClock.recorded(since: $0, at: now) }
    }

    /// "Extend by 1 h": a call recording moves its own limit; a plain recording tells mt.py (SIGUSR1).
    func extendRecording() {
        guard recordingReady else { return }
        if recorder != nil {
            callLimit += 3600
            callNoticed = false
            addNote("Recording extended: it now stops after \(Runner.limitText(callLimit))")
            return
        }
        lock.lock(); let p = recordProcess; lock.unlock()
        guard let p = p else { return }
        kill(p.processIdentifier, SIGUSR1)
    }

    /// Starts `mt.py follow` on the two files: every closed stretch of speech is transcribed while the call goes on.
    private func startFollower(_ settings: JobSettings, script: URL, tracks: CallRecorder.Tracks, folder: URL) {
        var env = environment(settings, apiKey: settings.translatesLive ? apiKey : nil, yield: isProcessing)
        // mt.py follow lets go of the recording's lock and ends once this process is gone (a crash, a force quit, a quit
        // before its tail was decoded), even when that came before it looked: otherwise every later job would wait for it.
        env["MT_PARENT_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        let step = Step(executable: engine.python.path,
                        arguments: settings.followArguments(scriptPath: script.path, mic: tracks.mic.path, system: tracks.system.path, into: folder.path),
                        environment: env, label: "")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = self?.run(step, slot: .follower)
        }
    }

    /// Tells the follower to finish its current chunk and waits for it (at most `timeout` s), then `completion` on main.
    private func stopFollower(timeout: TimeInterval = 120, completion: @escaping () -> Void) {
        lock.lock(); let f = follower; lock.unlock()
        guard let f = f else { completion(); return }
        kill(f.processIdentifier, SIGTERM)
        let deadline = Date().addingTimeInterval(timeout)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while f.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
            if f.isRunning { ProcessTree.terminate(rootPID: f.processIdentifier) }
            self?.lock.lock(); self?.follower = nil; self?.lock.unlock()
            DispatchQueue.main.async(execute: completion)
        }
    }

    /// The recording is over: close the two files, then queue `mt.py call` on them.
    private func finishCall(_ rec: CallRecorder, _ tracks: CallRecorder.Tracks) {
        guard !stopSent, let started = recordingSettings, let script = callScript else { return }
        // Languages, who spoke, translation … as chosen now; with no window, as chosen at Start (currentSettings gives nil).
        let settings = started.atStop(now: currentSettings?())
        stopSent = true
        callTimer?.invalidate()
        callTimer = nil
        recordingSince = nil
        recordingPaused = false
        if var s = recordingState { s.apply(.stage("Saving the recording")); recordingState = s }
        rec.stop { [weak self] in
            guard let self = self else { return }
            self.recorder = nil
            self.callTracks = nil
            if var s = self.recordingState, self.follower != nil { s.apply(.stage("Finishing what was transcribed live")); self.recordingState = s }
            self.stopFollower { [weak self] in
                guard let self = self else { return }
                self.recordings = Recordings.scan(data: self.engine.data)
                var s = self.recordingState ?? RunState(kind: .record)
                if let folder = self.callFolder { s.apply(.output(path: folder.path)) }
                if let note = self.callNote, !s.notes.contains(note) { s.apply(.note(note)) }
                if self.recordingCancelled || settings.transcribeLater {    // Cancel while the files were closing, or record only
                    s.finish(exitStatus: 0, stopRequested: self.recordingCancelled)
                    self.recordingState = s
                    self.lastFinished = s
                    NSSound(named: NSSound.Name("Glass"))?.play()
                    self.showOutcomeAlert = true
                    self.releaseRecording()
                    self.updateActivity()
                    return
                }
                s.finish(exitStatus: 0, stopRequested: false)
                self.recordingState = s
                var arguments = settings.callArguments(scriptPath: script.path, mic: tracks.mic.path, system: tracks.system.path,
                                                       into: self.callFolder?.path)
                for note in s.notes { arguments += ["--note", note] }        // what happened goes at the top of the transcript
                let step = Step(executable: self.engine.python.path, arguments: arguments,
                                environment: self.environment(settings, apiKey: self.apiKey, yield: false), label: "")
                var seed = RunState(kind: .transcribe)
                seed.lines = s.lines                      // the live lines stay on screen; the final pass refines them in place
                seed.notes = s.notes
                if let note = settings.untranslatedNote { seed.notes.append(note) }   // with the result, not in the transcript
                let name = settings.recordName.trimmingCharacters(in: .whitespaces)
                if self.queue.isIdle { self.recordingState = nil }   // the recording panel gives way to the job (pump() does it when the job waited)
                self.enqueue([step], kind: .transcribe, label: "Transcribing the call" + (name.isEmpty ? "" : " " + name),
                             seed: seed, folder: self.callFolder?.path, targets: settings.translatedTargets)
                self.releaseRecording()
                self.updateActivity()
            }
        }
    }

    /// Cancel: the audio files stay in the data folder, nothing is transcribed.
    private func cancelCall(_ rec: CallRecorder) {
        recordingCancelled = true
        guard !stopSent else { return }                   // a stop is already closing the files; it ends as cancelled
        stopSent = true
        callTimer?.invalidate()
        callTimer = nil
        recordingPaused = false
        rec.stop { [weak self] in
            guard let self = self else { return }
            self.recorder = nil
            self.callTracks = nil
            self.recordingSince = nil
            // The follower finishes its chunk and ends (its checkpoint stays); the slot is held until it is gone, or a
            // recording started right after Cancel would get this one's last lines and run beside it.
            self.stopFollower { [weak self] in
                guard let self = self else { return }
                self.recordings = Recordings.scan(data: self.engine.data)
                var s = self.recordingState ?? RunState(kind: .record)
                if let folder = self.callFolder { s.apply(.output(path: folder.path)) }
                s.finish(exitStatus: 0, stopRequested: true)
                self.recordingState = s
                self.lastFinished = s
                self.showOutcomeAlert = true
                self.releaseRecording()
                self.updateActivity()
            }
        }
    }

    /// The call could not begin, before any recorder existed (its folder could not be made): told as a failed recording,
    /// as callFailed tells one, with nothing to stop.
    private func callNotStarted(_ message: String) {
        recordingSince = nil
        recordingPaused = false
        var s = recordingState ?? RunState(kind: .record)
        s.apply(.text(message))
        s.finish(exitStatus: 1, stopRequested: false)
        recordingState = s
        lastFinished = s
        NSSound(named: NSSound.Name("Basso"))?.play()
        showOutcomeAlert = true
        releaseRecording()
        updateActivity()
    }

    /// The recording could not start. A start that ends because Cancel or Stop came meanwhile is not a failure: that stop
    /// is already closing the files and will report.
    private func callFailed(_ rec: CallRecorder, _ message: String) {
        guard recorder === rec, !stopSent else { return }
        callTimer?.invalidate()
        callTimer = nil
        stopSent = true
        rec.stop { [weak self] in
            guard let self = self else { return }
            self.recorder = nil
            self.callTracks = nil
            self.recordingSince = nil
            self.recordingPaused = false
            var s = self.recordingState ?? RunState(kind: .record)
            s.apply(.text(message))
            s.finish(exitStatus: 1, stopRequested: false)
            self.recordingState = s
            self.lastFinished = s
            NSSound(named: NSSound.Name("Basso"))?.play()
            self.showOutcomeAlert = true
            // A follower, if one was started all the same, is stopped before the slot is let go (as cancelCall does).
            self.stopFollower { [weak self] in
                self?.releaseRecording()
                self?.updateActivity()
            }
        }
    }

    /// Nothing can be recorded any more (both sides gone, or the files cannot be written): keep what there is and transcribe it.
    private func callStoppedByItself(_ rec: CallRecorder, _ message: String) {
        guard recorder === rec, !stopSent else { return }
        callNote = message
        addNote(message)
        if let tracks = callTracks {
            finishCall(rec, tracks)
        } else {
            callFailed(rec, message)
        }
    }

    // MARK: - Engine setup

    func setUpEngine() {
        guard !isRunning else { return }
        guard let folder = Runner.engineFolder else {
            engineStatus = .failed("The engine files are missing from the app bundle.")
            return
        }
        let bundled = Runner.bundledRuntime()
        let python = bundled == nil ? Runner.findPython() : nil
        guard bundled != nil || python != nil else {
            engineStatus = .failed("This build carries no Python runtime for this Mac and none (3.9 or newer) was found. Install the Command Line Tools (xcode-select --install) or Homebrew Python (brew install python).")
            return
        }
        try? FileManager.default.createDirectory(at: engine.support, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: engine.venv)
        try? FileManager.default.removeItem(at: engine.runtime)
        try? FileManager.default.removeItem(at: engine.marker)
        engineStatus = .settingUp
        let env = ["MT_EVENTS": "1", "MT_HOME": engine.data.path, "PYTHONUNBUFFERED": "1", "PIP_DISABLE_PIP_VERSION_CHECK": "1"]
        let mlx = Runner.machine == "arm64"       // the Apple-GPU engine is tried on Apple silicon; a failure is not fatal
        let pyannote = UserDefaults.standard.bool(forKey: "pyannote")   // the window's "Use pyannote" choice
        var labels = ["Creating a private Python environment…", "Updating pip…",
                      "Installing faster-whisper and the other packages (a few minutes)…"]
        if mlx { labels.append("Installing the Apple-GPU engine (optional)…") }
        if pyannote { labels.append("Installing pyannote (optional, about 2 GB)…") }
        labels.append("")
        if bundled != nil { labels.insert("Copying the app's Python runtime…", at: 0) }
        let commands = engine.setupSteps(basePython: python, engineFolder: folder.path, bundledRuntime: bundled, mlx: mlx, pyannote: pyannote)
        var steps: [Step] = []
        for (index, command) in commands.enumerated() {
            steps.append(Step(executable: command[0], arguments: Array(command.dropFirst()), environment: env,
                              label: index < labels.count ? labels[index] : "", optional: Engine.isOptionalStep(command)))
        }
        enqueue(steps, kind: .setup, label: "Setting up the speech engine")
    }

    /// The architecture this process runs as: "arm64" or "x86_64".
    static var machine: String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) } }
    }

    /// The Python runtime bundled for this Mac, if the build carries one.
    static func bundledRuntime() -> URL? {
        return Engine.bundledRuntime(resources: Bundle.main.resourceURL, arch: machine)
    }

    /// The first Python of Engine.pythonCandidates that is 3.9 or newer.
    static func findPython() -> String? {
        for path in Engine.pythonCandidates where FileManager.default.isExecutableFile(atPath: path) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["--version"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do { try p.run() } catch { continue }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            if p.terminationStatus == 0, let version = Engine.pythonVersion(String(decoding: data, as: UTF8.self)),
               Engine.isSupported(version) { return path }
        }
        return nil
    }

    // MARK: - The queue of processing jobs

    private func enqueue(_ steps: [Step], kind: RunState.Kind, label: String, seed: RunState? = nil, folder: String? = nil,
                         targets: [String] = []) {
        let job = QueuedJob(id: UUID(), label: label, kind: kind, folder: folder)
        works[job.id] = Work(job: job, steps: steps, seed: seed, targets: targets)
        queue.add(job)
        updateActivity()
        pump()
    }

    /// Starts the next waiting job when none runs and no recording is in progress (JobQueue.startNext): a recording holds
    /// the queue, and releaseRecording() calls this when it ends. A job already running beside a recording goes on.
    private func pump() {
        guard let job = queue.startNext(recording: isRecording), let work = works[job.id] else { return }
        stopRequested = false
        // The alert of a job that has just finished stays up (it is dismissed by its OK); clearing it here made it vanish
        // whenever another job was waiting. A recording's panel, kept while its job waited, gives way to that job now; an
        // older recording's transcription, held until this recording ended and so ahead of its own in the queue, runs
        // below the panel and leaves it (recordingFolder still names the recording the panel shows).
        if JobQueue.panelGivesWay(seeded: work.seed != nil, jobFolder: job.folder, panelFolder: recordingFolder) {
            recordingState = nil
        }
        state = work.seed ?? RunState(kind: job.kind)
        state?.targets = work.targets              // fixed when the job was queued; the form may have changed since
        telemetry.reset(recording: false)
        ProcessInfo.processInfo.disableAutomaticTermination("Transcribing")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var status: Int32 = 0
            for step in work.steps {
                guard let self = self else { return }
                status = self.run(step, slot: .processing)
                if status != 0 {
                    if step.optional && !self.stopRequested {       // a cancelled optional step is a cancel, not a skip
                        DispatchQueue.main.async { self.apply([.text("An optional step did not succeed; going on without it.")]) }
                        status = 0
                        continue
                    }
                    break
                }
                if self.stopRequested { status = 1; break }         // Cancel between steps: nothing more is started
            }
            DispatchQueue.main.async { self?.finish(status: status, job: job) }
        }
    }

    private enum Slot { case processing, recording, follower }

    /// Runs one process to its end, feeding its output lines to the right state; returns the exit status.
    private func run(_ step: Step, slot: Slot) -> Int32 {
        let toRecording = slot != .processing
        if !step.label.isEmpty {
            DispatchQueue.main.async { self.apply([.stage(step.label)], toRecording: toRecording) }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: step.executable)
        p.arguments = step.arguments
        var env = ProcessInfo.processInfo.environment
        // The window's offline model is passed as --translator (NLLB, mt.py's default, as nothing): an MT_TRANSLATOR
        // inherited from a shell or launchctl would otherwise override a choice of NLLB.
        env.removeValue(forKey: "MT_TRANSLATOR")
        for (k, v) in step.environment { env[k] = v }
        // Business use reaches every mt.py process this app starts (jobs, recordings, the follower, the setup's prepare, a
        // rename), whichever way its step was built: mt.py then never downloads, loads or runs NLLB-200. An inherited
        // MT_BUSINESS is never removed.
        if Runner.businessUse { env[BusinessUse.key] = "1" }
        // Apps started from the Finder get a short PATH; ffmpeg lives in Homebrew's folders.
        env["PATH"] = Engine.extraPath
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch {
            DispatchQueue.main.async { self.apply([.text("Could not start \(step.executable): \(error.localizedDescription)")], toRecording: toRecording) }
            return 127
        }
        lock.lock()
        switch slot {
        case .processing: current = p
        case .recording: recordProcess = p
        case .follower: follower = p
        }
        lock.unlock()

        let handle = pipe.fileHandleForReading
        var buffer = Data()
        // The events go to the main queue in batches, at most one per 100 ms (Core EventCoalescer): the final pass sends
        // hundreds of LINE events in a second, which were as many publishes of the window. What is held is handed on by
        // a trailing timer, or at the end of the output. The coalescer lives on its own serial queue.
        let events = CoalescedEvents { batch in      // on its queue; main.async keeps the batches in order
            DispatchQueue.main.async { self.apply(batch, toRecording: toRecording) }
        }
        // Lines end with a newline or (progress redraws) a carriage return.
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            var parsed: [MTEvent] = []
            while let end = buffer.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                let line = String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...end)
                if !line.isEmpty { parsed.append(EventParser.parse(line)) }
            }
            if !parsed.isEmpty { events.add(parsed) }
        }
        let tail: [MTEvent] = buffer.isEmpty ? [] : [EventParser.parse(String(decoding: buffer, as: UTF8.self))]
        events.finish(tail)                          // delivered before the caller's main.async of the end
        p.waitUntilExit()
        lock.lock()
        switch slot {
        case .processing: if current === p { current = nil }
        case .recording: if recordProcess === p { recordProcess = nil }
        case .follower: if follower === p { follower = nil }
        }
        lock.unlock()
        return p.terminationStatus
    }

    private func apply(_ events: [MTEvent], toRecording: Bool = false) {
        // STAT to the telemetry, LEVEL to the meter: neither changes RunState, so a batch of only those publishes nothing here.
        let routed = EventRouting.split(events)
        if !routed.stats.isEmpty { telemetry.ingest(routed.stats, toRecording: toRecording) }
        if toRecording, let level = routed.level { levelMeter.set(level) }
        let events = routed.state
        guard !events.isEmpty else { return }
        if toRecording {
            guard var s = recordingState else { return }
            for e in events { s.apply(e) }
            recordingState = s
            if let f = s.folder, recordingFolder == nil {
                recordingFolder = f
                recordingSince = Date()                              // mt.py opens its stream right after naming the folder
                pauseClock = PauseClock()
                recordings = Recordings.scan(data: engine.data)      // the new folder is listed nowhere else
            }
        } else {
            guard var s = state else { return }
            for e in events { s.apply(e) }
            state = s
        }
    }

    private func finish(status: Int32, job: QueuedJob) {
        ProcessInfo.processInfo.enableAutomaticTermination("Transcribing")
        telemetry.end(recording: false)
        state?.finish(exitStatus: status, stopRequested: stopRequested)
        works[job.id] = nil
        queue.finishCurrent()
        recordings = Recordings.scan(data: engine.data)
        if job.kind == .setup {
            if status == 0 {
                try? Runner.appVersion.write(to: engine.marker, atomically: true, encoding: .utf8)
                engineStatus = .ready
            } else {
                let tail = state?.log.suffix(3).joined(separator: "\n") ?? ""
                engineStatus = .failed(stopRequested ? "Setup was cancelled." : "Setup failed (exit \(status)).\n\(tail)")
            }
            if let checks = state?.checks["ffmpeg"] { ffmpegMissing = checks != "ok" }
            refresh()
            updateActivity()
            pump()
            return
        }
        lastFinished = state
        lastFolder = state?.folder ?? job.folder
        let sound: String
        switch state?.outcome {
        case .completed?: sound = "Glass"
        case .completedWithErrors?: sound = "Purr"
        default: sound = "Basso"
        }
        // No chime and no Dock bounce while a recording is in progress (a chime sounds in the meeting and can be recorded);
        // the sounds at the end of the recording itself are played where it ends.
        if !isRecording {
            NSSound(named: NSSound.Name(sound))?.play()
            NSApp.requestUserAttention(.informationalRequest)
        }
        showOutcomeAlert = true
        updateActivity()
        pump()
    }
}

/// The events of one process's output, handed on in batches of at most one per 100 ms (Core EventCoalescer). The
/// coalescer lives on its own serial queue: `add` and `finish` (called by the reading thread) wait for it, and the
/// trailing flush runs on it.
private final class CoalescedEvents {
    private let queue = DispatchQueue(label: "Meeting Transcriber events", qos: .userInitiated)
    private var coalescer = EventCoalescer(interval: 0.1)
    private var timerArmed = false
    private let deliver: ([MTEvent]) -> Void

    init(deliver: @escaping ([MTEvent]) -> Void) {
        self.deliver = deliver
    }

    func add(_ events: [MTEvent]) {
        queue.sync { offer(events) }
    }

    /// The end of the output: everything held, then `tail`, at once.
    func finish(_ tail: [MTEvent]) {
        queue.sync {
            let rest = coalescer.drain() + tail
            if !rest.isEmpty { deliver(rest) }
        }
    }

    private func offer(_ events: [MTEvent]) {        // on `queue`
        let now = ProcessInfo.processInfo.systemUptime
        if let batch = coalescer.add(events, now: now) { deliver(batch) }
        if !timerArmed, let due = coalescer.nextDue(now: now) {
            timerArmed = true
            queue.asyncAfter(deadline: .now() + due) { [self] in
                timerArmed = false
                offer([])
            }
        }
    }
}
