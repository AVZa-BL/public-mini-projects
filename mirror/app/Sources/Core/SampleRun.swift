import Foundation

/// A complete run of the script (two targets, one known unreadable source
/// entry, a copy with progress lines), used by the tests and by the app's
/// `--self-test` flag. Keep it in step with the output contract in
/// mirror/CODEX_HANDOFF.md.
enum SampleRun {
    static let lines: [String] = [
        "Drive Mirror started at 2026-10-01 11:22:46",
        "Log: /Users/me/Library/Logs/Drive Mirror/mirror_2026-10-01_11-22-46.log",
        "INFO: rsync: /usr/bin/rsync (openrsync: protocol version 29)",
        "INFO: Scanning source for entries that are listed but cannot be opened...",
        "WARNING: 1 source entr(y/ies) cannot be opened by macOS and will be SKIPPED by rsync:",
        "WARNING:   /Volumes/SSDport CH1/34/AR/accented-name.mp4",
        "WARNING: This is a file-system/driver issue (typically exFAT + accented file names), not an rsync problem.",
        "WARNING: Any existing copy of these files on the target is left untouched.",
        "INFO: rsync flags: -a --delete-after --stats --exclude=._* --exclude=.DS_Store --itemize-changes",
        "--- Mirroring to TARGET1: /Volumes/AZ/34 ---",
        "INFO: TARGET1 preflight scan; no target changes will be made.",
        "rsync(87801): error: /Volumes/SSDport CH1/34/AR/accented-name.mp4: open (2) in /Users/me: No such file or directory",
        "Number of files: 2202",
        "INFO: 6 line(s) not shown (Apple metadata deletions and directory timestamp updates).",
        "INFO: TARGET1 scan found 0 target deletion(s) of real files.",
        "INFO: TARGET1 plan: 0 file(s), 0 KB to copy; 0 deletion(s).",
        "WARNING: TARGET1 preflight reported status 23 (partial: some source files are unreadable); continuing with the real transfer.",
        "INFO: TARGET1: removed 40 stale Apple metadata sidecar(s) (never limited).",
        "INFO: TARGET1 real transfer started at 2026-10-01 11:22:51.",
        "\u{04}.d..t.... ./\r",
        "rsync(87818): error: /Volumes/SSDport CH1/34/AR/accented-name.mp4: open (2) in /Users/me: No such file or directory",
        "INFO: 6 line(s) not shown (Apple metadata deletions and directory timestamp updates).",
        "PROGRESS: TARGET1 copied 0 of 0 planned file(s), 0 KB in 2s; 1 known unreadable source file(s) skipped (rsync status 23).",
        "INFO: TARGET1: removed 2200 remaining Apple metadata sidecar(s) (never limited).",
        "SUCCESS (with warnings): TARGET1 mirror completed on attempt 1 of 3; rsync status 23 means some source files could not be read and were skipped (see WARNING lines above).",
        "INFO: TARGET1 verification: 2167 regular file(s) in source, 2167 in target.",
        "INFO: TARGET1 verification: file counts match.",
        "--- Mirroring to TARGET2: /Volumes/HDD 2tb/34 ---",
        "INFO: TARGET2 preflight scan; no target changes will be made.",
        ">f+++++++ AR/clip-01.mp4",
        "*deleting   AR/old-clip.mp4",
        "INFO: TARGET2 scan found 1 target deletion(s) of real files.",
        "INFO: TARGET2 plan: 2 file(s), 3.4 GB to copy; 1 deletion(s).",
        "INFO: TARGET2 real transfer started at 2026-10-01 11:22:56.",
        "[  0% | 1/2 | 0 KB/3.4 GB | ETA --] >f+++++++ AR/clip-01.mp4",
        "[ 50% | 2/2 | 1.7 GB/3.4 GB | ETA 1m 05s] >f+++++++ AR/clip-02.mp4",
        "*deleting   AR/old-clip.mp4",
        "PROGRESS: TARGET2 copied 2 of 2 planned file(s), 3.4 GB in 2m 10s; 1 known unreadable source file(s) skipped (rsync status 23).",
        "SUCCESS (with warnings): TARGET2 mirror completed on attempt 1 of 3; rsync status 23 means some source files could not be read and were skipped (see WARNING lines above).",
        "INFO: TARGET2 verification: 2167 regular file(s) in source, 2166 in target.",
        "WARNING: TARGET2 verification: file counts differ (source 2167 vs target 2166). See the itemized list above for details.",
        "Drive Mirror finished at 2026-10-01 11:23:15",
        "INFO: Mirror version 4: 2135 video(s), 2167 file(s), 792.9 GB from SSDport CH1/34.",
        "INFO: Version 4 recorded at /Volumes/SSDport CH1/34.mirror-version.txt",
        "SUCCESS (with warnings): All 2 attempted target mirror(s) completed; 2 of them skipped unreadable source file(s) (1 listed before the transfer).",
    ]

