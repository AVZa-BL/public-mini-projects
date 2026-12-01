import Foundation
import Observation
import WhisperKit
import MTCoreKit

/// The speed check (spec section 1.7): the iPhone's walk down the ladder (MTCoreKit's IPhoneWalk), each candidate
/// downloaded if needed and measured on the 30 s clip, and the choice saved in speed.json. Measuring one model: the
/// load is timed apart, one warm-up pass is thrown away, two timed passes give rtf (the worse counts), and one more
/// pass while the microphone records into nothing gives rtf_live. A pass is the whole pipeline: voice detection,
/// language detection, decoding and the made-up line screen of every chunk.
@MainActor
@Observable
final class SpeedCheck {
    struct Row: Identifiable, Equatable {
        let id: String
        let label: String
        var status: String
        var result: SpeedResult?
    }

    @ObservationIgnored let app: AppModel
    private(set) var rows: [Row]
    private(set) var running = false
    private(set) var done = false
    /// The walk's question: measure a smaller model for live transcription?
    private(set) var question: String?
    private(set) var problem: String?
    /// Record 30 s with the microphone instead of the bundled clip.
    var useOwnVoice = false
    @ObservationIgnored private var answer: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(app: AppModel) {
        self.app = app
        rows = app.catalogue.models.map { Row(id: $0.id, label: $0.label, status: "", result: nil) }
    }

    func start() {
        guard !running else { return }
        running = true
        done = false
        problem = nil
        task = Task { await run() }
    }

    /// Cancel keeps what was measured.
    func cancel() {
        task?.cancel()
        reply(false)
    }

    func reply(_ yes: Bool) {
        question = nil
        answer?.resume(returning: yes)
        answer = nil
    }

