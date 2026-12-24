import Foundation

// mark_doubt (mt.py) as a phone can work it out: the signs found in a line's text, its times and its neighbours. The
// speech detector's signs (no-speech, quiet), lang-island and past-audio need what only the Mac has; a line that has
// them (loaded from the Mac's transcript.json) keeps them as they are. The test vectors are shared/core_vectors.json
// "doubt", "doubt_note", made_up "looped" and "letters", and the constants there. The same as Android's Doubt.kt.

public enum Doubt {
    /// mt.py DOUBT_WEIGHTS: each sign and its weight, in the order a line lists signs of one weight.
    public static let weights: [(sign: String, weight: Int)] = [
        ("no-speech", 3), ("loop", 2), ("fast", 2), ("copy", 2), ("repeated", 2), ("quiet", 1), ("no-speech-audible", 1),
        ("quick", 1), ("copy-short", 1), ("repeated-short", 1), ("lang-island", 1), ("past-audio", 1),
    ]

    /// mt.py DOUBT_STRENGTH: signs weighing this much or more make a line doubtful.
    public static let strength = 3

    /// mt.py DOUBT_MARK: how the mark in a transcript file begins, `[doubtful: signs] ` or `[doubtful] `.
    public static let mark = "[doubtful"

    /// mt.py FAST_LPS and QUICK_LPS: letters a second (`letters`) over which a line is fast or quick.
    public static let fastLps = 30.0
    public static let quickLps = 20.0

    /// mt.py SPEED_MIN_S: a shorter line has no speed (its times are too coarse).
    public static let speedMinS = 0.3

    /// mt.py COPY_S: a copy of the line before it comes at most this many seconds after it.
    public static let copyS = 10.0

    /// mt.py REPEAT_S and REPEAT_TIMES: the same words this many times within this many seconds are repeated.
    public static let repeatS = 600.0
    public static let repeatTimes = 3

    /// The signs the phone works out; any other sign on a line is kept as it is.
    public static let textSigns: Set<String> = ["loop", "fast", "quick", "copy", "copy-short", "repeated", "repeated-short"]

    static let weight: [String: Int] = Dictionary(uniqueKeysWithValues: weights.map { ($0.sign, $0.weight) })
    static let order: [String: Int] = Dictionary(uniqueKeysWithValues: weights.enumerated().map { ($0.element.sign, $0.offset) })

    /// The signs strongest first, then in `weights`' order; a sign this version does not know comes last, in the order
    /// given.
    public static func sorted(_ signs: [String]) -> [String] {
        var seen = Set<String>()
        let unique = signs.filter { seen.insert($0).inserted }
        return unique.enumerated().sorted { a, b in
            let (wa, wb) = (weight[a.element] ?? 0, weight[b.element] ?? 0)
            if wa != wb { return wa > wb }
            let (oa, ob) = (order[a.element] ?? weights.count, order[b.element] ?? weights.count)
            return oa != ob ? oa < ob : a.offset < b.offset
        }.map(\.element)
    }

    /// Whether the signs weigh `strength` or more.
    public static func isDoubtful(_ signs: [String]) -> Bool {
        Set(signs).reduce(0) { $0 + (weight[$1] ?? 0) } >= strength
    }

