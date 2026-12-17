import Foundation

// Minimal test program for the platform-independent core: compiled together
// with Sources/Core on Linux (CI) or macOS, no XCTest needed.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

let parser = OutputParser()

// Individual line formats.
check(parser.parse("Drive Mirror started at 2026-10-01 11:22:46") == .started("2026-10-01 11:22:46"), "started line")
check(parser.parse("Log: /tmp/x.log") == .logFile("/tmp/x.log"), "log line")
check(parser.parse("--- Mirroring to TARGET1: /Volumes/HDD 2tb/34 ---") == .targetBegan(label: "TARGET1", path: "/Volumes/HDD 2tb/34"), "target began line")
check(parser.parse("INFO: TARGET1 preflight scan; no target changes will be made.") == .preflight(label: "TARGET1"), "preflight line")
check(parser.parse("INFO: TARGET1 plan: 12 file(s), 4.2 GB to copy; 3 deletion(s).") == .plan(label: "TARGET1", files: 12, size: "4.2 GB", deletions: 3), "plan line")
check(parser.parse("INFO: TARGET2 real transfer started at 2026-10-01 01:59:35.") == .transferStarted(label: "TARGET2"), "transfer started line")
check(parser.parse("INFO: TARGET2 is not mounted; skipping: /Volumes/(none)") == .targetOutcome(label: "TARGET2", outcome: .notMounted, text: "INFO: TARGET2 is not mounted; skipping: /Volumes/(none)"), "not mounted line")
check(parser.parse("INFO: TARGET1 verification: file counts match.") == .verification(label: "TARGET1", matched: true, text: "verification: file counts match."), "verification match line")
check(parser.parse("INFO: TARGET1 verification: file counts match except 1 known unreadable source file(s).") == .verification(label: "TARGET1", matched: true, text: "verification: file counts match except 1 known unreadable source file(s)."), "verification explained-gap line")
check(parser.parse("INFO: Mirror version 4: 2135 video(s), 2167 file(s), 792.9 GB from SSDport CH1/34.") == .versionRecorded("Mirror version 4: 2135 video(s), 2167 file(s), 792.9 GB from SSDport CH1/34."), "version line")
check(parser.parse("INFO: 6 line(s) not shown (Apple metadata deletions and directory timestamp updates).") == .info("6 line(s) not shown (Apple metadata deletions and directory timestamp updates)."), "plain info line")
check(parser.parse("WARNING: 1 source entr(y/ies) cannot be opened by macOS and will be SKIPPED by rsync:") == .unreadableSource(count: 1), "unreadable count line")
check(parser.parse("WARNING:   /Volumes/AZ/34/AR/x.mp4") == .other("WARNING:   /Volumes/AZ/34/AR/x.mp4"), "indented warning continuation is not a warning")
check(parser.parse("WARNING: TARGET1 rsync exited with status 25 on attempt 1 of 3; retrying after 2s.") == .retry(label: "TARGET1", status: 25, attempt: 1, maxAttempts: 3), "retry line")
check(parser.parse("WARNING: TARGET2 verification: file counts differ (source 2167 vs target 2166). See the itemized list above for details.") == .verification(label: "TARGET2", matched: false, text: "verification: file counts differ (source 2167 vs target 2166). See the itemized list above for details."), "verification differ line")
check(parser.parse("WARNING: Mirror completed with warnings: 1 succeeded (0 with skipped files), 1 failed.") == .summary(.completedWithWarnings, "WARNING: Mirror completed with warnings: 1 succeeded (0 with skipped files), 1 failed."), "completed with warnings summary")
check(parser.parse("WARNING: TARGET1 preflight reported status 23 (partial: some source files are unreadable); continuing with the real transfer.") == .warning("TARGET1 preflight reported status 23 (partial: some source files are unreadable); continuing with the real transfer."), "plain warning line")
check(parser.parse("SUCCESS: TARGET1 mirror completed on attempt 1 of 3.") == .targetOutcome(label: "TARGET1", outcome: .ok, text: "SUCCESS: TARGET1 mirror completed on attempt 1 of 3."), "target ok line")
check(parser.parse("SUCCESS (with warnings): TARGET2 mirror completed on attempt 2 of 3; rsync status 23 means some source files could not be read and were skipped (see WARNING lines above).") == .targetOutcome(label: "TARGET2", outcome: .partial, text: "SUCCESS (with warnings): TARGET2 mirror completed on attempt 2 of 3; rsync status 23 means some source files could not be read and were skipped (see WARNING lines above)."), "target partial line")
check(parser.parse("SUCCESS: All 2 attempted target mirror(s) completed.") == .summary(.success, "SUCCESS: All 2 attempted target mirror(s) completed."), "success summary")
check(parser.parse("SUCCESS (with warnings): All 2 attempted target mirror(s) completed; 2 of them skipped unreadable source file(s) (1 listed before the transfer).") == .summary(.successWithWarnings, "SUCCESS (with warnings): All 2 attempted target mirror(s) completed; 2 of them skipped unreadable source file(s) (1 listed before the transfer)."), "success with warnings summary")
check(parser.parse("ERROR: TARGET1 mirror refused by the deletion limit; the target was not changed.") == .targetOutcome(label: "TARGET1", outcome: .failed, text: "ERROR: TARGET1 mirror refused by the deletion limit; the target was not changed."), "target refused line")
check(parser.parse("ERROR: TARGET1 mirror is incomplete: a target directory stands where the source has a file (see the WARNING above); remove that directory on the target and rerun.") == .targetOutcome(label: "TARGET1", outcome: .failed, text: "ERROR: TARGET1 mirror is incomplete: a target directory stands where the source has a file (see the WARNING above); remove that directory on the target and rerun."), "target incomplete line")
check(parser.parse("ERROR: TARGET1 mirror failed after 3 attempt(s); last rsync status was 12.") == .targetOutcome(label: "TARGET1", outcome: .failed, text: "ERROR: TARGET1 mirror failed after 3 attempt(s); last rsync status was 12."), "target failed line")
check(parser.parse("ERROR: Source volume is not mounted: /Volumes/AZ") == .error("Source volume is not mounted: /Volumes/AZ"), "plain error line")
check(parser.parse("ERROR: All attempted target mirrors failed (1 of 1).") == .summary(.failure, "ERROR: All attempted target mirrors failed (1 of 1)."), "failure summary")
check(parser.parse("PROGRESS: TARGET1 copied 0 of 0 planned file(s), 0 KB in 2s; 1 known unreadable source file(s) skipped (rsync status 23).") == .transferSummary(label: "TARGET1", text: "copied 0 of 0 planned file(s), 0 KB in 2s; 1 known unreadable source file(s) skipped (rsync status 23)."), "transfer summary line")
check(parser.parse("rsync(87818): error: /Volumes/X/34/a.mp4: open (2) in /Users/me: No such file or directory") == .rsyncError("rsync(87818): error: /Volumes/X/34/a.mp4: open (2) in /Users/me: No such file or directory"), "openrsync error line")
check(parser.parse("rsync error: some files/attrs were not transferred (see previous errors) (code 23) at main.c(1356) [sender=3.2.7]") == .rsyncError("rsync error: some files/attrs were not transferred (see previous errors) (code 23) at main.c(1356) [sender=3.2.7]"), "GNU rsync error line")
check(parser.parse(">f+++++++ AR/clip.mp4") == .itemized(">f+++++++ AR/clip.mp4"), "itemized copy line")
check(parser.parse("*deleting   AR/old.mp4") == .itemized("*deleting   AR/old.mp4"), "itemized deletion line")
check(parser.parse("\u{04}.d..t.... ./\r") == .itemized(".d..t.... ./"), "EOT and CR are stripped")
check(parser.parse("Drive Mirror finished at 2026-10-01 11:23:15") == .finished("2026-10-01 11:23:15"), "finished line")
check(parser.parse("") == .other(""), "empty line")