    /// Feeds the sample through the parser and the model and returns every
    /// expectation that fails (empty when all is well).
    static func verify() -> [String] {
        let parser = OutputParser()
        var model = ProgressModel(targetLabels: ["TARGET1", "TARGET2"])
        var problems: [String] = []
        var sawProgressFraction = false
        for line in lines {
            model.apply(parser.parse(line))
            if let fraction = model.currentFraction, fraction > 0.4, fraction < 0.6 { sawProgressFraction = true }
        }
        func expect(_ condition: Bool, _ message: String) {
            if !condition { problems.append(message) }
        }
        expect(model.logFile == "/Users/me/Library/Logs/Drive Mirror/mirror_2026-10-01_11-22-46.log", "log file path not captured")
        expect(model.unreadableSourceCount == 1, "unreadable source count is \(model.unreadableSourceCount), expected 1")
        expect(model.unreadablePaths == ["/Volumes/SSDport CH1/34/AR/accented-name.mp4"], "unreadable paths are \(model.unreadablePaths)")
        expect(model.targets.count == 2, "expected 2 targets, got \(model.targets.count)")
        expect(model.target("TARGET1")?.path == "/Volumes/AZ/34", "TARGET1 path not captured")
        expect(model.target("TARGET1")?.outcome == .partial, "TARGET1 outcome is \(String(describing: model.target("TARGET1")?.outcome)), expected partial")
        expect(model.target("TARGET1")?.planFiles == 0, "TARGET1 plan files not parsed")
        expect(model.target("TARGET1")?.verificationMatched == true, "TARGET1 verification should match")
        expect(model.target("TARGET2")?.outcome == .partial, "TARGET2 outcome should be partial")
        expect(model.target("TARGET2")?.planFiles == 2, "TARGET2 plan files is \(String(describing: model.target("TARGET2")?.planFiles)), expected 2")
        expect(model.target("TARGET2")?.planSize == "3.4 GB", "TARGET2 plan size not parsed")
        expect(model.target("TARGET2")?.planDeletions == 1, "TARGET2 plan deletions not parsed")
        expect(model.target("TARGET2")?.verificationMatched == false, "TARGET2 verification should differ")
        expect(sawProgressFraction, "the 50% progress line did not move the current fraction")
        expect(model.versionRecord != nil, "version record line not captured")
        expect(model.summaryKind == .successWithWarnings, "summary kind is \(String(describing: model.summaryKind)), expected successWithWarnings")
        expect(model.phase == .finishing, "phase before exit is \(model.phase), expected finishing")
        expect(model.rsyncErrorCount == 2, "rsync error count is \(model.rsyncErrorCount), expected 2")
        model.complete(exitStatus: 0, stopped: false)
        expect(model.outcome == .successWithWarnings, "final outcome is \(String(describing: model.outcome)), expected successWithWarnings")
        expect(model.overallFraction == 1, "overall fraction after completion is \(model.overallFraction), expected 1")
        expect(model.isDone, "model should be done after completion")
        return problems
    }
}
