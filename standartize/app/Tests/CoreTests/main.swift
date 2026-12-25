// Core tests: event parsing, run state and settings → script arguments.
// Plain Foundation, so they run on Linux (CI) and macOS:
//   swiftc -o /tmp/core-tests standartize/app/Sources/Core/*.swift standartize/app/Tests/CoreTests/main.swift && /tmp/core-tests
import Foundation

var failures = 0
var passes = 0
func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
    if condition() { passes += 1 } else { failures += 1; print("FAIL: \(name)") }
}

// MARK: parser
let t = "\t"
expect(EventParser.parse("@@SCAN\(t)3\(t)10\(t)a/b c.mp4") == .scan(index: 3, total: 10, path: "a/b c.mp4"), "SCAN")
expect(EventParser.parse("@@PLAN\(t)10\(t)7\(t)2\(t)1\(t)3600\(t)123456789\(t)400\(t)98765432")
       == .plan(total: 10, convert: 7, skip: 2, broken: 1, mediaSeconds: 3600, bytes: 123456789, estimateSeconds: 400,
                predictedBytes: 98765432), "PLAN with forecast")
expect(EventParser.parse("@@PLAN\(t)10\(t)7\(t)2\(t)1\(t)3600\(t)123456789\(t)400")
       == .plan(total: 10, convert: 7, skip: 2, broken: 1, mediaSeconds: 3600, bytes: 123456789, estimateSeconds: 400,
                predictedBytes: 0), "PLAN of an older script: no forecast")
expect(EventParser.parse("@@PROG\(t)48.20\(t)709\(t)1471\(t)9.00\(t)1.800\(t)338000\(t)84")
       == .progress(index: 0, percent: 48.2, position: 709, duration: 1471, speed: 9.0, overallPercent: 1.8, overallETA: 338000, fileETA: 84), "PROG of an older script: index 0")
expect(EventParser.parse("@@PROG\(t)48.20\(t)709\(t)1471\(t)9.00\(t)1.800\(t)338000\(t)84\(t)7")
       == .progress(index: 7, percent: 48.2, position: 709, duration: 1471, speed: 9.0, overallPercent: 1.8, overallETA: 338000, fileETA: 84), "PROG with file index")
expect(EventParser.parse("@@RESULT\(t)2\(t)FAILED_VALIDATION\(t)500\(t)0\(t)3\(t)1.5\(t)no\(t)x.mp4\(t)duration mismatch\(t)duration")
       == .result(index: 2, status: "FAILED_VALIDATION", sourceBytes: 500, outputBytes: 0, elapsed: 3, speed: 1.5,
                  originalDeleted: "no", path: "x.mp4", reason: "duration mismatch", code: "duration"), "RESULT with reason and code")
expect(EventParser.parse("@@RESULT\(t)1\(t)CONVERTED\(t)500\(t)600\(t)3\(t)1.5\(t)yes\(t)x.mp4\(t)")
       == .result(index: 1, status: "CONVERTED", sourceBytes: 500, outputBytes: 600, elapsed: 3, speed: 1.5,
                  originalDeleted: "yes", path: "x.mp4", reason: "", code: ""), "RESULT empty reason, no code (older script)")
expect(EventParser.parse("@@DONE\(t)dryrun\(t)/l/a.log\(t)/l/a.csv") == .done(kind: "dryrun", log: "/l/a.log", csv: "/l/a.csv"), "DONE")
expect(EventParser.parse("\u{1B}[33mUnreadable files\u{1B}[0m") == .text("Unreadable files"), "ANSI stripped")
expect(EventParser.parse("  Plan line\r") == .text("  Plan line"), "CR stripped")
expect(EventParser.parse("@@UNKNOWN\(t)x") == .text("@@UNKNOWN\tx"), "unknown event is text")
expect(EventParser.parse("@@PROG\(t)bad") == .progress(index: 0, percent: 0, position: 0, duration: 0, speed: 0,
                                                        overallPercent: 0, overallETA: 0, fileETA: 0), "malformed numbers → 0")

