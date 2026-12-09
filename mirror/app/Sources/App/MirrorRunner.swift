import Foundation
import AppKit
import Combine

/// Runs the bundled mirror script, feeds its output through the parser and
/// publishes the resulting state to the window.
final class MirrorRunner: ObservableObject {
    static let shared = MirrorRunner()

    struct LogLine: Identifiable {
        enum Kind {
            case plain, info, warning, error, success, progress, itemized
        }
        let id: Int
        let text: String
        let kind: Kind
    }

    @Published private(set) var isRunning = false
    @Published private(set) var model = ProgressModel(targetLabels: [])
    @Published private(set) var configuration: RunConfiguration? = nil
    @Published private(set) var logLines: [LogLine] = []
    @Published private(set) var startupError: String? = nil
    @Published var showOutcomeAlert = false
    /// Start Mirror first previews (DRYRUN=1); the result waits here for one confirmation.
    @Published private(set) var isPlanPreview = false
    @Published private(set) var planReview: PlanReview? = nil
    @Published var showPlanReview = false
    private var plannedConfiguration: RunConfiguration? = nil

    private var process: Process? = nil
    private var stopRequested = false
    private let parser = OutputParser()
    private var nextLineID = 0
    private let maxLogLines = 4000

    /// ~/Library/Logs/Drive Mirror, the macOS place for an app's logs.
    static let logDirectory: String = {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library")
        return library.appendingPathComponent("Logs/Drive Mirror").path
    }()

    static var bundledScriptURL: URL? {
        return Bundle.main.url(forResource: "mirror_external_drives", withExtension: "command")
    }

    var outcome: RunOutcome? { return model.outcome }
    /// "append" or "mirror", for the messages of the current run.
    var jobName: String { return configuration?.isAppend == true ? "append" : "mirror" }
    var logFilePath: String? { return model.logFile }

    func start(_ configuration: RunConfiguration) {
        guard !isRunning else { return }
        guard let script = MirrorRunner.bundledScriptURL else {
            startupError = "The mirror script is missing from the app bundle (Contents/Resources/mirror_external_drives.command)."
            return
        }
        startupError = nil
        self.configuration = configuration
        model = ProgressModel(targetLabels: configuration.targetLabels)
        logLines = []
        nextLineID = 0
        stopRequested = false
        showOutcomeAlert = false

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        process.currentDirectoryURL = script.deletingLastPathComponent()
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in configuration.environment() { environment[key] = value }
        // An app launched from the Finder has a short PATH; the script needs
        // rsync, script, mount and find from the system directories.
        let systemPath = "/usr/bin:/bin:/usr/sbin:/sbin"
        if let path = environment["PATH"], !path.isEmpty {
            environment["PATH"] = path + ":" + systemPath
        } else {
            environment["PATH"] = systemPath
        }
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            startupError = "Could not start the mirror script: \(error.localizedDescription)"
            return
        }
        self.process = process
        isRunning = true
        let what = configuration.dryRun ? "a dry run (preview only)" : "the \(jobName)"
        append("Started \(what) with the script bundled in this app (version \(AppInfo.versionString(info: Bundle.main.infoDictionary))).", kind: .info)

