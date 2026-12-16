import Foundation

/// Turns one line of the mirror script's output into a MirrorEvent. Pure
/// string matching, no regular expressions, so it runs identically on macOS
/// and on the Linux test runner.
struct OutputParser {
    init() {}

    func parse(_ raw: String) -> MirrorEvent {
        let parts = OutputParser.splitJobPrefix(OutputParser.clean(raw))
        let event = parseBody(parts.body)
        if let label = parts.label, case .progress(var progress) = event {
            progress.label = label
            return .progress(progress)
        }
        return event
    }

    /// "TARGET2| >f+++ a" -> ("TARGET2", ">f+++ a"): the script marks unlabelled lines of parallel copies.
    static func splitJobPrefix(_ line: String) -> (label: String?, body: String) {
        guard line.hasPrefix("TARGET"), let bar = line.range(of: "| ") else { return (nil, line) }
        let label = String(line[line.startIndex..<bar.lowerBound])
        guard !label.dropFirst(6).isEmpty, label.dropFirst(6).allSatisfy({ $0.isNumber }) else { return (nil, line) }
        return (label, String(line[bar.upperBound...]))
    }

    private func parseBody(_ line: String) -> MirrorEvent {
        if line.isEmpty { return .other(line) }

        if let progress = parseProgress(line) { return .progress(progress) }

        if let rest = strip("Drive Mirror started at ", from: line) { return .started(rest) }
        if let rest = strip("Drive Mirror finished at ", from: line) { return .finished(rest) }
        if let rest = strip("Log: ", from: line) { return .logFile(rest) }

        if let rest = strip("--- Mirroring to ", from: line) ?? strip("--- Appending to ", from: line) {
            var body = rest
            if body.hasSuffix(" ---") { body = String(body.dropLast(4)) }
            if let separator = body.range(of: ": ") {
                let label = String(body[body.startIndex..<separator.lowerBound])
                let path = String(body[separator.upperBound...])
                return .targetBegan(label: label, path: path)
            }
            return .other(line)
        }

        if let rest = strip("INFO: ", from: line) { return parseInfo(rest, line: line) }
        if let rest = strip("WARNING: ", from: line) { return parseWarning(rest, line: line) }
        if let rest = strip("SUCCESS (with warnings): ", from: line) {
            if rest.hasPrefix("All ") { return .summary(.successWithWarnings, line) }
            if let parts = splitLabel(rest), OutputParser.isJobCompleted(parts.rest) {
                return .targetOutcome(label: parts.label, outcome: .partial, text: line)
            }
            return .other(line)
        }
        if let rest = strip("SUCCESS: ", from: line) {
            if rest.hasPrefix("All ") { return .summary(.success, line) }
            if let parts = splitLabel(rest), OutputParser.isJobCompleted(parts.rest) {
                return .targetOutcome(label: parts.label, outcome: .ok, text: line)
            }
            return .other(line)
        }
        if let rest = strip("ERROR: ", from: line) {
            if let parts = splitLabel(rest), parts.rest.hasPrefix("mirror ") || parts.rest.hasPrefix("append ") {
                return .targetOutcome(label: parts.label, outcome: .failed, text: line)
            }
            if rest.hasPrefix("All attempted target mirrors failed") || rest.hasPrefix("All attempted target appends failed") {
                return .summary(.failure, line)
            }
            return .error(rest)
        }
        if let rest = strip("PROGRESS: ", from: line) {
            if let parts = splitLabel(rest) { return .transferSummary(label: parts.label, text: parts.rest) }
            return .other(line)
        }
        if line.hasPrefix("rsync(") || line.hasPrefix("rsync: ") || line.hasPrefix("rsync error") {
            return .rsyncError(line)
        }
        if OutputParser.isItemized(line) { return .itemized(line) }
        return .other(line)
    }

    // MARK: - Pieces

    /// Strips a pseudo-terminal's carriage returns and the EOT the script's
    /// closed stdin leaves in front of the first transfer line.
    static func clean(_ raw: String) -> String {
        var text = raw
        if text.hasSuffix("\r") { text.removeLast() }
        text = text.replacingOccurrences(of: "\u{04}", with: "")
        return text.replacingOccurrences(of: "\r", with: "")
    }

    /// "mirror completed ..." or, for an append (APPEND_FROM), "append completed ...".
    static func isJobCompleted(_ text: String) -> Bool {
        return text.hasPrefix("mirror completed") || text.hasPrefix("append completed")
    }

    static func isItemized(_ line: String) -> Bool {
        let prefixes = [">f", "<f", "cd+", ".d", ".f", "*deleting", "deleting ", "hf", "cL"]
        for prefix in prefixes where line.hasPrefix(prefix) { return true }
        return false
    }

    private func strip(_ prefix: String, from line: String) -> String? {
        guard line.hasPrefix(prefix) else { return nil }
        return String(line.dropFirst(prefix.count))
    }