// Progress lines.
let progress = parser.parse("[ 42% | 17/40 | 3.4 GB/8.0 GB | ETA 3m 20s] >f+++++++ AR/some clip [final].mp4")
check(progress == .progress(TransferProgress(percent: 42, started: 17, planFiles: 40, doneSize: "3.4 GB", planSize: "8.0 GB", eta: "3m 20s", item: ">f+++++++ AR/some clip [final].mp4")), "progress line: \(progress)")
check(parser.parse("[100% | 40/40 | 8.0 GB/8.0 GB | ETA --] >f+++++++ last.mp4") == .progress(TransferProgress(percent: 100, started: 40, planFiles: 40, doneSize: "8.0 GB", planSize: "8.0 GB", eta: "--", item: ">f+++++++ last.mp4")), "progress line at 100%")
check(parser.parse("[not a progress line]") == .other("[not a progress line]"), "bracket line that is not progress")

// The complete sample run.
let sampleProblems = SampleRun.verify()
check(sampleProblems.isEmpty, "sample run: \(sampleProblems.joined(separator: "; "))")

// Overall fraction while running.
var model = ProgressModel(targetLabels: ["TARGET1", "TARGET2"])
check(model.overallFraction == 0, "idle fraction")
model.apply(.started("t"))
check(model.overallFraction > 0 && model.overallFraction < 0.1, "starting fraction is small: \(model.overallFraction)")
model.apply(.targetBegan(label: "TARGET1", path: "/Volumes/A/34"))
check(model.currentFraction == nil, "preflight is indeterminate")
model.apply(.plan(label: "TARGET1", files: 4, size: "1.0 GB", deletions: 0))
model.apply(.transferStarted(label: "TARGET1"))
check(model.currentFraction == 0, "transfer starts at 0")
model.apply(.progress(TransferProgress(percent: 50, started: 2, planFiles: 4, doneSize: "0.5 GB", planSize: "1.0 GB", eta: "10s", item: ">f x")))
check(model.currentFraction == 0.5, "fraction follows the percent")
check(model.overallFraction > 0.2 && model.overallFraction < 0.3, "overall fraction halfway through target 1 of 2: \(model.overallFraction)")
model.apply(.transferSummary(label: "TARGET1", text: "copied 4 of 4 planned file(s), 1.0 GB in 20s."))
model.apply(.targetOutcome(label: "TARGET1", outcome: .ok, text: "SUCCESS: TARGET1 mirror completed on attempt 1 of 3."))
check(model.finishedTargetCount == 1, "one target finished")
check(model.overallFraction == 0.5, "overall fraction after target 1 of 2: \(model.overallFraction)")
model.apply(.targetOutcome(label: "TARGET2", outcome: .notMounted, text: "INFO: TARGET2 is not mounted; skipping: /Volumes/B"))
model.apply(.finished("t"))
model.apply(.summary(.success, "SUCCESS: All 1 attempted target mirror(s) completed."))
model.complete(exitStatus: 0, stopped: false)
check(model.outcome == .success, "clean run is a success: \(String(describing: model.outcome))")
check(model.statusText == "Mirror completed", "status text for success")