    /// _letters (mt.py): the letters of a text, for its speed. A letter is what Python's str.isalpha takes (Unicode
    /// categories Lu, Ll, Lt, Lm, Lo); Han, kana and Hangul (U+3040-30FF, U+3400-9FFF, U+AC00-D7AF) count 2.5.
    public static func letters(_ text: String) -> Double {
        var n = 0.0
        for s in text.unicodeScalars {
            switch s.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
                switch s.value {
                case 0x3040...0x30FF, 0x3400...0x9FFF, 0xAC00...0xD7AF: n += 2.5
                default: n += 1
                }
            default:
                break
            }
        }
        return n
    }

    /// _looped (mt.py): one word 4 times, or a phrase of 2 to loopWords words 3 times, back to back, or a loop
    /// `MadeUpRules.cutLoops` already cut (loopKeep copies of one word before its "…"). Words are split and compared as
    /// cutLoops compares them (`MadeUpRules.wordKey`); a word without a letter or digit, other than "…", is passed over.
    public static func looped(_ text: String, rules: MadeUpRules) -> Bool {
        var keys: [[Unicode.Scalar]?] = []                   // nil: the "…" that ends a cut loop
        for word in MadeUpRules.words(text) {
            let key = MadeUpRules.wordKey(word)
            if !key.isEmpty {
                keys.append(key)
            } else if word.unicodeScalars.elementsEqual("…".unicodeScalars) {
                keys.append(nil)
            }
        }
        let k = rules.constants
        for n in stride(from: 1, through: k.loopWords, by: 1) where keys.count >= n {
            let times = n == 1 ? 4 : 3
            for s in 0...(keys.count - n) {
                let unit = keys[s..<s + n]
                if unit.contains(where: { $0 == nil }) { continue }
                var c = 1
                while s + (c + 1) * n <= keys.count, keys[s + c * n..<s + (c + 1) * n].elementsEqual(unit) { c += 1 }
                if c >= times || (n == 1 && c >= k.loopKeep && s + c < keys.count && keys[s + c] == nil) { return true }
            }
        }
        return false
    }

    /// mark_doubt (mt.py) of one track's lines, without its audio: the lines again, each spoken line that is not made
    /// up and has a time with its `textSigns` worked out again (other signs kept), `doubt` strongest first and
    /// `doubtful` when they weigh `strength` or more. Taken in time order (ties in their order): loop (`looped`); fast
    /// and quick (`letters` a second, for a line of `speedMinS` or more); copy (the same words, outro_key, 2 or more,
    /// as the line before it, at most `copyS` later; copy-short: fewer than 3 different words); repeated (the same
    /// words, 3 or more, `repeatTimes` times within `repeatS`: every copy in such a run; repeated-short: fewer than 3
    /// different words). Texts are compared code point for code point, as Python compares them.
    public static func mark(_ lines: [TranscriptLine], rules: MadeUpRules) -> [TranscriptLine] {
        let spoken = lines.indices
            .filter { lines[$0].isSpeech && (lines[$0].madeUp ?? "").isEmpty && lines[$0].t != nil }
            .sorted { a, b in lines[a].t! < lines[b].t! || (lines[a].t! == lines[b].t! && a < b) }
        var signs: [Int: [String]] = [:]
        var keys: [Int: [Unicode.Scalar]] = [:]
        var words: [Int: [[Unicode.Scalar]]] = [:]
        for i in spoken {
            let line = lines[i]
            let text = line.text!
            let t = line.t!
            var own = line.doubt.filter { !textSigns.contains($0) }
            if looped(text, rules: rules) { own.append("loop") }
            let end = line.end.flatMap { $0 != 0 ? $0 : nil } ?? t
            let seconds = end - t
            let speed = seconds >= speedMinS ? letters(text) / seconds : 0
            if speed > fastLps {
                own.append("fast")
            } else if speed > quickLps {
                own.append("quick")
            }
            signs[i] = own
            let key = rules.outroScalars(text)
            keys[i] = key
            words[i] = key.split(separator: " " as Unicode.Scalar).map(Array.init)
        }
        for k in spoken.indices.dropFirst() {
            let before = spoken[k - 1]
            let i = spoken[k]
            let w = words[i]!
            if w.count >= 2, keys[i]! == keys[before]!, lines[i].t! - lines[before].t! <= copyS {
                signs[i]!.append(Set(w).count >= 3 ? "copy" : "copy-short")
            }
        }
        var runs: [[Unicode.Scalar]: [Int]] = [:]
        for i in spoken {
            let w = words[i]!
            if w.count < 3 { continue }
            let key = keys[i]!
            let run = (runs[key] ?? []).filter { lines[i].t! - lines[$0].t! <= repeatS } + [i]
            runs[key] = run
            if run.count >= repeatTimes {
                let sign = Set(w).count >= 3 ? "repeated" : "repeated-short"
                for j in run where !signs[j]!.contains(sign) { signs[j]!.append(sign) }
            }
        }
        var out = lines
        for i in spoken {
            let got = sorted(signs[i]!)
            out[i].doubt = got
            out[i].doubtful = isDoubtful(got)
        }
        return out
    }
}