    /// "TARGET1 plan: ..." -> ("TARGET1", "plan: ...")
    private func splitLabel(_ text: String) -> (label: String, rest: String)? {
        guard let space = text.firstIndex(of: " ") else { return nil }
        let label = String(text[text.startIndex..<space])
        let rest = String(text[text.index(after: space)...])
        guard !label.isEmpty, !rest.isEmpty else { return nil }
        return (label, rest)
    }

    private func firstInt(in text: String) -> Int? {
        let token = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first ?? ""
        return Int(token)
    }

    private func parseInfo(_ rest: String, line: String) -> MirrorEvent {
        if rest.hasPrefix("Scanning source for entries") { return .scanningSource }
        if rest.hasPrefix("Mirror version ") { return .versionRecorded(rest) }
        guard let parts = splitLabel(rest) else { return .info(rest) }
        let label = parts.label
        let tail = parts.rest
        if tail.hasPrefix("preflight scan") { return .preflight(label: label) }
        if tail.hasPrefix("real transfer started") { return .transferStarted(label: label) }
        if tail.hasPrefix("is not mounted; skipping") {
            return .targetOutcome(label: label, outcome: .notMounted, text: line)
        }
        if tail.hasPrefix("verification: file counts match") || tail.hasPrefix("verification: all ") {
            return .verification(label: label, matched: true, text: tail)
        }
        if let planText = strip("plan: ", from: tail), let plan = parsePlan(planText) {
            return .plan(label: label, files: plan.files, size: plan.size, deletions: plan.deletions)
        }
        return .info(rest)
    }

    /// "0 file(s), 0 KB to copy; 0 deletion(s)."
    private func parsePlan(_ text: String) -> (files: Int, size: String, deletions: Int)? {
        let parts = text.components(separatedBy: ", ")
        guard parts.count == 2, let files = firstInt(in: parts[0]) else { return nil }
        let tail = parts[1].components(separatedBy: " to copy; ")
        guard tail.count == 2, let deletions = firstInt(in: tail[1]) else { return nil }
        return (files, tail[0], deletions)
    }

    private func parseWarning(_ rest: String, line: String) -> MirrorEvent {
        // Indented continuation lines list paths under a warning; they are not
        // warnings of their own.
        if rest.hasPrefix(" ") { return .other(line) }
        if rest.hasPrefix("Mirror completed with warnings") || rest.hasPrefix("Append completed with warnings") {
            return .summary(.completedWithWarnings, line)
        }
        if rest.contains("source entr(y/ies) cannot be opened"), let count = firstInt(in: rest) {
            return .unreadableSource(count: count)
        }
        if let parts = splitLabel(rest) {
            if parts.rest.hasPrefix("verification: ") {
                return .verification(label: parts.label, matched: false, text: parts.rest)
            }
            if let retry = parseRetry(parts.rest) {
                return .retry(label: parts.label, status: retry.status, attempt: retry.attempt, maxAttempts: retry.maxAttempts)
            }
        }
        return .warning(rest)
    }

    /// "rsync exited with status 25 on attempt 1 of 3; retrying after 2s."
    private func parseRetry(_ text: String) -> (status: Int, attempt: Int, maxAttempts: Int)? {
        guard text.hasPrefix("rsync exited with status "), text.contains("; retrying") else { return nil }
        let words = text.split(separator: " ").map(String.init)
        // words: rsync exited with status 25 on attempt 1 of 3; retrying ...
        guard words.count >= 10, let status = Int(words[4]), let attempt = Int(words[7]) else { return nil }
        let maxToken = words[9].hasSuffix(";") ? String(words[9].dropLast()) : words[9]
        guard let maxAttempts = Int(maxToken) else { return nil }
        return (status, attempt, maxAttempts)
    }

    /// "[ 42% | 17/40 | 3.4 GB/8.0 GB | ETA 3m 20s] >f+++++++ path"
    private func parseProgress(_ line: String) -> TransferProgress? {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
        let header = String(line[line.index(after: line.startIndex)..<close])
        let fields = header.components(separatedBy: " | ")
        guard fields.count == 4 else { return nil }
        let percentText = fields[0].trimmingCharacters(in: .whitespaces)
        guard percentText.hasSuffix("%"), let percent = Int(percentText.dropLast()) else { return nil }
        let counts = fields[1].split(separator: "/", maxSplits: 1).map(String.init)
        guard counts.count == 2, let started = Int(counts[0]), let planFiles = Int(counts[1]) else { return nil }
        let sizes = fields[2].split(separator: "/", maxSplits: 1).map(String.init)
        guard sizes.count == 2, fields[3].hasPrefix("ETA ") else { return nil }
        let eta = String(fields[3].dropFirst(4))
        var item = String(line[line.index(after: close)...])
        item = item.trimmingCharacters(in: .whitespaces)
        return TransferProgress(percent: percent, started: started, planFiles: planFiles,
                                doneSize: sizes[0], planSize: sizes[1], eta: eta, item: item)
    }
}