// A failure and a stop.
var failed = ProgressModel(targetLabels: ["TARGET1"])
failed.apply(.started("t"))
failed.apply(.error("Source volume is not mounted: /Volumes/AZ"))
failed.complete(exitStatus: 1, stopped: false)
check(failed.outcome == .failure("Source volume is not mounted: /Volumes/AZ"), "failure carries the last error")
check(failed.target("TARGET1")?.outcome == .failed, "pending target is failed after a failing exit")
check(failed.overallFraction == 1, "fraction is full once done")
var stopped = ProgressModel(targetLabels: ["TARGET1"])
stopped.apply(.targetBegan(label: "TARGET1", path: "/Volumes/A/34"))
stopped.complete(exitStatus: 143, stopped: true)
check(stopped.outcome == .stopped, "stopped outcome")
check(stopped.statusText == "Stopped", "status text for stopped")

// Unknown labels are ignored, known ones tracked.
var single = ProgressModel(targetLabels: ["TARGET1"])
single.apply(.targetOutcome(label: "TARGET2", outcome: .notMounted, text: "INFO: TARGET2 is not mounted; skipping: /Volumes/(none)"))
check(single.targets.count == 1, "a label outside the configuration adds no target")

// Interleaved output of parallel jobs: "TARGETn| " marks whose line it is.
check(parser.parse("TARGET2| rsync: link failed") == .rsyncError("rsync: link failed"), "a prefixed rsync error still counts")
check(parser.parse("TARGET2| [ 50% | 2/4 | 1 MB/2 MB | ETA 3s] >f+++++++ a") == .progress(TransferProgress(percent: 50, started: 2, planFiles: 4, doneSize: "1 MB", planSize: "2 MB", eta: "3s", item: ">f+++++++ a", label: "TARGET2")), "a prefixed progress line keeps its target")

