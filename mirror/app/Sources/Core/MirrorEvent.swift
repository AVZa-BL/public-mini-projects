import Foundation

// The mirror script's output, one parsed line at a time. The line formats the
// parser understands are listed in mirror/CODEX_HANDOFF.md ("Output contract
// with the app"); SampleRun.swift holds a complete example run.

/// Outcome of one target, as the script reports it.
enum TargetOutcome: String, Equatable {
    case pending
    case running
    case ok
    case partial
    case failed
    case notMounted
}

/// The script's final verdict line.
enum SummaryKind: Equatable {
    case success
    case successWithWarnings
    case completedWithWarnings
    case failure
}

/// One "[ 42% | 17/40 | 3.4 GB/8.0 GB | ETA 3m 20s] >f+++++++ path" line.
struct TransferProgress: Equatable {
    var percent: Int
    var started: Int
    var planFiles: Int
    var doneSize: String
    var planSize: String
    var eta: String
    var item: String
    /// The target of a prefixed line in a parallel run; nil when the output does not say.
    var label: String? = nil
}

enum MirrorEvent: Equatable {
    case started(String)
    case logFile(String)
    case scanningSource
    case unreadableSource(count: Int)
    case targetBegan(label: String, path: String)
    case preflight(label: String)
    case plan(label: String, files: Int, size: String, deletions: Int)
    case transferStarted(label: String)
    case progress(TransferProgress)
    case transferSummary(label: String, text: String)
    case retry(label: String, status: Int, attempt: Int, maxAttempts: Int)
    case targetOutcome(label: String, outcome: TargetOutcome, text: String)
    case verification(label: String, matched: Bool, text: String)
    case versionRecorded(String)
    case finished(String)
    case summary(SummaryKind, String)
    case error(String)
    case warning(String)
    case info(String)
    case rsyncError(String)
    case itemized(String)
    case other(String)
}
