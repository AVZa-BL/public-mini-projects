import Foundation

/// Everything the window shows about a run, rebuilt from the script's events.
struct RunState {
    enum Phase: Equatable { case starting, scanning, converting, finished }

    enum Outcome: Equatable {
        case completed            // every file converted
        case nothingToDo          // every video already matches the standard
        case completedWithFailures(Int)
        case preview              // dry run
        case stopped
        case failed(String)       // the script could not start or run
    }

    struct Plan: Equatable {
        var total = 0, convert = 0, skip = 0, broken = 0
        var mediaSeconds = 0, bytes: Int64 = 0, estimateSeconds = 0
        var predictedBytes: Int64 = 0   // 0: older script without a forecast
    }

    /// A video at one or more size percentiles, with its estimated output size (preview only).
    struct Example: Equatable, Identifiable {
        let percentiles: [Int]
        let sourceBytes: Int64, estimatedBytes: Int64, lowBytes: Int64, highBytes: Int64
        let method: String          // sample · whole · bitrate
        let durationSeconds: Int
        let info: String, path: String

        var id: String { return path }
        var grows: Bool { return estimatedBytes > sourceBytes }
        /// "p50" or "p90 · p95 · p99"
        var label: String { return percentiles.map { "p\($0)" }.joined(separator: " · ") }
        /// "+12 %", "−57 %"
        var change: String {
            guard sourceBytes > 0 else { return "" }
            let pct = Int((Double(estimatedBytes - sourceBytes) / Double(sourceBytes) * 100).rounded())
            return (pct > 0 ? "+" : pct < 0 ? "−" : "") + "\(abs(pct)) %"
        }
        /// How sure the estimate is, in a few words.
        var basis: String {
            switch method {
            case "sample": return "\(Format.bytes(lowBytes)) – \(Format.bytes(highBytes))"
            case "whole": return "whole video tested"
            default: return "from bitrate only"
            }
        }
    }

    /// A video being converted right now; several can run at once.
    struct CurrentFile: Equatable, Identifiable {
        var index = 0, count = 0
        var path = "", info = ""
        var durationSeconds = 0, bytes: Int64 = 0
        var percent = 0.0, position = 0, speed = 0.0, eta = 0
        var id: Int { return index }
    }

    struct ResultRow: Identifiable, Equatable {
        let id: Int
        let status: String
        let path: String
        let sourceBytes: Int64
        let outputBytes: Int64
        let elapsed: Int
        let speed: Double
        let originalDeleted: String
        let reason: String
        let code: String            // FailureKind code; "" for converted files
        var ok: Bool { return status == "CONVERTED" }
        var grew: Bool { return ok && outputBytes > sourceBytes }
    }

    var phase: Phase = .starting
    var dryRun = false
    var target = ""                 // "1280x720 · 30 fps"
    var scanIndex = 0, scanTotal = 0, scanPath = ""
    var plan: Plan? = nil
    var brokenFiles: [String] = []
    var examples: [Example] = []
    var active: [CurrentFile] = []      // in the order they were started
    var overallPercent = 0.0
    var overallETA = 0
    var converted = 0, failed = 0
    var bytesIn: Int64 = 0, bytesOut: Int64 = 0
    var results: [ResultRow] = []
    /// Failures per FailureKind code, and every failed path (not capped like `results`).
    var failureCounts: [String: Int] = [:]
    var failedPaths: [String] = []
    var grewFiles = 0               // converted files whose new file is bigger than the original
    var elapsed = 0
    var logPath = "", csvPath = "", errorLogPath = ""
    var doneKind: String? = nil
    var outcome: Outcome? = nil
    var textLines: [String] = []

    static let maxResults = 1000
    static let maxText = 600