        let handle = pipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let text = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    DispatchQueue.main.async { self?.handle(line: text) }
                }
            }
            if !buffer.isEmpty {
                let text = String(decoding: buffer, as: UTF8.self)
                DispatchQueue.main.async { self?.handle(line: text) }
            }
            process.waitUntilExit()
            let status = process.terminationStatus
            DispatchQueue.main.async { self?.finish(status: status) }
        }
    }

    /// Runs a preview of `configuration` first and shows its plan; the real
    /// mirror starts only after confirmPlan().
    func startWithPlan(_ configuration: RunConfiguration) {
        guard !isRunning else { return }
        var preview = configuration
        preview.dryRun = true
        planReview = nil
        showPlanReview = false
        plannedConfiguration = configuration
        isPlanPreview = true
        start(preview)
        if !isRunning {
            isPlanPreview = false
            plannedConfiguration = nil
        }
    }

    func confirmPlan() {
        guard let configuration = plannedConfiguration, !isRunning else { return }
        showPlanReview = false
        planReview = nil
        plannedConfiguration = nil
        start(configuration)
    }

    func cancelPlan() {
        showPlanReview = false
        planReview = nil
        plannedConfiguration = nil
        append("Cancelled after the preview; nothing was changed on any target.", kind: .info)
    }

    /// Stops the script and everything it started (rsync, the pty wrapper,
    /// tee). The script's EXIT trap then releases its lock.
    func stop() {
        guard isRunning, let process = process else { return }
        stopRequested = true
        append("Stopping: asking the script and rsync to terminate…", kind: .warning)
        ProcessTree.terminate(rootPID: process.processIdentifier)
    }

    private func handle(line: String) {
        let event = parser.parse(line)
        model.apply(event)
        append(OutputParser.clean(line), kind: MirrorRunner.kind(for: event))
    }

    private func finish(status: Int32) {
        process = nil
        isRunning = false
        model.complete(exitStatus: status, stopped: stopRequested)
        if isPlanPreview {
            isPlanPreview = false
            if !stopRequested {
                let review = PlanReview(model: model, isAppend: configuration?.isAppend == true)
                planReview = review
                append(review.canProceed ? "Preview finished: confirm the plan to start the \(jobName)."
                                         : "Preview finished: nothing can be \(review.isAppend ? "appended" : "mirrored") with these settings.",
                       kind: review.canProceed ? .info : .warning)
                NSSound(named: NSSound.Name("Tink"))?.play()
                showPlanReview = true
                return
            }
            plannedConfiguration = nil
        }
        let closing: String
        let kind: LogLine.Kind
        switch model.outcome {
        case .success?:
            closing = "Finished: the \(jobName) completed without warnings (exit status \(status))."
            kind = .success
        case .successWithWarnings?:
            closing = "Finished: the \(jobName) completed with warnings (exit status \(status)); see the lines above."
            kind = .warning
        case .failure(let reason)?:
            closing = "Failed (exit status \(status)): \(reason)"
            kind = .error
        case .stopped?:
            closing = "Stopped by request (exit status \(status))."
            kind = .warning
        case nil:
            closing = "Finished with exit status \(status)."
            kind = .info
        }
        append(closing, kind: kind)
        playSound(for: model.outcome)
        showOutcomeAlert = true
    }

    private func append(_ text: String, kind: LogLine.Kind) {
        nextLineID += 1
        logLines.append(LogLine(id: nextLineID, text: text, kind: kind))
        if logLines.count > maxLogLines {
            logLines.removeFirst(logLines.count - maxLogLines)
        }
    }

    static func kind(for event: MirrorEvent) -> LogLine.Kind {
        switch event {
        case .error, .rsyncError:
            return .error
        case .warning, .unreadableSource, .retry:
            return .warning
        case .verification(_, let matched, _):
            return matched ? .info : .warning
        case .targetOutcome(_, let outcome, _):
            switch outcome {
            case .ok: return .success
            case .partial: return .warning
            case .failed: return .error
            case .notMounted, .pending, .running: return .info
            }
        case .summary(let summaryKind, _):
            switch summaryKind {
            case .success: return .success
            case .successWithWarnings, .completedWithWarnings: return .warning
            case .failure: return .error
            }
        case .progress, .transferSummary:
            return .progress
        case .itemized:
            return .itemized
        case .started, .finished, .logFile, .scanningSource, .targetBegan, .preflight, .plan, .transferStarted, .versionRecorded, .info:
            return .info
        case .other:
            return .plain
        }
    }

    private func playSound(for outcome: RunOutcome?) {
        guard let outcome = outcome else { return }
        let name: String
        switch outcome {
        case .success: name = "Glass"
        case .successWithWarnings: name = "Purr"
        case .failure, .stopped: name = "Basso"
        }
        NSSound(named: NSSound.Name(name))?.play()
    }
}
