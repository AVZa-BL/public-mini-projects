import Foundation
import Observation
import UserNotifications
import MTCoreKit

/// One recording in progress (spec section 2.4): audio.wav and phone.json in a new meeting folder, the limit (4 h by
/// default, up to 8 h) with a notice 10 minutes before it, pauses and interruptions with their notes, and the live
/// transcript when it is on.
@MainActor
@Observable
final class RecordingSession {
    struct Plan: Sendable {
        var name: String
        var spoken: [String]
        var translateTo: [String]
        var limitS: Double
        /// The meeting's model: the live model when live is on, else the one for after the meeting.
        var model: String
        var live: Bool
    }

    struct Problem: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    static let maxLimitS = 8.0 * 3600
    static let noticeS = 600.0
    /// Below this much free space the recording stops (spec section 2.4).
    static let minFreeBytes: Int64 = 300_000_000

    let folder: URL
    let title: String
    @ObservationIgnored let app: AppModel
    @ObservationIgnored let sink: CaptureSink
    @ObservationIgnored let recorder: Recorder
    @ObservationIgnored let track: LiveTrack?
    @ObservationIgnored private(set) var live: LiveWorker?
    private(set) var phone: PhoneState
    var elapsed = 0.0
    var level: Float = 0
    /// Paused by the person.
    private(set) var paused = false
    /// Paused by a call or another app.
    private(set) var interruptedBy: PauseReason?
    /// The interruption ended but the recording did not start again by itself.
    private(set) var needsResume = false
    private(set) var liveLines: [TranscriptLine] = []
    private(set) var backlogText: String?
    private(set) var liveStatus: String?
    private(set) var limitNotice: String?
    var stopping = false

    @ObservationIgnored private var pauseStart: (atS: Double, date: Date, reason: PauseReason?)?
    /// Live transcription ended before Stop (LiveWorker's `ended`).
    @ObservationIgnored private var liveOff = false
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var lastSave = 0.0
    @ObservationIgnored private var lastSpaceCheck = Date.distantPast
    @ObservationIgnored private var noticed = false

    private init(app: AppModel, folder: URL, phone: PhoneState, sink: CaptureSink, recorder: Recorder, track: LiveTrack?) {
        self.app = app
        self.folder = folder
        title = MeetingFolder.parse(folder.lastPathComponent).map { $0.name.isEmpty ? "Recording" : $0.name } ?? "Recording"
        self.phone = phone
        self.sink = sink
        self.recorder = recorder
        self.track = track
    }

