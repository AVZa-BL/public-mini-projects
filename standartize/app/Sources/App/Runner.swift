import Foundation
import AppKit
import Combine

/// Runs the bundled standardizer script and turns its output into RunState.
final class Runner: ObservableObject {
    static let shared = Runner()

    @Published private(set) var state: RunState? = nil
    @Published private(set) var startupError: String? = nil
    @Published var showOutcomeAlert = false

    private var process: Process? = nil
    private var stopRequested = false

    var isRunning: Bool { return process != nil }

    static var bundledScriptURL: URL? {
        return Bundle.main.url(forResource: "Standardize-720p30-macOS-v1", withExtension: "sh")
    }

    /// ~/Library/Logs/Video Standardizer — the default log folder.
    static let defaultLogDirectory: String = {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library")
        return library.appendingPathComponent("Logs/Video Standardizer").path
    }()

    func start(_ settings: JobSettings, dryRun: Bool, onlyList: String? = nil) {
        guard process == nil else { return }
        guard let script = Runner.bundledScriptURL else {
            startupError = "The standardizer script is missing from the app bundle."
            return
        }
        startupError = nil
        stopRequested = false
        showOutcomeAlert = false
        var fresh = RunState()
        fresh.dryRun = dryRun
        state = fresh

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = settings.arguments(scriptPath: script.path, dryRun: dryRun, onlyList: onlyList)
        var env = ProcessInfo.processInfo.environment
        for (k, v) in settings.environment() { env[k] = v }
        // Apps started from the Finder get a short PATH; the script adds
        // Homebrew's folders itself, the system ones are added here.
        let systemPath = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = (env["PATH"].map { $0 + ":" } ?? "") + systemPath
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice

        do {
            try p.run()
        } catch {
            startupError = "Could not start the script: \(error.localizedDescription)"
            state = nil
            return
        }
        process = p
        ProcessInfo.processInfo.disableAutomaticTermination("Converting videos")

        let handle = pipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            var pending: [StdEvent] = []
            var lastFlush = Date()
            func flush() {
                guard !pending.isEmpty else { return }
                let batch = pending
                pending.removeAll()
                DispatchQueue.main.async { self?.apply(batch) }
                lastFlush = Date()
            }
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    pending.append(EventParser.parse(line))
                }
                // batch UI updates (scan events can arrive thousands per second)
                if Date().timeIntervalSince(lastFlush) > 0.15 { flush() }
            }
            if !buffer.isEmpty { pending.append(EventParser.parse(String(decoding: buffer, as: UTF8.self))) }
            flush()
            p.waitUntilExit()
            let status = p.terminationStatus
            DispatchQueue.main.async { self?.finish(status: status) }
        }
    }

    func reportStartupError(_ message: String) { startupError = message }

    /// Asks the script to stop. Its TERM handler stops ffmpeg, deletes the
    /// half-written file and keeps the original. If it has not exited after
    /// 10 s, the whole process tree is terminated.
    func stop() {
        guard let p = process else { return }
        stopRequested = true
        kill(p.processIdentifier, SIGTERM)
        let pid = p.processIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self = self, let current = self.process, current.processIdentifier == pid else { return }
            ProcessTree.terminate(rootPID: pid)
        }
    }

    private func apply(_ events: [StdEvent]) {
        guard var s = state else { return }
        for e in events { s.apply(e) }
        state = s
        updateDockBadge()
    }

    private func finish(status: Int32) {
        process = nil
        ProcessInfo.processInfo.enableAutomaticTermination("Converting videos")
        state?.finish(exitStatus: status, stopRequested: stopRequested)
        NSApp.dockTile.badgeLabel = nil
        let sound: String
        switch state?.outcome {
        case .completed?, .preview?, .nothingToDo?: sound = "Glass"
        case .completedWithFailures?: sound = "Purr"
        default: sound = "Basso"
        }
        NSSound(named: NSSound.Name(sound))?.play()
        NSApp.requestUserAttention(.informationalRequest)
        showOutcomeAlert = true
    }

    private func updateDockBadge() {
        guard let s = state, s.phase == .converting, !s.dryRun else {
            NSApp.dockTile.badgeLabel = nil
            return
        }
        NSApp.dockTile.badgeLabel = "\(Int(s.overallPercent))%"
    }
}
