import Foundation

/// What a preview (DRYRUN=1) run found for each target, shown before the real
/// mirror starts so it is confirmed once, with the numbers in front of you.
struct PlanReview: Equatable {
    struct Item: Equatable {
        let label: String
        let files: Int?
        let size: String?
        let deletions: Int?
        let outcome: TargetOutcome
        /// Why the real run would not mirror this target; nil when it would.
        let problem: String?

        var willMirror: Bool { problem == nil && files != nil }
    }

    let items: [Item]
    let unreadableSourceCount: Int
    /// An append plan: only missing files are copied, nothing is deleted.
    let isAppend: Bool
    /// Set when the preview itself could not run (source missing, a lock…).
    let failure: String?

    init(model: ProgressModel, isAppend: Bool = false) {
        self.isAppend = isAppend
        items = model.targets.map { target in
            var problem: String? = nil
            switch target.outcome {
            case .notMounted:
                problem = "not mounted; it will be skipped"
            case .failed, .pending, .running:
                let text = target.detail.isEmpty ? "the preview failed" : target.detail
                problem = PlanReview.shortProblem(text)
            case .ok, .partial:
                if target.planFiles == nil { problem = "the preview did not report a plan" }
            }
            return Item(label: target.label, files: target.planFiles, size: target.planSize,
                        deletions: target.planDeletions, outcome: target.outcome, problem: problem)
        }
        unreadableSourceCount = model.unreadableSourceCount
        if case .failure(let reason)? = model.outcome, !items.contains(where: { $0.willMirror }) {
            failure = reason
        } else if case .stopped? = model.outcome {
            failure = "The preview was stopped."
        } else {
            failure = nil
        }
    }

    /// The real run has at least one target to work on.
    var canProceed: Bool { failure == nil && items.contains { $0.willMirror } }

    /// Every target that would be mirrored is already identical to the source.
    var nothingToChange: Bool {
        let active = items.filter { $0.willMirror }
        return !active.isEmpty && active.allSatisfy { ($0.files ?? 0) == 0 && ($0.deletions ?? 0) == 0 }
    }

    var totalDeletions: Int { items.filter { $0.willMirror }.reduce(0) { $0 + ($1.deletions ?? 0) } }

    /// "12 file(s), 4.2 GB to copy, 3 deletion(s)" or the problem.
    func line(for item: Item) -> String {
        if let problem = item.problem { return problem }
        if isAppend { return "\(item.files ?? 0) missing file(s), \(item.size ?? "0 KB") to copy" }
        return "\(item.files ?? 0) file(s), \(item.size ?? "0 KB") to copy, \(item.deletions ?? 0) deletion(s)"
    }

    private static func shortProblem(_ text: String) -> String {
        var t = text
        if t.hasPrefix("ERROR: ") { t = String(t.dropFirst(7)) }
        if t.contains("refused by the deletion limit") {
            return "refused: more deletions than the deletion limit allows; it will not be changed"
        }
        return t
    }
}