var pair = ProgressModel(targetLabels: ["TARGET1", "TARGET2"])
for line in ["--- Mirroring to TARGET1: /Volumes/A/34 ---",
             "--- Mirroring to TARGET2: /Volumes/B/34 ---",
             "INFO: TARGET1 plan: 4 file(s), 2 MB to copy; 0 deletion(s).",
             "INFO: TARGET2 plan: 4 file(s), 2 MB to copy; 0 deletion(s).",
             "INFO: TARGET1 real transfer started at 2026-12-16 10:00:00.",
             "INFO: TARGET2 real transfer started at 2026-12-16 10:00:00.",
             "TARGET1| [ 80% | 4/4 | 1.6 MB/2 MB | ETA 1s] >f+++++++ a",
             "TARGET2| [ 20% | 1/4 | 0.4 MB/2 MB | ETA 4s] >f+++++++ a"] {
    pair.apply(parser.parse(line))
}
check(abs(pair.overallFraction - 0.5) < 0.001, "overall is the mean of both copies: \(pair.overallFraction)")
check(pair.currentLabel == "TARGET1" && pair.currentFraction == 0.8, "the bar follows the copy furthest along")
pair.apply(parser.parse("SUCCESS: TARGET1 mirror completed on attempt 1 of 3."))
check(pair.currentLabel == "TARGET2" && pair.currentFraction == 0.2, "then the one still running")

// A copy with nothing to copy but deletions to apply has no percentage; it is copying, not scanning.
var deleting = ProgressModel(targetLabels: ["TARGET1", "TARGET2"])
for line in ["--- Mirroring to TARGET1: /Volumes/A/34 ---",
             "--- Mirroring to TARGET2: /Volumes/B/34 ---",
             "INFO: TARGET1 plan: 0 file(s), 0 MB to copy; 3 deletion(s).",
             "INFO: TARGET1 real transfer started at 2026-12-16 10:00:00."] {
    deleting.apply(parser.parse(line))
}
check(deleting.currentLabel == "TARGET1" && deleting.statusText == "TARGET1: copying", "a deleting copy is not called a preflight: \(deleting.statusText)")

