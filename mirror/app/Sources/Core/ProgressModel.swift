import Foundation

/// What the app knows about one target of the current run.
struct TargetState: Equatable {
    let label: String
    var path: String = ""
    var outcome: TargetOutcome = .pending
    var detail: String = ""
    /// Copy progress of this target, 0...1; nil while no percentage is known.
    var fraction: Double? = nil
    /// True once the real transfer began; a copy with only deletions to apply has no fraction but is not scanning.
    var transferring = false
    var planFiles: Int? = nil
    var planSize: String? = nil
    var planDeletions: Int? = nil
    var verification: String? = nil
    var verificationMatched: Bool? = nil
}

extension TargetOutcome {
    var isFinal: Bool {
        switch self {
        case .ok, .partial, .failed, .notMounted: return true
        case .pending, .running: return false
        }
    }
}

enum RunPhase: Equatable {
    case idle
    case starting
    case scanningSource
    case preflight(String)
    case transferring(String)
    case betweenTargets
    case finishing
    case done
}

enum RunOutcome: Equatable {
    case success
    case successWithWarnings
    case failure(String)
    case stopped
}

/// Folds the script's events into the state the window shows: phase, overall
/// and per-target progress, warnings, errors and the final verdict. Pure
/// value type; the UI layer owns an instance and republishes it.
struct ProgressModel: Equatable {
    private(set) var phase: RunPhase = .idle
    private(set) var targets: [TargetState]
    private(set) var currentLabel: String? = nil
    /// nil means "busy, no percentage known" (an indeterminate bar).
    private(set) var currentFraction: Double? = nil
    private(set) var currentDetail: String = ""
    private(set) var logFile: String? = nil
    private(set) var warnings: [String] = []
    private(set) var errors: [String] = []
    private(set) var rsyncErrorCount: Int = 0
    private(set) var unreadableSourceCount: Int = 0
    /// The paths listed under the unreadable-source warning (absolute, as the script prints them).
    private(set) var unreadablePaths: [String] = []
    private(set) var versionRecord: String? = nil
    private(set) var summaryKind: SummaryKind? = nil
    private(set) var summaryText: String = ""
    private(set) var startedAt: String? = nil
    private(set) var finishedAt: String? = nil
    private(set) var outcome: RunOutcome? = nil

    init(targetLabels: [String]) {
        targets = targetLabels.map { TargetState(label: $0) }
    }

    var isDone: Bool { outcome != nil }

    var finishedTargetCount: Int { targets.filter { $0.outcome.isFinal }.count }

    /// 0...1 across all targets; a running target contributes its own fraction.
    var overallFraction: Double {
        if outcome != nil { return 1 }
        let done = targets.reduce(0.0) { sum, target in
            if target.outcome.isFinal { return sum + 1 }
            return target.outcome == .running ? sum + min(target.fraction ?? 0.1, 0.98) : sum
        }
        var value = done / Double(max(targets.count, 1))
        if phase != .idle && value < 0.02 { value = 0.02 }
        return min(max(value, 0), 1)
    }

    var statusText: String {
        if let outcome = outcome {
            switch outcome {
            case .success: return "Mirror completed"
            case .successWithWarnings: return "Mirror completed with warnings"
            case .failure: return "Mirror failed"
            case .stopped: return "Stopped"
            }
        }
        switch phase {
        case .idle: return "Ready"
        case .starting: return "Starting…"
        case .scanningSource: return "Scanning the source…"
        case .preflight(let label): return "\(label): preflight scan"
        case .transferring(let label): return "\(label): copying"
        case .betweenTargets: return "Next target…"
        case .finishing: return "Finishing…"
        case .done: return "Done"
        }
    }

    func target(_ label: String) -> TargetState? {
        targets.first { $0.label == label }
    }

    private mutating func update(_ label: String, _ change: (inout TargetState) -> Void) {
        guard let index = targets.firstIndex(where: { $0.label == label }) else { return }
        change(&targets[index])
    }