    static func start(app: AppModel, plan: Plan) async throws -> RecordingSession {
        guard await Recorder.requestPermission() else { throw RecorderError.microphoneDenied }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        let name = MeetingName.clean(plan.name)
        if let problem = MeetingName.problem(name) { throw Problem(text: problem) }
        let free = DeviceInfo.freeBytes(at: app.paths.documents)
        let needed = Int64(plan.limitS * Double(WavHeader.bytesPerSecond)) + 500_000_000
        if free < needed {
            throw Problem(text: "\(megabytes(free)) are free; a recording of up to \(Int(plan.limitS / 3600)) h needs "
                + "\(megabytes(needed)). Choose a shorter limit, or free some space.")
        }
        let folder = try app.store.makeFolder(name: name.isEmpty ? nil : name)
        var phone = PhoneState(state: .recording, created: MeetingFolder.timestamp(Date()), limitS: plan.limitS,
                               spoken: plan.spoken, granularity: "auto", translateTo: plan.translateTo, live: plan.live)
        phone.model = plan.model
        phone.engine = EngineCompute.name
        let sink: CaptureSink
        do {
            try app.store.writePhone(phone, to: folder)
            sink = try CaptureSink(file: folder.appendingPathComponent(MeetingFiles.audio))
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        // The live track is fed from the first sample, so its chunks line up with audio.wav while the model loads.
        let track = plan.live ? LiveTrack(granularity: TranscribeSettings(spoken: plan.spoken, granularity: "auto").granularity)
            : nil
        sink.setLive(track)
        let recorder = Recorder(sink: sink)
        let session = RecordingSession(app: app, folder: folder, phone: phone, sink: sink, recorder: recorder, track: track)
        do {
            try recorder.start()
        } catch {
            recorder.stop()
            sink.finish()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        session.phone.mic = recorder.mic
        recorder.onEvent = { [weak session] event in session?.handle(event) }
        session.save()
        session.startTicker()
        if let track { session.startLive(track, model: plan.model) }
        return session
    }

    private func startLive(_ track: LiveTrack, model: String) {
        liveStatus = "Preparing the model for live transcription"
        Task {
            do {
                // A job cancelled for this recording lets go of its model first (it stops at its next chunk).
                await app.cancelledJobEnded()
                guard !stopping else { return }
                let (engine, _) = try await app.engines.engine(model, folder: app.resources.models.folder(model))
                guard !stopping else { return }
                let decoder = ChunkDecoder(engine: engine, detector: EnergyDetector(), rules: app.resources.rules,
                                           settings: TranscribeSettings(spoken: phone.spoken, granularity: phone.granularity))
                let worker = LiveWorker(track: track, decoder: decoder, model: model, store: app.store, folder: folder,
                                        publish: { update in Task { @MainActor in self.liveUpdate(update) } },
                                        ended: { reason in Task { @MainActor in self.liveEnded(reason) } })
                worker.setBackground(app.sceneInBackground)
                live = worker
                liveStatus = nil
                worker.start()
            } catch {
                sink.setLive(nil)
                liveStatus = "Live transcription is off: \(error.localizedDescription). The meeting is transcribed after Stop."
            }
        }
    }

    private func liveUpdate(_ update: LiveUpdate) {
        liveLines = update.lines
        if !liveOff { backlogText = app.resources.contract.liveBacklogText(update.backlogS) }
    }

    /// The live worker stopped before Stop: the track gets no more samples, and the job after Stop decodes everything
    /// after the last live checkpoint.
    private func liveEnded(_ reason: String) {
        sink.setLive(nil)
        liveOff = true
        backlogText = nil
        liveStatus = "Live transcription is off: \(reason). The rest of the meeting is transcribed after Stop."
    }

    private func startTicker() {
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                self?.tick()
            }
        }
    }

    private func tick() {
        guard !stopping else { return }
        elapsed = sink.recordedSeconds
        level = sink.takePeak()
        if let track, live != nil, !liveOff { backlogText = app.resources.contract.liveBacklogText(track.backlogS) }
        let left = phone.limitS - elapsed
        if left <= Self.noticeS && !noticed {
            noticed = true
            limitNotice = "\(Int(max(0, left) / 60)) minutes left of the \(Int(phone.limitS / 3600)) h limit."
            if app.inBackground { app.notify("The recording stops in 10 minutes. Open the app to extend it by 1 h.") }
        }
        if left <= 0 {
            app.stopRecording(byPerson: false)
            return
        }
        if elapsed - lastSave >= 5 { save() }
        if Date().timeIntervalSince(lastSpaceCheck) >= 60 {
            lastSpaceCheck = Date()
            if DeviceInfo.freeBytes(at: app.paths.documents) < Self.minFreeBytes {
                stopWithNote("The recording stopped here: the phone's storage is almost full")
                return
            }
        }
        if sink.writeFailure != nil { stopWithNote("The recording stopped here: audio.wav could not be written") }
    }

    private func stopWithNote(_ text: String) {
        phone.notes.append("[\(Transcript.hms(elapsed))] \(text)")
        save()
        if app.inBackground { app.notify(text) }
        app.stopRecording(byPerson: false)
    }

    func save() {
        lastSave = elapsed
        phone.recordedS = sink.recordedSeconds
        try? app.store.writePhone(phone, to: folder)
    }

    // MARK: the buttons

    func pause() {
        guard !paused else { return }
        paused = true
        sink.setPaused(true)
        if pauseStart == nil { pauseStart = (sink.recordedSeconds, Date(), nil) }
        save()
    }

    func resume() {
        guard paused else { return }
        paused = false
        if interruptedBy == nil {
            sink.setPaused(false)
            endPause()
        }
    }