// Configuration.
var config = RunConfiguration(sourceName: "AZ", targets: ["HDD 2tb"], subfolder: "34", dryRun: false, maxDelete: "1000", logDirectory: "/tmp/logs")
check(config.validationProblems().isEmpty, "valid single-target configuration: \(config.validationProblems())")
check(config.targetLabels == ["TARGET1"], "one label for one target")
check(config.environment()["TARGET2_VOLUME_NAME"] == "" && config.environment()["TARGET4_VOLUME_NAME"] == "", "unused slots are empty")
check(config.environment()["PARALLEL_TARGETS"] == "1", "parallel by default")
check(config.environment()["STARTUP_DELAY_SEC"] == "0" && config.environment()["PAUSE_AT_END"] == "0" && config.environment()["MIRROR_SELECTED"] == "1" && config.environment()["ASK_SOURCE"] == "0", "non-interactive environment")
check(config.environment()["DRYRUN"] == "0", "dry run off")
config.targets = ["HDD 2tb", "SSDport CH1", "C", "D"]
config.dryRun = true
config.parallel = false
check(config.targetLabels == ["TARGET1", "TARGET2", "TARGET3", "TARGET4"], "four labels")
check(config.environment()["TARGET4_VOLUME_NAME"] == "D" && config.environment()["DRYRUN"] == "1" && config.environment()["PARALLEL_TARGETS"] == "0", "fourth target, dry run and one-at-a-time passed through")
check(config.volumeName(forLabel: "TARGET3") == "C" && config.volumeName(forLabel: "TARGET5") == nil, "label to volume name")
config.targets = ["HDD 2tb", "HDD 2tb"]
check(config.validationProblems() == ["Targets must be different drives."], "duplicate targets: \(config.validationProblems())")
config.targets = ["HDD 2tb", "AZ"]
check(config.validationProblems() == ["The source cannot also be a target."], "source as target: \(config.validationProblems())")
config.targets = ["HDD 2tb", ""]
check(config.validationProblems() == ["Choose a drive for every target, or remove the empty one."], "empty added target: \(config.validationProblems())")
config.targets = ["HDD 2tb"]

check(RunConfiguration.storedTargets(list: nil, first: "A", second: "B") == ["A", "B"], "old two-target settings are kept")
check(RunConfiguration.storedTargets(list: nil, first: nil, second: nil) == [""], "a new user starts with one empty target")
check(RunConfiguration.storedTargets(list: ["A", "B", "C", "D", "E"], first: "Z", second: nil) == ["A", "B", "C", "D"], "the saved list wins, capped at four")
config.sourceName = ""
config.subfolder = "../x"
config.maxDelete = "lots"
check(config.validationProblems().count == 3, "three problems: \(config.validationProblems())")
check(RunConfiguration.subfolderProblem("34") == nil && RunConfiguration.subfolderProblem("a/b") == nil, "relative folders are fine")
check(RunConfiguration.subfolderProblem("/abs") != nil && RunConfiguration.subfolderProblem("a/../b") != nil && RunConfiguration.subfolderProblem("a/..") != nil && RunConfiguration.subfolderProblem("") != nil && RunConfiguration.subfolderProblem(".") != nil, "unsafe folders are refused")
// The same spellings the script and the helper accept and refuse (see test_mirror_external_drives.sh).
for plain in ["34", "a/b", "34/", "34//", "Projects/34", ".hidden", "a/.hidden", "...", "a b", "\u{FC}", "x..y", "..x", "e\u{301}", "a/\u{301}"] {
    check(RunConfiguration.subfolderProblem(plain) == nil, "\"\(plain)\" is a plain folder")
}
let unsafeFolders = [
    "", "/", "//", ".", "..", "/abs",                    // nothing, the drive, or outside it
    "./", "././", "./34", "34/.", "34/./nested", "a//b", "//34", "34//nested",  // "." and empty parts: "./" is the whole drive
    "../34", "34/..", "34/../x",                         // leaving the folder
    "a\tb", "a\nb", "34\n", "34\n\n", "34/\n", "\n34", "34\r", "a\r\nb", "a\u{1}b", "a\u{7F}b",  // control characters, also at the end
    // A "/" or "." followed by a combining mark is one Character in Swift, but still a "/" for the script:
    "./\u{301}", "/\u{301}x", "a//\u{301}", "a/./\u{301}b", "../\u{301}x", "\u{600}/.",
]
for folder in unsafeFolders {
    check(RunConfiguration.subfolderProblem(folder) != nil, "\(folder.debugDescription) is refused")
}
config.maxDelete = "none"
check(!config.validationProblems().contains("The deletion limit must be a whole number or \"none\"."), "\"none\" is an accepted deletion limit")