    mutating func apply(_ event: MirrorEvent) {
        switch event {
        case .started(let time):
            phase = .starting
            startedAt = time
        case .logFile(let path):
            logFile = path
        case .scanningSource:
            phase = .scanningSource
            currentLabel = nil
            currentFraction = nil
            currentDetail = "Checking that every source entry can be opened…"
        case .unreadableSource(let count):
            unreadableSourceCount = count
            warnings.append("\(count) source entr(y/ies) cannot be opened by macOS and will be skipped")
        case .targetBegan(let label, let path):
            update(label) { target in
                target.path = path
                target.outcome = .running
                target.fraction = nil
            }
            currentLabel = label
            phase = .preflight(label)
            currentFraction = nil
            currentDetail = "Preflight scan (nothing is changed yet)…"
        case .preflight(let label):
            update(label) { target in
                target.outcome = .running
                target.fraction = nil
            }
            currentLabel = label
            phase = .preflight(label)
            currentFraction = nil
            currentDetail = "Preflight scan (nothing is changed yet)…"
        case .plan(let label, let files, let size, let deletions):
            update(label) { target in
                target.planFiles = files
                target.planSize = size
                target.planDeletions = deletions
            }
            currentDetail = "Plan: \(files) file(s), \(size) to copy, \(deletions) deletion(s)"
        case .transferStarted(let label):
            currentLabel = label
            phase = .transferring(label)
            let files = target(label)?.planFiles ?? 0
            update(label) { target in
                target.fraction = files > 0 ? 0 : nil
                target.transferring = true
            }
            if files > 0 {
                currentFraction = 0
                currentDetail = "Copying 0 of \(files) file(s)…"
            } else {
                currentFraction = nil
                let deletions = target(label)?.planDeletions ?? 0
                currentDetail = deletions > 0 ? "Nothing to copy; applying \(deletions) deletion(s)…" : "Nothing to copy; finishing this target…"
            }
        case .progress(let progress):
            let percent = min(max(progress.percent, 0), 100)
            currentFraction = Double(percent) / 100
            let detail = "\(progress.started) of \(progress.planFiles) file(s) · \(progress.doneSize) of \(progress.planSize) · ETA \(progress.eta)"
            currentDetail = detail
            if let label = progress.label ?? currentLabel {
                currentLabel = label
                update(label) { target in
                    target.detail = detail
                    target.fraction = Double(percent) / 100
                }
            }
        case .transferSummary(let label, let text):
            currentFraction = 1
            currentDetail = text
            update(label) { target in
                target.detail = text
                target.fraction = 1
            }
        case .retry(let label, let status, let attempt, let maxAttempts):
            let text = "rsync exited with status \(status) on attempt \(attempt) of \(maxAttempts); retrying"
            warnings.append("\(label): \(text)")
            currentDetail = text + "…"
            currentFraction = nil
            phase = .preflight(label)
            update(label) { target in target.fraction = nil }
        case .targetOutcome(let label, let outcome, let text):
            update(label) { target in
                target.outcome = outcome
                target.detail = text
            }
            if outcome == .failed { errors.append(text) }
            if currentLabel == label || currentLabel == nil {
                currentLabel = nil
                currentFraction = nil
                currentDetail = ""
                phase = .betweenTargets
            }
        case .verification(let label, let matched, let text):
            update(label) { target in
                target.verification = text
                target.verificationMatched = matched
            }
            if !matched { warnings.append("\(label) \(text)") }
        case .versionRecorded(let text):
            versionRecord = text
        case .finished(let time):
            finishedAt = time
            phase = .finishing
            currentLabel = nil
            currentFraction = nil
        case .summary(let kind, let text):
            summaryKind = kind
            summaryText = text
        case .error(let text):
            errors.append(text)
        case .warning(let text):
            warnings.append(text)
        case .rsyncError:
            rsyncErrorCount += 1
        case .other(let line):
            // "WARNING:   <path>" lines right after the count list the unreadable entries.
            let prefix = "WARNING:   "
            if line.hasPrefix(prefix), unreadablePaths.count < unreadableSourceCount {
                let path = String(line.dropFirst(prefix.count))
                if path.hasPrefix("/") { unreadablePaths.append(path) }
            }
        case .info, .itemized:
            break
        }
        followRunningTarget()
    }

    /// With copies running side by side the single "current target" bar has to pick one.
    private mutating func followRunningTarget() {
        let running = targets.filter { $0.outcome == .running }
        guard running.count > 1 || (currentLabel == nil && !running.isEmpty) else { return }
        guard let followed = ProgressModel.targetToFollow(running) else { return }
        currentLabel = followed.label
        currentFraction = followed.fraction
        currentDetail = followed.detail.isEmpty ? "\(followed.label): working…" : "\(followed.label): \(followed.detail)"
        phase = followed.transferring ? .transferring(followed.label) : .preflight(followed.label)
    }

    /// Which of the running targets the single progress bar shows. `fraction` is nil during a preflight.
    static func targetToFollow(_ running: [TargetState]) -> TargetState? {
        // The one furthest along: it is the drive that will be free first. A preflight counts as not started.
        return running.max { ($0.fraction ?? -1) < ($1.fraction ?? -1) }
    }

    /// Called once the script has exited.
    mutating func complete(exitStatus: Int32, stopped: Bool) {
        phase = .done
        currentLabel = nil
        currentFraction = nil
        if stopped || exitStatus != 0 {
            for index in targets.indices where !targets[index].outcome.isFinal {
                targets[index].outcome = .failed
            }
        }
        if stopped {
            outcome = .stopped
            currentDetail = "Stopped before the run finished; run it again to complete."
            return
        }
        if exitStatus != 0 {
            let reason: String
            if let last = errors.last {
                reason = last
            } else if !summaryText.isEmpty {
                reason = summaryText
            } else {
                reason = "The mirror script exited with status \(exitStatus)."
            }
            outcome = .failure(reason)
            currentDetail = reason
            return
        }
        let hasPartialOrFailed = targets.contains { $0.outcome == .partial || $0.outcome == .failed }
        let clean = summaryKind == .success && warnings.isEmpty && rsyncErrorCount == 0 && !hasPartialOrFailed
        outcome = clean ? .success : .successWithWarnings
        currentDetail = summaryText.isEmpty ? "Finished." : summaryText
    }
}
