import Foundation

/// One line of script output. With STD_EVENTS=1 the script prints
/// machine-readable lines "@@KIND<TAB>field<TAB>field…"; everything else is
/// ordinary text (plan, warnings, errors) and is shown as-is.
enum StdEvent: Equatable {
    case start(version: String, width: Int, height: Int, fps: Int, encoder: String,
               dryRun: Bool, keepOriginals: Bool, logDir: String, source: String)
    case scan(index: Int, total: Int, path: String)
    case plan(total: Int, convert: Int, skip: Int, broken: Int,
              mediaSeconds: Int, bytes: Int64, estimateSeconds: Int, predictedBytes: Int64)
    case broken(path: String)
    /// Preview only: a video at one or more size percentiles, with its estimated output size.
    case example(percentiles: [Int], sourceBytes: Int64, estimatedBytes: Int64, lowBytes: Int64, highBytes: Int64,
                 method: String, durationSeconds: Int, info: String, path: String)
    case file(index: Int, count: Int, durationSeconds: Int, bytes: Int64, info: String, path: String)
    /// `index` is the FILE index the line belongs to (0: older script, one video at a time).
    case progress(index: Int, percent: Double, position: Int, duration: Int, speed: Double,
                  overallPercent: Double, overallETA: Int, fileETA: Int)
    case result(index: Int, status: String, sourceBytes: Int64, outputBytes: Int64,
                elapsed: Int, speed: Double, originalDeleted: String, path: String, reason: String,
                code: String)
    case summary(converted: Int, failed: Int, skipped: Int, broken: Int,
                 bytesIn: Int64, bytesOut: Int64, elapsed: Int, log: String, csv: String, errorLog: String)
    case done(kind: String, log: String, csv: String)
    case text(String)
}

enum EventParser {
    static func parse(_ rawLine: String) -> StdEvent {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        guard line.hasPrefix("@@") else { return .text(clean(line)) }
        let f = line.dropFirst(2).split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        func s(_ i: Int) -> String { return i < f.count ? f[i] : "" }
        func n(_ i: Int) -> Int { return Int(s(i)) ?? Int(Double(s(i)) ?? 0) }
        func big(_ i: Int) -> Int64 { return Int64(s(i)) ?? 0 }
        func d(_ i: Int) -> Double { return Double(s(i)) ?? 0 }

        switch s(0) {
        case "START":
            return .start(version: s(1), width: n(2), height: n(3), fps: n(4), encoder: s(5),
                          dryRun: s(6) == "1", keepOriginals: s(7) == "1", logDir: s(8), source: s(9))
        case "SCAN":
            return .scan(index: n(1), total: n(2), path: s(3))
        case "PLAN":
            return .plan(total: n(1), convert: n(2), skip: n(3), broken: n(4),
                         mediaSeconds: n(5), bytes: big(6), estimateSeconds: n(7), predictedBytes: big(8))
        case "BROKEN":
            return .broken(path: s(1))
        case "EXAMPLE":
            return .example(percentiles: s(1).split(separator: ",").compactMap { Int($0) }, sourceBytes: big(2),
                            estimatedBytes: big(3), lowBytes: big(4), highBytes: big(5), method: s(6),
                            durationSeconds: n(7), info: s(8), path: s(9))
        case "FILE":
            return .file(index: n(1), count: n(2), durationSeconds: n(3), bytes: big(4), info: s(5), path: s(6))
        case "PROG":
            return .progress(index: n(8), percent: d(1), position: n(2), duration: n(3), speed: d(4),
                             overallPercent: d(5), overallETA: n(6), fileETA: n(7))
        case "RESULT":
            return .result(index: n(1), status: s(2), sourceBytes: big(3), outputBytes: big(4),
                           elapsed: n(5), speed: d(6), originalDeleted: s(7), path: s(8), reason: s(9),
                           code: s(10))
        case "SUMMARY":
            return .summary(converted: n(1), failed: n(2), skipped: n(3), broken: n(4),
                            bytesIn: big(5), bytesOut: big(6), elapsed: n(7), log: s(8), csv: s(9), errorLog: s(10))
        case "DONE":
            return .done(kind: s(1), log: s(2), csv: s(3))
        default:
            return .text(clean(line))
        }
    }

    /// Removes ANSI colour codes and carriage-return redraws.
    static func clean(_ text: String) -> String {
        var out = ""
        var it = text.makeIterator()
        while let c = it.next() {
            if c == "\u{1B}" {
                // skip "ESC [ … letter"
                if let next = it.next(), next == "[" {
                    while let k = it.next() { if k.isLetter { break } }
                }
                continue
            }
            if c == "\r" { out = ""; continue }
            out.append(c)
        }
        return out
    }
}

enum Format {
    /// "02:41", "1:02:41" or "3d 04:12:00".
    static func duration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60, x = s % 60
        if d > 0 { return String(format: "%dd %02d:%02d:%02d", d, h, m, x) }
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, x) }
        return String(format: "%02d:%02d", m, x)
    }

    /// "331 MB", "1.4 GB" (binary units, like the script's logs).
    static func bytes(_ value: Int64) -> String {
        var v = Double(max(0, value))
        let units = ["B", "KB", "MB", "GB", "TB"]
        var i = 0
        while v >= 1024 && i < units.count - 1 { v /= 1024; i += 1 }
        return i == 0 ? "\(Int(v)) B" : String(format: "%.1f", v) + " " + units[i]
    }
}