// Append mode (APPEND_FROM): the configuration, and the script lines that differ from a mirror's.
var appendConfig = RunConfiguration(sourceName: "", targets: ["AZ"], subfolder: "34", dryRun: false, maxDelete: "lots", logDirectory: "/tmp/logs", mode: .append, appendFrom: "/Users/me/Movies/new")
check(appendConfig.validationProblems().isEmpty, "append needs no source drive and ignores the deletion limit: \(appendConfig.validationProblems())")
check(appendConfig.environment()["APPEND_FROM"] == "/Users/me/Movies/new" && appendConfig.environment()["MAX_DELETE"] == "0", "append environment")
appendConfig.sourceName = "AZ"
check(appendConfig.validationProblems().isEmpty, "the remembered source drive may be the append target")
for folder in ["", "relative/path", "/", "//", "/a\nb"] {
    appendConfig.appendFrom = folder
    check(appendConfig.validationProblems().count == 1, "append folder \(folder.debugDescription) is refused")
}
check(config.environment()["APPEND_FROM"] == "", "a mirror clears APPEND_FROM")
let appendLines: [(String, MirrorEvent)] = [
    ("--- Appending to TARGET1: /Volumes/AZ/34 ---", .targetBegan(label: "TARGET1", path: "/Volumes/AZ/34")),
    ("SUCCESS: TARGET1 append completed on attempt 1 of 3.", .targetOutcome(label: "TARGET1", outcome: .ok, text: "SUCCESS: TARGET1 append completed on attempt 1 of 3.")),
    ("SUCCESS (with warnings): TARGET1 append completed on attempt 3 of 3; rsync status 23 means x.", .targetOutcome(label: "TARGET1", outcome: .partial, text: "SUCCESS (with warnings): TARGET1 append completed on attempt 3 of 3; rsync status 23 means x.")),
    ("ERROR: TARGET1 append failed after 3 attempt(s); last rsync status was 12.", .targetOutcome(label: "TARGET1", outcome: .failed, text: "ERROR: TARGET1 append failed after 3 attempt(s); last rsync status was 12.")),
    ("INFO: TARGET1 verification: all 5 source file(s) are on the target.", .verification(label: "TARGET1", matched: true, text: "verification: all 5 source file(s) are on the target.")),
    ("WARNING: TARGET1 verification: 1 of 5 source file(s) are not on the target, for example 'a'. See the rsync messages above.", .verification(label: "TARGET1", matched: false, text: "verification: 1 of 5 source file(s) are not on the target, for example 'a'. See the rsync messages above.")),
    ("ERROR: TARGET1 append refused: rename or move those paths, then append again; the target was not changed.", .targetOutcome(label: "TARGET1", outcome: .failed, text: "ERROR: TARGET1 append refused: rename or move those paths, then append again; the target was not changed.")),
    ("WARNING: Append completed with warnings: 1 succeeded (0 with skipped files), 1 failed.", .summary(.completedWithWarnings, "WARNING: Append completed with warnings: 1 succeeded (0 with skipped files), 1 failed.")),
    ("ERROR: All attempted target appends failed (1 of 1).", .summary(.failure, "ERROR: All attempted target appends failed (1 of 1).")),
]
for (line, event) in appendLines {
    check(parser.parse(line) == event, "append line \(line): \(parser.parse(line))")
}

// Version text.
check(AppInfo.versionString(info: ["CFBundleShortVersionString": "1.2.0", "CFBundleVersion": "14", "DriveMirrorGitCommit": "3fa9c2d"]) == "1.2.0 (14) · 3fa9c2d", "version string")
check(AppInfo.versionString(info: ["CFBundleShortVersionString": "1.2.0", "CFBundleVersion": "1.2.0"]) == "1.2.0", "version string without build")
check(AppInfo.versionString(info: nil) == "0.0.0", "version string without info")