    mutating func apply(_ event: StdEvent) {
        switch event {
        case let .start(_, width, height, fps, _, dry, _, _, _):
            dryRun = dry
            target = "\(width)×\(height) · \(fps) fps"
            phase = .scanning
        case let .scan(index, total, path):
            phase = .scanning
            scanIndex = index; scanTotal = total; scanPath = path
        case let .plan(total, convert, skip, broken, media, bytes, estimate, predicted):
            plan = Plan(total: total, convert: convert, skip: skip, broken: broken,
                        mediaSeconds: media, bytes: bytes, estimateSeconds: estimate, predictedBytes: predicted)
            overallETA = estimate
            if !dryRun && convert > 0 { phase = .converting }
        case let .broken(path):
            brokenFiles.append(path)
        case let .example(percentiles, source, estimated, low, high, method, duration, info, path):
            examples.append(Example(percentiles: percentiles, sourceBytes: source, estimatedBytes: estimated,
                                    lowBytes: low, highBytes: high, method: method,
                                    durationSeconds: duration, info: info, path: path))
        case let .file(index, count, duration, bytes, info, path):
            phase = .converting
            active.removeAll { $0.index == index }
            active.append(CurrentFile(index: index, count: count, path: path, info: info,
                                      durationSeconds: duration, bytes: bytes))
        case let .progress(index, percent, position, _, speed, overall, overallEta, fileEta):
            if let i = index == 0 ? active.indices.last : active.firstIndex(where: { $0.index == index }) {
                active[i].percent = percent
                active[i].position = position
                active[i].speed = speed
                active[i].eta = fileEta
            }
            overallPercent = overall
            overallETA = overallEta
        case let .result(index, status, srcBytes, outBytes, el, speed, deleted, path, reason, reasonCode):
            let count = active.first { $0.index == index }?.count ?? 0
            active.removeAll { $0.index == index }
            var code = ""
            if status == "CONVERTED" {
                converted += 1; bytesIn += srcBytes; bytesOut += outBytes
                if outBytes > srcBytes { grewFiles += 1 }
            } else {
                failed += 1
                code = FailureKind.code(status: status, reasonCode: reasonCode)
                failureCounts[code, default: 0] += 1
                failedPaths.append(path)
            }
            results.insert(ResultRow(id: index, status: status, path: path, sourceBytes: srcBytes,
                                     outputBytes: outBytes, elapsed: el, speed: speed,
                                     originalDeleted: deleted, reason: reason, code: code), at: 0)
            if results.count > RunState.maxResults { results.removeLast(results.count - RunState.maxResults) }
            if count > 0, let plan = plan, plan.mediaSeconds == 0 {
                overallPercent = Double(converted + failed) / Double(count) * 100
            }
        case let .summary(ok, fail, _, _, inBytes, outBytes, el, log, csv, errLog):
            converted = ok; failed = fail; bytesIn = inBytes; bytesOut = outBytes
            elapsed = el; logPath = log; csvPath = csv; errorLogPath = errLog
        case let .done(kind, log, csv):
            doneKind = kind
            if !log.isEmpty { logPath = log }
            if !csv.isEmpty { csvPath = csv }
        case let .text(line):
            if line.trimmingCharacters(in: .whitespaces).isEmpty { return }
            textLines.append(line)
            if textLines.count > RunState.maxText { textLines.removeFirst(textLines.count - RunState.maxText) }
        }
    }

    /// Called once the script process has exited.
    mutating func finish(exitStatus: Int32, stopRequested: Bool) {
        phase = .finished
        active = []
        if stopRequested || doneKind == "stopped" || exitStatus == 130 || exitStatus == 143 {
            outcome = .stopped
        } else if doneKind == "dryrun" {
            outcome = .preview
        } else if doneKind == "nothing" || doneKind == "empty" {
            outcome = .nothingToDo
            overallPercent = 100
        } else if doneKind == "complete" {
            outcome = failed > 0 ? .completedWithFailures(failed) : .completed
            if failed == 0 { overallPercent = 100 }
        } else {
            let last = textLines.last ?? "no output"
            outcome = .failed(exitStatus == 0 ? last : "\(last) (exit status \(exitStatus))")
        }
    }

    /// Preview: the plan is known and example videos are being test-encoded.
    var isEstimating: Bool { return dryRun && phase == .scanning && (plan?.convert ?? 0) > 0 }

    var isRunning: Bool { return phase != .finished }

    /// The text of an --only-list file that retries every failed file of this run.
    var retryListText: String? {
        guard !dryRun, !failedPaths.isEmpty else { return nil }
        return failedPaths.joined(separator: "\n") + "\n"
    }

    /// Bytes saved so far by converted files (negative: they grew in total).
    var savedBytes: Int64 { return bytesIn - bytesOut }

    /// Failure groups, most common cause first: [(code, count)].
    var failureGroups: [(code: String, count: Int)] {
        return FailureKind.order.compactMap { c in failureCounts[c].map { (code: c, count: $0) } }
    }

    /// "2 length mismatch, 1 encode error"
    var failureSummary: String {
        return failureGroups.map { "\($0.count) \(FailureKind.label($0.code))" }.joined(separator: ", ")
    }
}