// MARK: run state
var s = RunState()
s.apply(EventParser.parse("@@START\(t)v1.3\(t)1920\(t)1080\(t)60\(t)vt\(t)0\(t)0\(t)/l\(t)/v"))
expect(s.phase == .scanning && s.target == "1920×1080 · 60 fps", "START → scanning")
s.apply(.plan(total: 3, convert: 2, skip: 1, broken: 0, mediaSeconds: 100, bytes: 1000, estimateSeconds: 11, predictedBytes: 900))
expect(s.phase == .converting && s.plan?.convert == 2, "PLAN → converting")
s.apply(.file(index: 1, count: 2, durationSeconds: 50, bytes: 400, info: "h264/aac,1280x720,30.000", path: "a.mov"))
s.apply(.progress(index: 0, percent: 50, position: 25, duration: 50, speed: 5, overallPercent: 25, overallETA: 15, fileETA: 5))
expect(s.active.first?.percent == 50 && s.overallPercent == 25 && s.overallETA == 15, "PROG updates file and overall")
s.apply(.result(index: 1, status: "CONVERTED", sourceBytes: 400, outputBytes: 500, elapsed: 10, speed: 5,
                originalDeleted: "yes", path: "a.mp4", reason: "", code: ""))
s.apply(.result(index: 2, status: "FAILED_ENCODE", sourceBytes: 600, outputBytes: 0, elapsed: 1, speed: 0,
                originalDeleted: "no", path: "b.mkv", reason: "boom", code: ""))
expect(s.converted == 1 && s.failed == 1 && s.bytesIn == 400 && s.results.first?.path == "b.mkv", "RESULT counters, newest first")
expect(s.grewFiles == 1 && s.savedBytes == -100 && s.results.last?.grew == true, "a bigger output is counted as grown")
expect(s.failureCounts == ["encode": 1] && s.failedPaths == ["b.mkv"], "missing code falls back to the status")
s.apply(.done(kind: "complete", log: "/l/x.log", csv: "/l/x.csv"))
s.finish(exitStatus: 1, stopRequested: false)
expect(s.outcome == .completedWithFailures(1) && s.phase == .finished && s.csvPath == "/l/x.csv", "complete with failures")

// MARK: several videos at once
var par = RunState()
par.apply(.plan(total: 3, convert: 3, skip: 0, broken: 0, mediaSeconds: 30, bytes: 30, estimateSeconds: 3, predictedBytes: 30))
for i in 1...2 { par.apply(.file(index: i, count: 3, durationSeconds: 10, bytes: 10, info: "i", path: "p\(i)")) }
par.apply(.progress(index: 1, percent: 30, position: 3, duration: 10, speed: 2, overallPercent: 20, overallETA: 9, fileETA: 4))
par.apply(.progress(index: 2, percent: 60, position: 6, duration: 10, speed: 4, overallPercent: 30, overallETA: 8, fileETA: 1))
par.apply(.progress(index: 9, percent: 99, position: 9, duration: 10, speed: 4, overallPercent: 30, overallETA: 8, fileETA: 1))
expect(par.active.map { $0.percent } == [30, 60] && par.overallPercent == 30, "PROG goes to the video it names")
par.apply(.result(index: 1, status: "CONVERTED", sourceBytes: 10, outputBytes: 5, elapsed: 1, speed: 1,
                  originalDeleted: "yes", path: "p1", reason: "", code: ""))
expect(par.active.map { $0.path } == ["p2"] && par.converted == 1, "a finished video leaves the active list, the other stays")
par.finish(exitStatus: 130, stopRequested: true)
expect(par.active.isEmpty, "nothing active after the run")

// MARK: failure groups
var groups = RunState()
for (i, c) in ["duration", "encode", "duration", "nospace", "weird"].enumerated() {
    groups.apply(.result(index: i, status: "FAILED_VALIDATION", sourceBytes: 1, outputBytes: 0, elapsed: 1, speed: 1,
                         originalDeleted: "no", path: "f\(i).mp4", reason: "r", code: c))
}
expect(groups.failureGroups.map { $0.code } == ["duration", "encode", "nospace", "other"], "groups in display order, unknown → other")
expect(groups.failureSummary == "2 length mismatch, 1 encode error, 1 not enough space, 1 other", "failure summary text")
expect(groups.failedPaths.count == 5, "every failed path kept")
for c in FailureKind.order { expect(!FailureKind.hint(c).isEmpty && FailureKind.label(c) != "" , "hint and label for \(c)") }

expect(groups.retryListText == "f0.mp4\nf1.mp4\nf2.mp4\nf3.mp4\nf4.mp4\n", "retry list holds every failed path")
var dryGroups = groups; dryGroups.dryRun = true
expect(dryGroups.retryListText == nil, "no retry list after a preview")
expect(RunState().retryListText == nil, "no retry list without failures")
var only = JobSettings(); only.source = "/v"; only.logDir = "/l"
expect(only.arguments(scriptPath: "/s.sh", dryRun: false, onlyList: "/l/retry.txt")
       == ["/s.sh", "--yes", "--encoder", "vt", "--only-list", "/l/retry.txt", "/v", "/l"], "arguments with --only-list")