// Plan review: a preview run (DRYRUN=1) shown before the real mirror.
func review(_ lines: [String], labels: [String] = ["TARGET1", "TARGET2"], exit status: Int32 = 0, stopped: Bool = false) -> PlanReview {
    var model = ProgressModel(targetLabels: labels)
    for line in lines { model.apply(parser.parse(line)) }
    model.complete(exitStatus: status, stopped: stopped)
    return PlanReview(model: model)
}
// Captured from the script (GNU rsync 3.2.7): TARGET1 over the limit, TARGET2 fine.
let refusedAndFine = review([
    "--- Mirroring to TARGET1: /Volumes/target1/34 ---",
    "INFO: TARGET1 scan found 2 target deletion(s) of real files.",
    "INFO: TARGET1 plan: 0 file(s), 0 KB to copy; 2 deletion(s).",
    "ERROR: TARGET1 would delete 2 item(s), more than MAX_DELETE=1.",
    "ERROR: TARGET1 mirror refused by the deletion limit; the target was not changed.",
    "--- Mirroring to TARGET2: /Volumes/target2/34 ---",
    "INFO: TARGET2 plan: 2 file(s), 1 KB to copy; 0 deletion(s).",
    "SUCCESS: TARGET2 mirror completed on attempt 1 of 3.",
    "WARNING: Mirror completed with warnings: 1 succeeded (0 with skipped files), 1 failed.",
])
check(refusedAndFine.items.map { $0.willMirror } == [false, true], "refused target will not be mirrored, the other will")
check(refusedAndFine.line(for: refusedAndFine.items[0]).hasPrefix("refused: more deletions than the deletion limit"), "refusal explained")
check(refusedAndFine.line(for: refusedAndFine.items[1]) == "2 file(s), 1 KB to copy, 0 deletion(s)", "plan line")
check(refusedAndFine.canProceed && refusedAndFine.totalDeletions == 0, "can proceed; refused target's deletions not counted")
let oneTarget = review([
    "WARNING: 1 source entr(y/ies) cannot be opened by macOS and will be SKIPPED by rsync:",
    "INFO: TARGET1 plan: 0 file(s), 0 KB to copy; 0 deletion(s).",
    "SUCCESS (with warnings): TARGET1 mirror completed on attempt 1 of 3; rsync status 23 means some source files could not be read and were skipped (see WARNING lines above).",
    "INFO: TARGET2 is not mounted; skipping: /Volumes/(none)",
])
check(oneTarget.items[1].problem == "not mounted; it will be skipped" && oneTarget.unreadableSourceCount == 1, "unmounted target and unreadable count")
check(oneTarget.nothingToChange && oneTarget.canProceed, "identical target: nothing to change, still confirmable")
let noSource = review(["ERROR: Source folder not found: /Volumes/x/34"], exit: 1)
check(!noSource.canProceed && noSource.failure == "Source folder not found: /Volumes/x/34", "preview failure blocks the mirror")
check(!review(["INFO: TARGET1 preflight scan; no target changes will be made."], stopped: true).canProceed, "stopped preview cannot proceed")

var appendModel = ProgressModel(targetLabels: ["TARGET1"])
appendModel.apply(parser.parse("INFO: TARGET1 plan: 3 file(s), 1.2 MB to copy; 0 deletion(s)."))
appendModel.apply(parser.parse("SUCCESS: TARGET1 append completed on attempt 1 of 3."))
appendModel.complete(exitStatus: 0, stopped: false)
let appendPlan = PlanReview(model: appendModel, isAppend: true)
check(appendPlan.canProceed && appendPlan.line(for: appendPlan.items[0]) == "3 missing file(s), 1.2 MB to copy", "append plan line: \(appendPlan.line(for: appendPlan.items[0]))")

var rootConfig = RunConfiguration(sourceName: "SSD", targets: ["T"], subfolder: "34//", dryRun: false, maxDelete: "1000", logDirectory: "/tmp/logs")
check(rootConfig.sourceRoot == "/Volumes/SSD/34", "source root drops trailing slashes")
rootConfig.subfolder = "a/b"
check(rootConfig.sourceRoot == "/Volumes/SSD/a/b", "source root keeps nested folders")
rootConfig.mode = .append
rootConfig.appendFrom = "/Users/me/new clips/"
check(rootConfig.sourceRoot == "/Users/me/new clips", "an append's source root is the folder appended from")

