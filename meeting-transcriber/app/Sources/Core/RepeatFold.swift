import Foundation

/// Repeated copies shown once (1.23.0), as mt.py's fold_repeats folds them in the text files: the lines of one voice
/// (`speaker`) with the same words and the sign `repeated` or `repeated-short` (mark_doubt), each at most 600 s
/// (REPEAT_S) after the copy before it, fold into the first; a run of one line folds nothing. Display only: the lines
/// stay in the RunState, in transcript.json and in Copy.
enum RepeatFold {
    static let signs: Set<String> = ["repeated", "repeated-short"]
    static let seconds = 600.0

    /// {index of a run's first copy: indices of its later copies, in time order}.
    static func runs(_ lines: [TranscriptLine]) -> [Int: [Int]] {
        let marked = lines.indices.filter { lines[$0].note == nil && !signs.isDisjoint(with: lines[$0].doubt) }
            .sorted { (lines[$0].t, $0) < (lines[$1].t, $1) }
        var runs: [[Int]] = []
        var open: [String: Int] = [:]                    // the voice and words → their latest run
        for i in marked {
            let key = (lines[i].speaker ?? "") + "\u{0}" + words(lines[i].text)
            if let r = open[key], let last = runs[r].last, lines[i].t - lines[last].t <= seconds {
                runs[r].append(i)
            } else {
                open[key] = runs.count
                runs.append([i])
            }
        }
        var folded: [Int: [Int]] = [:]
        for run in runs where run.count > 1 { folded[run[0]] = Array(run.dropFirst()) }
        return folded
    }

    /// outro_key: NFKC, case folded, every run of characters other than letters, numbers and "_" one space, trimmed.
    /// Foundation's case folding stands in for Python's str.casefold; the sign already says which lines repeat, so a
    /// difference could only keep two copies apart (Unicode's special foldings, such as "ß" against "ss").
    static func words(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var gap = false
        for s in text.precomposedStringWithCompatibilityMapping.folding(options: .caseInsensitive, locale: nil).unicodeScalars {
            if isWord(s) {
                if gap && !out.isEmpty { out.append(" ") }
                out.append(s)
                gap = false
            } else {
                gap = true
            }
        }
        return String(out)
    }

    /// Python's \w: a letter (Lu, Ll, Lt, Lm, Lo), a number (Nd, Nl, No) or "_".
    private static func isWord(_ s: Unicode.Scalar) -> Bool {
        if s == "_" { return true }
        switch s.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }
}