    /// The app is in the foreground again. An interruption need not end with a notification ("There is no guarantee
    /// that a begin interruption will have a corresponding end interruption", Audio Session Programming Guide,
    /// Responding to Interruptions): while the recording is still interrupted, "Resume?" is offered, so the person can
    /// always try; resumeAfterInterruption says so when the microphone is still taken.
    func offerResumeIfInterrupted() {
        if interruptedBy != nil && !needsResume { needsResume = true }
    }

    /// "Recording paused. Resume?"
    func resumeAfterInterruption() {
        do {
            try recorder.resumeAfterInterruption()
            handle(.resumed)
        } catch {
            app.message = "The microphone could not start again: \(error.localizedDescription)"
        }
    }

    func extend() {
        phone.limitS = min(Self.maxLimitS, phone.limitS + 3600)
        noticed = false
        limitNotice = nil
        save()
    }

    var canExtend: Bool { phone.limitS < Self.maxLimitS && phone.limitS - elapsed <= Self.noticeS }

    private func endPause() {
        guard let p = pauseStart else { return }
        pauseStart = nil
        phone.pauses.append(PhoneState.Pause(atS: p.atS, lengthS: Date().timeIntervalSince(p.date), reason: p.reason))
        save()
    }

    private func handle(_ event: RecorderEvent) {
        switch event {
        case .interrupted(let reason):
            interruptedBy = reason
            if let p = pauseStart {
                pauseStart = (p.atS, p.date, p.reason ?? reason)
            } else {
                pauseStart = (sink.recordedSeconds, Date(), reason)
            }
        case .resumed:
            interruptedBy = nil
            needsResume = false
            if paused { sink.setPaused(true) } else { endPause() }
        case .needsResume:
            needsResume = true
            // A restart that failed after a configuration change sends no .interrupted: the pause is noted from here.
            if pauseStart == nil { pauseStart = (sink.recordedSeconds, Date(), nil) }
            if app.inBackground {
                app.notify(interruptedBy == .phoneCall ? "The recording is paused by a call. Open the app to resume it."
                           : "The recording is paused. Open the app to resume it.")
            }
        case .routeChanged(let name):
            phone.mic = recorder.mic
            phone.notes.append("[\(Transcript.hms(sink.recordedSeconds))] The microphone changed to \(name)")
            save()
        }
    }

    /// Stops the recording: the live worker finishes its chunk, the header is patched, the meeting is unfinished
    /// until its job is done. A pause still open at the end is not noted (nothing was recorded after it).
    func finish() async {
        stopping = true
        ticker?.cancel()
        pauseStart = nil
        // The microphone first: nothing after Stop (or after the limit) is recorded while the live worker ends its chunk.
        recorder.stop()
        let bytes = sink.finish()
        if let live { await live.stop() }
        live = nil
        phone.recordedS = WavHeader.seconds(dataBytes: bytes)
        phone.state = .unfinished
        try? app.store.writePhone(phone, to: folder)
    }
}

extension AppModel {
    func startRecording(_ plan: RecordingSession.Plan) async {
        guard recording == nil else { return }
        jobsHeld = true
        defer {
            jobsHeld = false
            startNext()
        }
        if plan.live, let running = job, jobIsTranscribing {
            // One model in memory at a time: the job stops at its next chunk and continues from its checkpoint after Stop.
            // A job already writing its files has its transcript and goes on; queued again it would be decoded twice.
            queue.insert(running.folder, at: 0)
            cancelJob()
        }
        do {
            recording = try await RecordingSession.start(app: self, plan: plan)
        } catch {
            message = error.localizedDescription
        }
        refresh()
    }

    /// Stop: from the button (`byPerson`, so the job may go on in the background) or at the limit.
    func stopRecording(byPerson: Bool) {
        guard let session = recording, !session.stopping else { return }
        session.stopping = true
        if byPerson { continued.begin(title: "Transcribing \(session.title)", subtitle: "Finishing the recording") }
        Task {
            await session.finish()
            recording = nil
            transcribe(session.folder, byPerson: false)
            refresh()
        }
    }
}