// Ghost rename: names and guards (pure), then real renames in a temporary folder.
let nfd = Array("cafe\u{301}.mp4".utf8), nfc = Array("caf\u{E9}.mp4".utf8)
check(nfd != nfc && GhostRename.sameName(nfd, nfc), "NFD and NFC spellings are the same name")
check(GhostRename.safeName(for: nfd) == nfc, "decomposed name → composed (NFC)")
check(GhostRename.safeName(for: nfc) == Array("cafe.mp4".utf8), "already composed → accents dropped")
check(GhostRename.safeName(for: Array("plain.mp4".utf8)) == nil, "plain ASCII name has no safer spelling")
check(GhostRename.safeName(for: [0x72, 0xE9, 0x2E, 0x74]) == Array("r_.t".utf8), "invalid UTF-8 byte → _")
check(GhostRename.relativePath("/Volumes/S/34/AR/x.mp4", root: "/Volumes/S/34") == "AR/x.mp4", "inside the source folder")
check(GhostRename.relativePath("/Volumes/S/34/x", root: "/Volumes/S/34/") == "x", "root with trailing slash")
for outside in ["/Volumes/S/345/x", "/Volumes/S/34", "/Volumes/T/34/x", "/Volumes/S/34/../x", "/Volumes/S/34//x", "/Volumes/S/34/./x"] {
    check(GhostRename.relativePath(outside, root: "/Volumes/S/34") == nil, "\(outside) is refused")
}
let ghostRoot = NSTemporaryDirectory() + "ghost-\(getpid())"
try? FileManager.default.removeItem(atPath: ghostRoot)
try! FileManager.default.createDirectory(atPath: ghostRoot + "/AR", withIntermediateDirectories: true)
func touch(_ rel: String) { FileManager.default.createFile(atPath: ghostRoot + "/" + rel, contents: Data("x".utf8)) }
touch("AR/cafe\u{301}.mp4")
if case .failure(let p) = GhostRename.plan(path: ghostRoot + "/AR/cafe\u{301}.mp4", sourceRoot: ghostRoot) {
    check(p == .notAGhost, "a file that opens is not renamed (got \(p))")
} else { check(false, "a file that opens must not get a plan") }
check(GhostRename.plan(path: "/Volumes/Else/34/x.mp4", sourceRoot: ghostRoot) == .failure(.outsideSource), "outside the source is refused")
check(GhostRename.plan(path: ghostRoot + "/AR/missing.mp4", sourceRoot: ghostRoot) == .failure(.notFound), "missing file is reported")
// Linux keeps both spellings as two files: the NFC lookup then matches two entries.
touch("AR/caf\u{E9}.mp4")
check(GhostRename.plan(path: ghostRoot + "/AR/caf\u{E9}.mp4", sourceRoot: ghostRoot) == .failure(.ambiguous(2)), "two spellings of one name are refused")
// perform() on a plan (the plan itself needs a real ghost, which only an exFAT drive produces).
let renamePlan = GhostRename.Plan(directory: ghostRoot + "/AR", oldName: Array("cafe\u{301}.mp4".utf8), newName: Array("cafe.mp4".utf8))
check(GhostRename.perform(renamePlan) == .success(true), "perform renames and the new name opens")
check(FileManager.default.fileExists(atPath: ghostRoot + "/AR/cafe.mp4"), "renamed file exists")
check(GhostRename.perform(renamePlan) == .failure(.notFound), "a second perform finds nothing to rename")
touch("AR/x\u{301}.mp4"); touch("AR/x\u{E9}.mp4")
let clash = GhostRename.Plan(directory: ghostRoot + "/AR", oldName: Array("x\u{301}.mp4".utf8), newName: Array("x\u{E9}.mp4".utf8))
if case .failure(.nameTaken) = GhostRename.perform(clash) {} else { check(false, "perform refuses a taken name") }
try? FileManager.default.removeItem(atPath: ghostRoot)

if failures == 0 {
    print("All core checks passed.")
    exit(0)
} else {
    print("\(failures) core check(s) failed.")
    exit(1)
}