var stopped = RunState()
stopped.apply(.text("something"))
stopped.finish(exitStatus: 130, stopRequested: true)
expect(stopped.outcome == .stopped, "stop → stopped")

var preview = RunState()
preview.dryRun = true
preview.apply(.plan(total: 1, convert: 1, skip: 0, broken: 0, mediaSeconds: 5, bytes: 5, estimateSeconds: 1, predictedBytes: 4))
expect(preview.phase != .converting, "dry run never enters converting")
preview.apply(.start(version: "v", width: 1280, height: 720, fps: 30, encoder: "vt", dryRun: true, keepOriginals: false, logDir: "/l", source: "/v"))
expect(preview.isEstimating, "preview with a plan → estimating examples")
preview.apply(EventParser.parse("@@EXAMPLE\(t)90,95,99\(t)1000\(t)430\(t)300\(t)600\(t)sample\(t)60\(t)h264/aac,1920x1080,30.000\(t)sub dir/a.mkv"))
preview.apply(EventParser.parse("@@EXAMPLE\(t)50\(t)100\(t)112\(t)112\(t)112\(t)whole\(t)6\(t)i\(t)b.mkv"))
expect(preview.examples.map { $0.label } == ["p90 · p95 · p99", "p50"] && preview.examples[0].path == "sub dir/a.mkv", "EXAMPLE rows")
expect(preview.examples.map { $0.change } == ["−57 %", "+12 %"] && preview.examples[1].grows, "EXAMPLE change")
expect(preview.examples[0].basis == "300 B – 600 B", "EXAMPLE range")
preview.apply(.done(kind: "dryrun", log: "", csv: "/c"))
preview.finish(exitStatus: 0, stopRequested: false)
expect(preview.outcome == .preview && !preview.isEstimating, "dry run → preview")

var broken = RunState()
broken.apply(.text("Invalid setting: fps 29.97 (whole number 1-120)"))
broken.finish(exitStatus: 2, stopRequested: false)
expect(broken.outcome == .failed("Invalid setting: fps 29.97 (whole number 1-120) (exit status 2)"), "startup error surfaces last line")

var nothing = RunState()
nothing.apply(.done(kind: "nothing", log: "/l", csv: "/c"))
nothing.finish(exitStatus: 0, stopRequested: false)
expect(nothing.outcome == .nothingToDo, "nothing to convert → nothingToDo")

// MARK: settings
var j = JobSettings()
j.source = "/Volumes/SSD/videos"; j.logDir = "/logs"
j.resolution = .p1080; j.fps = 60; j.resetBitrates()
expect(j.minBitrateK == 3750 && j.maxBitrateK == 12000, "1080p60 bitrate range = 1.5 × 1080p30")
j.originals = .keep
let args = j.arguments(scriptPath: "/app/s.sh", dryRun: true)
expect(j.environment()["STD_NO_GROW"] == "0", "STD_NO_GROW off by default")
j.noGrow = true
expect(j.environment()["STD_NO_GROW"] == "1", "STD_NO_GROW on")
expect(args == ["/app/s.sh", "--yes", "--encoder", "vt", "--dry-run", "--keep-originals", "/Volumes/SSD/videos", "/logs"], "arguments")
let env = j.environment()
expect(env["STD_WIDTH"] == "1920" && env["STD_HEIGHT"] == "1080" && env["STD_FPS"] == "60" && env["STD_EVENTS"] == "1"
       && env["STD_AUDIO_BITRATE"] == "160k", "environment")
expect(j.tag == "1080p60", "tag")
expect(env["STD_JOBS"] == "2", "two videos at a time by default")
j.parallelJobs = 4
expect(j.environment()["STD_JOBS"] == "4", "STD_JOBS follows the setting")
expect(j.validationProblems(fileExists: { _ in true }).isEmpty, "valid settings")
var bad = JobSettings()
expect(bad.validationProblems(fileExists: { _ in false }).count == 2, "missing source and logs")
bad.source = "/"; bad.logDir = "/l"
expect(bad.validationProblems(fileExists: { _ in true }).count == 1, "refuses whole disk")
expect(Resolution.p480.width == 854 && Resolution.p2160.height == 2160, "resolution sizes")

// MARK: format
expect(Format.duration(65) == "01:05" && Format.duration(3725) == "1:02:05" && Format.duration(90061) == "1d 01:01:01", "duration")
expect(Format.bytes(512) == "512 B" && Format.bytes(1536) == "1.5 KB", "bytes")

print("Core tests: \(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