    private func set(_ id: String, _ status: String, result: SpeedResult? = nil) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].status = status
        if let result { rows[i].result = result }
    }

    private func run() async {
        defer { running = false }
        let contract = app.resources.contract
        let clip: [Float]
        do {
            clip = useOwnVoice ? try await recordOwnVoice() : try WavFileAudio(url: app.resources.clip)
                .samples(0..<Int(contract.clipS * Double(WavHeader.sampleRate)))
        } catch {
            problem = error.localizedDescription
            return
        }
        let supported = WhisperKit.recommendedModels().supported
        var walk = IPhoneWalk(ladder: app.catalogue.ladder, supported: supported,
                              availableBytes: DeviceInfo.availableMemory,
                              freeBytes: DeviceInfo.freeBytes(at: app.paths.support),
                              onDisk: app.resources.models.installed, contract: contract)
        for row in rows where !walk.candidates.contains(where: { $0.id == row.id }) {
            set(row.id, "Not offered for this iPhone")
        }
        steps: while !Task.isCancelled {
            await app.engines.unload()                   // the memory gate sees no model of ours loaded
            walk.availableBytes = DeviceInfo.availableMemory
            walk.freeBytes = DeviceInfo.freeBytes(at: app.paths.support)
            switch walk.next() {
            case .measure(let id, _):
                let result = await measure(id, clip: clip)
                walk.record(result)
            case .skip(let id, let reason):
                set(id, reason == .memory ? "Left out: not enough free memory" : "Left out: not enough free space")
            case .askLive(let id):
                let size = app.catalogue.model(id).map { megabytes(app.resources.models.remainingBytes($0)) } ?? "?"
                question = "Live transcription needs a smaller model (download \(size)). Measure it?"
                let yes = await withCheckedContinuation { answer = $0 }
                walk.answer(yes)
            case .stop:
                break steps
            }
        }
        guard !walk.results.isEmpty else {
            if problem == nil { problem = "No model could be measured." }
            return
        }
        var choice = walk.choice
        if let old = app.speed?.choice, old.manual, let model = old.afterModel,
           walk.results.contains(where: { $0.model == model }) {
            choice = old                                 // a choice made by hand stays
        }
        let file = SpeedFile(key: DeviceInfo.speedKey(catalogue: app.catalogue.revision),
                             measuredAt: MeetingFolder.timestamp(Date()), clip: useOwnVoice ? "own-voice" : "bundled",
                             clipS: contract.clipS, results: walk.results, choice: choice,
                             rtfJobs: app.speed?.rtfJobs ?? [:])
        app.saveSpeed(file)
        done = true
    }

    /// Download (if needed) and measure one model; a failure is the result's error, and the walk goes on.
    private func measure(_ id: String, clip: [Float]) async -> SpeedResult {
        let contract = app.resources.contract
        guard let entry = app.catalogue.model(id) else { return SpeedResult(model: id, error: "not in the catalogue") }
        let files = app.resources.models
        if !files.isInstalled(entry) {
            set(id, "Downloading")
            do {
                try await app.downloader.install(entry, files: files, wifiOnly: app.settings.wifiOnly,
                                                 freeBytes: DeviceInfo.freeBytes(at: app.paths.support)) { done, total in
                    Task { @MainActor in self.set(id, "Downloading \(megabytes(done)) / \(megabytes(total))") }
                }
            } catch {
                set(id, "Download failed: \(error.localizedDescription)")
                return SpeedResult(model: id, error: "download: \(error.localizedDescription)")
            }
        }
        let firstLoad = !app.settings.loadedModels.contains(id)
        set(id, firstLoad ? "Preparing (one time; the first load can take 1–2 min)" : "Loading")
        let thermalStart = DeviceInfo.thermal
        let engine: WhisperEngine
        do {
            engine = try await app.engines.engine(id, folder: files.folder(id)).engine
        } catch {
            set(id, "Could not load: \(error.localizedDescription)")
            return SpeedResult(model: id, error: "load: \(error.localizedDescription)")
        }
        if firstLoad { app.settings.loadedModels.append(id) }
        let pipeline = Pipeline(decoder: ChunkDecoder(engine: engine, detector: EnergyDetector(), rules: app.resources.rules,
                                                      settings: TranscribeSettings(spoken: [], granularity: "auto")),
                                model: id)
        let passes = contract.warmupPasses + contract.timedPasses + 1
        do {
            for i in 0..<contract.warmupPasses {
                set(id, "Measuring \(i + 1)/\(passes)")
                _ = try await Self.timed(pipeline, clip)
            }
            _ = engine.takeTokensPerSecond()
            var walls: [Double] = []
            for i in 0..<contract.timedPasses {
                set(id, "Measuring \(contract.warmupPasses + i + 1)/\(passes)")
                walls.append(try await Self.timed(pipeline, clip))
            }
            let tokens = engine.takeTokensPerSecond()
            set(id, "Measuring \(passes)/\(passes), the microphone on")
            let live = try await liveRtf(pipeline, clip, contract: contract)
            let measured = contract.rtf(wallSeconds: walls)
            var result = SpeedResult(model: id, rtf: measured.rtf, rtfLive: live, thermalEnd: DeviceInfo.thermal)
            result.loadS = engine.loadSeconds
            result.firstLoad = firstLoad
            result.rtfPasses = measured.passes
            result.tokensPerS = tokens
            result.thermalStart = thermalStart
            result.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            set(id, Self.describe(result), result: result)
            return result
        } catch {
            set(id, "Failed: \(error.localizedDescription)")
            return SpeedResult(model: id, error: error.localizedDescription)
        }
    }

    static func describe(_ r: SpeedResult) -> String {
        guard let rtf = r.rtf else { return r.error ?? "" }
        let live = r.rtfLive.map { String(format: " (live %.2f)", $0) } ?? " (live not measured)"
        return String(format: "%.2f × real time", rtf) + live
    }

    /// One pass over the clip, wall seconds (monotonic clock), off the main actor.
    static func timed(_ pipeline: Pipeline, _ clip: [Float]) async throws -> Double {
        let clock = ContinuousClock()
        let start = clock.now
        _ = try await Task.detached(priority: .userInitiated) { try await pipeline.run(MemoryAudio(clip)) }.value
        let d = clock.now - start
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// The pass with the recorder running into a sink that keeps nothing; nil without the microphone.
    private func liveRtf(_ pipeline: Pipeline, _ clip: [Float], contract: SpeedContract) async throws -> Double? {
        guard Recorder.permission == .granted, app.recording == nil else { return nil }
        let recorder = Recorder(sink: try CaptureSink(file: nil))
        do { try recorder.start() } catch { return nil }
        defer {
            recorder.stop()
            recorder.sink.finish()
        }
        return try await Self.timed(pipeline, clip) / contract.clipS
    }

    /// "Use my own voice": 30 s from the real recorder.
    private func recordOwnVoice() async throws -> [Float] {
        guard await Recorder.requestPermission() else { throw RecorderError.microphoneDenied }
        let url = app.paths.share.appendingPathComponent("own-voice.wav")
        let recorder = Recorder(sink: try CaptureSink(file: url))
        try recorder.start()
        let seconds = app.resources.contract.clipS
        while recorder.sink.recordedSeconds < seconds && !Task.isCancelled {
            for row in rows { set(row.id, row.result == nil ? "Recording your voice: \(Int(recorder.sink.recordedSeconds)) / \(Int(seconds)) s" : row.status) }
            try? await Task.sleep(for: .milliseconds(250))
        }
        recorder.stop()
        recorder.sink.finish()
        for row in rows where row.result == nil { set(row.id, "") }
        let audio = try WavFileAudio(url: url)
        return try audio.samples(0..<min(audio.sampleCount, Int(seconds * Double(WavHeader.sampleRate))))
    }
}
