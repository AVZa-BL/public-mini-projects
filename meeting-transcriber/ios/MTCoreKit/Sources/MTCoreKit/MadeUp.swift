import Foundation

// The made-up line filter of mt.py (mt.py:3784-3998): what Whisper writes on noise (subtitle credits, a video's
// outros) is marked and left out. The patterns and constants come from shared/made_up.json, generated from mt.py;
// the logic is ported here: _made_up_kind (mt.py:3800-3817), _sentences (3820-3830), _sentence_kinds (3833-3840),
// _stretched (3843-3852), _overhangs (3855-3858), _failed (3861-3867), made_up (3870-3896), _trim_credits
// (3899-3917), screen_made_up (3920-3941), outro_key and is_outro (3948-3956), drop_repeated_outros (3962-3970),
// mark_repeated_outros (3973-3998), and the final pass of transcribe_lines (2261-2264, 2297-2301). Added in 1.16.0:
// _has_word (mt.py:4245-4248), _no_duration (4251-4254) and _cut_loops (4257-4282).
//
// Matching follows made_up.json's "flags": the text matched is the match key (NFKC, runs of white space made one
// space, ends trimmed, U+0130 and U+0131 read as "i", U+00DF and U+1E9E as U+E000), and every pattern of "lists" is
// compiled case-insensitive with NSRegularExpression (ICU). The patterns carry Python's \w, \W and \b written out
// (tools/export_shared.py), because ICU counts combining marks and joiners as word characters. The sentence split, the
// word and space classes and the outro key are Python's, ported by hand, because ICU's \s and \w differ from Python's.

public enum MadeUpKind: String, Sendable, CaseIterable, Codable {
    case always, media, doubtful, meeting, short
}

/// "recording": the phone's own audio.wav (a video's outro is dropped by its text); "media": an imported file.
public enum ScreenContext: String, Sendable, Codable {
    case recording, media
}

/// made_up.json "constants".
public struct MadeUpConstants: Sendable, Equatable, Decodable {
    public let overhangS: Double
    public let stretchedMinS: Double
    public let stretchedFactor: Double
    public let lettersPerS: Double
    public let widePerS: Double
    public let wideChars: String
    public let failedLogprob: Double
    public let failedCompression: Double
    public let repeatTimes: Int
    public let lowConf: Double
    public let noDurationS: Double
    public let loopTimes: Int
    public let loopKeep: Int
    public let loopWords: Int

    enum CodingKeys: String, CodingKey {
        case overhangS = "overhang_s", stretchedMinS = "stretched_min_s", stretchedFactor = "stretched_factor"
        case lettersPerS = "letters_per_s", widePerS = "wide_per_s", wideChars = "wide_chars"
        case failedLogprob = "failed_logprob", failedCompression = "failed_compression"
        case repeatTimes = "repeat_times", lowConf = "low_conf"
        case noDurationS = "no_duration_s", loopTimes = "loop_times", loopKeep = "loop_keep", loopWords = "loop_words"
    }
}

/// A compiled pattern. NSRegularExpression is immutable and safe to use from several threads (Apple's documentation
/// of the class), so one instance is shared.
final class MadeUpPattern: @unchecked Sendable {
    let regex: NSRegularExpression

    init(_ pattern: String, caseInsensitive: Bool) throws {
        regex = try NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    }

    /// Python's pattern.match(text): a match that starts at the start of the text.
    func matchesAtStart(_ text: String) -> Bool {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, options: [.anchored], range: range) != nil
    }
}

/// shared/made_up.json, compiled, and the filter's rules.
public struct MadeUpRules: Sendable {
    /// mt.py:3959 REPEATED: the made_up value of an outro that came `repeatTimes` times.
    public static let repeatedOutro = "an outro said again and again"

    public let digest: String
    public let constants: MadeUpConstants
    let caption: MadeUpPattern
    let lists: [MadeUpKind: [MadeUpPattern]]

    public enum Problem: Error, Equatable {
        case schema(Int)
        case missingList(String)
        case pattern(String)
        /// A rule the Swift code ports by hand changed in mt.py: the port must be updated with it.
        case ruleChanged(String)
    }

    // The rules this file ports by hand, as made_up.json writes them.
    static let sentenceSplit = #"[.!?…]+\s+|[。！？]+"#
    static let initialGuard = #"(?:^|\s)\w$"#
    static let wideChars = #"[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]"#
    static let order = ["caption|always", "media", "doubtful", "meeting", "short"]
    static let wordChar = #"[^\W_]"#
    static let loopSplit = "str.split"

    public init(data: Data) throws {
        struct File: Decodable {
            let schema: Int
            let lists: [String: [String]]
            let caption: String
            let order: [String]
            let sentence_split: String
            let initial_guard: String
            let word_char: String
            let loop_split: String
            let constants: MadeUpConstants
            let digest: String
        }
        let file = try JSONDecoder().decode(File.self, from: data)
        guard file.schema == 1 else { throw Problem.schema(file.schema) }
        guard file.sentence_split == Self.sentenceSplit else { throw Problem.ruleChanged("sentence_split") }
        guard file.initial_guard == Self.initialGuard else { throw Problem.ruleChanged("initial_guard") }
        guard file.word_char == Self.wordChar else { throw Problem.ruleChanged("word_char") }
        guard file.loop_split == Self.loopSplit else { throw Problem.ruleChanged("loop_split") }
        guard file.constants.wideChars == Self.wideChars else { throw Problem.ruleChanged("wide_chars") }
        let order = file.order.map { String($0.split(separator: " ").first ?? "") }
        guard order == Self.order else { throw Problem.ruleChanged("order") }
        var lists: [MadeUpKind: [MadeUpPattern]] = [:]
        for kind in MadeUpKind.allCases {
            guard let patterns = file.lists[kind.rawValue] else { throw Problem.missingList(kind.rawValue) }
            lists[kind] = try patterns.map { pattern in
                do { return try MadeUpPattern(pattern, caseInsensitive: true) } catch { throw Problem.pattern(pattern) }
            }
        }
        do {
            caption = try MadeUpPattern(file.caption, caseInsensitive: false)   // its music words carry (?i:...)
        } catch {
            throw Problem.pattern(file.caption)
        }
        self.lists = lists
        constants = file.constants
        digest = file.digest
    }

    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url))
    }

    // MARK: text keys

    /// _made_up_kind's `plain` (mt.py:3802): NFKC, runs of white space made one space, ends trimmed.
    func plain(_ text: String) -> [Unicode.Scalar] {
        var out: [Unicode.Scalar] = []
        var space = false
        for s in text.precomposedStringWithCompatibilityMapping.unicodeScalars {
            if PyText.isSpace(s) {
                if !space { out.append(" ") }
                space = true
            } else {
                out.append(s)
                space = false
            }
        }
        return Array(PyText.strip(out[...]))
    }

    /// The match key of a `plain` text: U+0130 and U+0131 read as "i" (Python's re.I equates them with i, ICU does not),
    /// U+00DF and U+1E9E as U+E000 (ICU's case-insensitive matching folds them to "ss", Python's does not; the exported
    /// word class counts U+E000 as a letter). One scalar for one, so the indices stay.
    static func key(_ plain: [Unicode.Scalar]) -> String {
        PyText.string(plain.map { s -> Unicode.Scalar in
            switch s {
            case "\u{130}", "\u{131}": return "i"
            case "\u{DF}", "\u{1E9E}": return "\u{E000}"
            default: return s
            }
        })
    }

    /// The text the patterns are matched against (made_up.json "flags"; core_vectors.json made_up.match_key).
    public func matchKey(_ text: String) -> String {
        Self.key(plain(text))
    }

    /// _made_up_kind (mt.py:3800-3817): the kind of one sentence, or nil.
    public func kind(_ sentence: String) -> MadeUpKind? {
        let plain = plain(sentence)
        if plain.isEmpty { return nil }
        let key = Self.key(plain)
        func any(_ kind: MadeUpKind) -> Bool { lists[kind]!.contains { $0.matchesAtStart(key) } }
        if caption.matchesAtStart(key) || any(.always) { return .always }
        // A question is never a video's phrase: a "?" in the run of non-word characters at the end, [\W_]*$.
        var i = plain.count
        while i > 0, !PyText.isWord(plain[i - 1]) || plain[i - 1] == "_" { i -= 1 }
        let asked = plain[i...].contains("?")
        if !asked && any(.media) { return .media }
        for k in [MadeUpKind.doubtful, .meeting, .short] where any(k) { return k }
        return nil
    }

    /// _sentences (mt.py:3820-3830): a line's sentences, cut after . ! ? … followed by white space and after 。！？,
    /// not after an initial ("А. Синецкая").
    public func sentences(_ text: String) -> [String] {
        let s = Array(text.unicodeScalars)
        let ends: Set<Unicode.Scalar> = [".", "!", "?", "…"]
        let wide: Set<Unicode.Scalar> = ["。", "！", "？"]
        var parts: [String] = []
        var start = 0, i = 0
        while i < s.count {
            var matchEnd: Int?
            if ends.contains(s[i]) {
                var j = i
                while j < s.count, ends.contains(s[j]) { j += 1 }
                if j < s.count, PyText.isSpace(s[j]) {
                    while j < s.count, PyText.isSpace(s[j]) { j += 1 }
                    matchEnd = j
                }
            } else if wide.contains(s[i]) {
                var j = i
                while j < s.count, wide.contains(s[j]) { j += 1 }
                matchEnd = j
            }
            guard let end = matchEnd else {
                i += 1
                continue
            }
            if s[i] == "." && Self.endsWithInitial(s[start..<i]) {
                i = end                                    // a single letter and a dot: an initial, not a sentence end
                continue
            }
            parts.append(PyText.string(PyText.strip(s[start..<end])))
            start = end
            i = end
        }
        let rest = PyText.strip(s[start...])
        if !rest.isEmpty { parts.append(PyText.string(rest)) }
        return parts.filter { !$0.isEmpty }
    }

    /// re.search(r"(?:^|\s)\w$", text): one word character at the end, at the start or after white space ($ also
    /// before a final line end).
    static func endsWithInitial(_ s: ArraySlice<Unicode.Scalar>) -> Bool {
        func initial(at end: Int) -> Bool {
            guard end > s.startIndex, PyText.isWord(s[end - 1]) else { return false }
            return end - 1 == s.startIndex || PyText.isSpace(s[end - 2])
        }
        if initial(at: s.endIndex) { return true }
        return s.last == "\n" && initial(at: s.endIndex - 1)
    }

    /// _sentence_kinds (mt.py:3833-3840): the kinds of a line's sentences; the last two count as one credit when
    /// joined they are one ("Untertitelung. BR 2018").
    public func sentenceKinds(_ text: String) -> [MadeUpKind?] {
        let parts = sentences(text)
        var kinds: [MadeUpKind?] = parts.map { kind($0) }
        if kinds.isEmpty { kinds = [nil] }
        if parts.count >= 2 && kind(parts.suffix(2).joined(separator: " ")) == .always {
            kinds[kinds.count - 2] = .always
            kinds[kinds.count - 1] = .always
        }
        return kinds
    }

    // MARK: the signs

    /// `line.get("end") or line["t"]`.
    static func endOf(_ line: TranscriptLine) -> Double {
        if let end = line.end, end != 0 { return end }
        return line.t ?? 0
    }

    /// _stretched (mt.py:3843-3852): at least 5 s, and 2.5 times as long as its words take to say.
    func stretched(_ line: TranscriptLine) -> Bool {
        let seconds = Self.endOf(line) - (line.t ?? 0)
        var wide = 0, words = 0
        for s in (line.text ?? "").unicodeScalars {
            switch s.value {
            case 0x3040...0x30FF, 0x3400...0x9FFF, 0xAC00...0xD7AF: wide += 1
            default: break
            }
            if PyText.isWord(s) { words += 1 }
        }
        let letters = words - wide
        let k = constants
        return seconds >= k.stretchedMinS
            && seconds >= k.stretchedFactor * (Double(letters) / k.lettersPerS + Double(wide) / k.widePerS)
    }

    /// _overhangs (mt.py:3855-3858): timed overhang_s or more past the end of its chunk's audio.
    func overhangs(_ line: TranscriptLine, audioEnd: Double?) -> Bool {
        guard let audioEnd else { return false }
        return Self.endOf(line) - audioEnd >= constants.overhangS
    }

    /// _failed (mt.py:3861-3867): the decode still failed Whisper's thresholds after its temperature fallback.
    func failed(_ line: TranscriptLine) -> Bool {
        if (line.temperature ?? 0.0) <= 0 { return false }
        if let lp = line.logprob, lp < constants.failedLogprob { return true }
        return (line.compression ?? 0.0) > constants.failedCompression
    }

    /// _has_word (mt.py): a letter or a digit (made_up.json "word_char": Python's \w without "_") after NFKC. A line of
    /// punctuation, symbols or a lone combining mark is nothing anybody said.
    static func hasWord(_ text: String) -> Bool {
        text.precomposedStringWithCompatibilityMapping.unicodeScalars.contains { PyText.isWord($0) && $0 != "_" }
    }

    /// _no_duration (mt.py): an end (nil or 0 is not known, as in `endOf`) and no more than noDurationS after `t`.
    func noDuration(_ line: TranscriptLine) -> Bool {
        guard let end = line.end, end != 0 else { return false }
        return end - (line.t ?? 0) <= constants.noDurationS
    }

    /// _cut_loops (mt.py): every decode loop (loopTimes or more copies in a row of the same 1 to loopWords words) cut to
    /// loopKeep copies and a word "…"; the text itself when there is none. Words are split at white space as Python's
    /// str.split() (made_up.json "loop_split") and compared by their letters and digits, case folded (NFKC, then
    /// str.casefold, then "word_char"); a word with no letter or digit never starts a copy. A cut line's words are joined
    /// by one space. Cutting again changes nothing.
    public func cutLoops(_ text: String) -> String {
        let words = Self.words(text)
        let keys = words.map(Self.wordKey)
        let k = constants
        var out: [String] = []
        var cut = false
        var at = 0
        nextWord: while at < words.count {
            for n in stride(from: 1, through: k.loopWords, by: 1) {
                guard at + n <= keys.count else { continue }
                let gram = keys[at..<at + n]
                if gram.contains(where: { $0.isEmpty }) { continue }
                var copies = 1
                while at + (copies + 1) * n <= keys.count,
                      keys[at + copies * n..<at + (copies + 1) * n].elementsEqual(gram) {
                    copies += 1
                }
                if copies >= k.loopTimes {
                    out += words[at..<min(at + n * k.loopKeep, words.count)]
                    out.append("…")
                    at += n * copies
                    cut = true
                    continue nextWord
                }
            }
            out.append(words[at])
            at += 1
        }
        return cut ? out.joined(separator: " ") : text
    }

    /// Python's str.split() (made_up.json "loop_split"): the words of a text between runs of white space.
    static func words(_ text: String) -> [String] {
        let s = Array(text.unicodeScalars)
        var words: [String] = []
        var i = 0
        while i < s.count {
            while i < s.count, PyText.isSpace(s[i]) { i += 1 }
            let start = i
            while i < s.count, !PyText.isSpace(s[i]) { i += 1 }
            if i > start { words.append(PyText.string(s[start..<i])) }
        }
        return words
    }

    /// _word_key (mt.py): a word as loops compare it (`cutLoops`, `Doubt.looped`): its letters and digits, case folded
    /// (NFKC, then str.casefold, then "word_char"); empty for a word with none.
    static func wordKey(_ word: String) -> [Unicode.Scalar] {
        CaseFold.fold(word.precomposedStringWithCompatibilityMapping).filter { PyText.isWord($0) && $0 != "_" }
    }

    /// made_up (mt.py:3870-3896): why a spoken line is one Whisper made up on noise, or nil. In every context a line
    /// without a letter or digit (`hasWord`) and a line without duration (`noDuration`) are made up.
    public func madeUp(_ line: TranscriptLine, alone: Bool = true, audioEnd: Double? = nil,
                       context: ScreenContext = .media) -> String? {
        let outro: [MadeUpKind] = [.media, .doubtful, .meeting]
        let text = line.text ?? ""
        let kinds = sentenceKinds(text)
        let whole = kind(text)
        if whole == .always || (kinds.allSatisfy { $0 == .always || $0 == .media } && kinds.contains(.always)) {
            return "a subtitle credit"
        }
        if !Self.hasWord(text) { return "no letter or digit" }
        if noDuration(line) { return "no duration" }
        let media = whole == .media || kinds.allSatisfy { $0 == .media }
        if context == .recording && media { return "a video's outro or channel plug" }
        let over = overhangs(line, audioEnd: audioEnd)
        let stretched = alone && stretched(line)
        if media && (stretched || over) { return "an outro over near-silence" }
        if media && failed(line) { return "a video's phrase Whisper itself rejected" }
        // A meeting's outro that was mumbled is still said: a failed decode is no sign for it.
        let isOutro = whole.map(outro.contains) ?? false
        if (isOutro || kinds.allSatisfy { $0.map(outro.contains) ?? false }) && (stretched || over) {
            return "an outro over near-silence"
        }
        let short = whole == .short
            || (kinds.allSatisfy { $0 == .short || ($0.map(outro.contains) ?? false) } && kinds.contains(.short))
        if short && alone && over { return "thanks over near-silence" }
        return nil
    }

    /// _trim_credits (mt.py:3899-3917): a real line without the credit sentences Whisper put before or after it.
    /// over: the line runs past its audio, so an outro sentence at its end comes off too; recording: a video's phrase
    /// at its end comes off without that sign.
    public func trimCredits(_ text: String, over: Bool = false, recording: Bool = false) -> String {
        var parts = sentences(text)
        while parts.count > 1 {
            let last = kind(parts[parts.count - 1])
            if last == .always {
                parts.removeLast()
            } else if parts.count > 2 && kind(parts.suffix(2).joined(separator: " ")) == .always {
                parts.removeLast(2)                       // a credit cut in two ("Untertitelung." + "BR 2018")
            } else if (over && (last == .media || last == .doubtful || last == .meeting)) || (recording && last == .media) {
                parts.removeLast()
            } else {
                break
            }
        }
        while parts.count > 1 && kind(parts[0]) == .always { parts.removeFirst() }
        return parts.isEmpty ? text : parts.joined(separator: " ")
    }

    /// screen_made_up (mt.py:3920-3941): the lines of one chunk (or piece), with those Whisper made up marked
    /// (`madeUp`: why), credit sentences trimmed off real ones and decode loops cut (`cutLoops`). audioEnd: where the
    /// chunk's audio ends, in seconds
    /// (nil: not known, as for a checkpoint's lines). The engine's values (logprob, temperature, compression) are
    /// removed. Screening again changes nothing.
    public func screen(_ lines: [TranscriptLine], audioEnd: Double? = nil, context: ScreenContext = .media)
        -> [TranscriptLine] {
        var out = lines
        let spoken = out.indices.filter { out[$0].isSpeech }
        let alone = spoken.count == 1
        for i in spoken {
            if let mark = out[i].madeUp, !mark.isEmpty { continue }
            var why = madeUp(out[i], alone: alone, audioEnd: audioEnd, context: context)
            if why == nil, let text = out[i].text {
                let trimmed = cutLoops(trimCredits(text, over: overhangs(out[i], audioEnd: audioEnd),
                                                   recording: context == .recording))
                if !PyText.same(trimmed, text) {            // what is left is screened too
                    out[i].text = trimmed
                    why = madeUp(out[i], alone: alone, audioEnd: audioEnd, context: context)
                }
            }
            if let why { out[i].madeUp = why }
        }
        for i in out.indices {
            out[i].logprob = nil
            out[i].temperature = nil
            out[i].compression = nil
        }
        return out
    }

    /// without_made_up (mt.py:3944-3945).
    public static func withoutMadeUp(_ lines: [TranscriptLine]) -> [TranscriptLine] {
        lines.filter { ($0.madeUp ?? "").isEmpty }
    }

    // MARK: repeated outros

    /// outro_key (mt.py:3948-3950): NFKC, case folded as Python's str.casefold, runs of non-word characters made one
    /// space, ends trimmed.
    public func outroKey(_ text: String) -> String { PyText.string(outroScalars(text)) }

    func outroScalars(_ text: String) -> [Unicode.Scalar] {
        var out: [Unicode.Scalar] = []
        var gap = false
        for s in CaseFold.fold(text.precomposedStringWithCompatibilityMapping) {
            if PyText.isWord(s) {
                out.append(s)
                gap = false
            } else if !gap {
                out.append(" ")
                gap = true
            }
        }
        return Array(PyText.strip(out[...]))
    }

    /// is_outro (mt.py:3953-3956): an outro or a video's phrase, which a real meeting says once.
    public func isOutro(_ line: TranscriptLine) -> Bool {
        guard let text = line.text else { return false }
        let k = kind(text)
        return k == .doubtful || k == .media
    }

    /// drop_repeated_outros (mt.py:3962-3970): the track's lines without the outros that come `repeatTimes` times or
    /// more, and how many were left out. leftOut: made-up lines already taken out; they count, but are not counted
    /// again among those left out.
    public func dropRepeatedOutros(_ lines: [TranscriptLine], leftOut: [TranscriptLine] = [], times: Int? = nil)
        -> (kept: [TranscriptLine], dropped: Int) {
        let times = times ?? constants.repeatTimes
        var counts: [[Unicode.Scalar]: Int] = [:]
        for line in lines + leftOut where isOutro(line) {
            counts[outroScalars(line.text!), default: 0] += 1
        }
        let kept = lines.filter { line in
            !(isOutro(line) && (counts[outroScalars(line.text!)] ?? 0) >= times)
        }
        return (kept, lines.count - kept.count)
    }

    /// The end of a track (transcribe_lines, mt.py:2261-2264 and 2297-2301): every chunk screened again without its
    /// audio end, the made-up lines taken out, then the repeated outros. `madeUp` is how many lines were left out;
    /// with any, the caller adds `Transcript.madeUpNote(count:)` at the end of the audio.
    public func finish(_ chunks: [[TranscriptLine]], context: ScreenContext) -> (lines: [TranscriptLine], madeUp: Int) {
        var kept: [TranscriptLine] = []
        var hidden: [TranscriptLine] = []
        var made = 0
        for chunk in chunks {
            let again = screen(chunk, context: context)
            let left = Self.withoutMadeUp(again)
            hidden += again.filter { !($0.madeUp ?? "").isEmpty }
            made += again.count - left.count
            kept += left
        }
        let (lines, more) = dropRepeatedOutros(kept, leftOut: hidden)
        return (lines, made + more)
    }
}

/// mark_repeated_outros (mt.py:3973-3998) for one live track: it holds the screened lines of every chunk so far. An
/// outro that comes `repeatTimes` times (the hidden ones count too) is marked made up from that copy on, and so are
/// the earlier copies that were shown.
public struct OutroTrack: Sendable {
    public private(set) var chunks: [[TranscriptLine]] = []
    let rules: MadeUpRules
    let times: Int
    private var counts: [[Unicode.Scalar]: Int] = [:]
    private var shown: [[Unicode.Scalar]: [(chunk: Int, line: Int)]] = [:]

    public init(rules: MadeUpRules, times: Int? = nil) {
        self.rules = rules
        self.times = times ?? rules.constants.repeatTimes
    }

    /// Every line of the track, in order.
    public var lines: [TranscriptLine] { chunks.flatMap { $0 } }

    /// Adds the newest chunk's screened lines and marks the repeated outros. Returns the indices of earlier chunks
    /// whose lines were marked now: those lines were shown, so the window and the checkpoint get them again. Empty:
    /// nothing shown earlier was withdrawn (mt.py's withdrawn is false).
    public mutating func add(_ lines: [TranscriptLine]) -> [Int] {
        let index = chunks.count
        chunks.append(lines)
        var changed = Set<Int>()
        for i in lines.indices {
            let line = chunks[index][i]
            guard rules.isOutro(line), let text = line.text else { continue }
            let key = rules.outroScalars(text)
            counts[key, default: 0] += 1
            if counts[key]! >= times {
                if (line.madeUp ?? "").isEmpty { chunks[index][i].madeUp = MadeUpRules.repeatedOutro }
                for earlier in shown.removeValue(forKey: key) ?? [] {
                    chunks[earlier.chunk][earlier.line].madeUp = MadeUpRules.repeatedOutro
                    if earlier.chunk != index { changed.insert(earlier.chunk) }
                }
            } else if (line.madeUp ?? "").isEmpty {
                shown[key, default: []].append((index, i))
            }
        }
        return changed.sorted()
    }
}

/// Python's str.casefold: Unicode full case folding. Swift has the lower-case mapping of every scalar; folding differs
/// from it for Cherokee and for the 125 scalars of `exceptions` (generated from CPython 3.13, Unicode 15.1:
/// every code point whose casefold() differs from its lower()).
enum CaseFold {
    static func fold(_ text: String) -> [Unicode.Scalar] {
        var out: [Unicode.Scalar] = []
        for s in text.unicodeScalars {
            let v = s.value
            switch v {
            case 0x13A0...0x13F5:
                out.append(s)                                         // Cherokee folds to its capitals
            case 0x13F8...0x13FD:
                out.append(Unicode.Scalar(v - 8)!)
            case 0xAB70...0xABBF:
                out.append(Unicode.Scalar(v - 0xAB70 + 0x13A0)!)
            default:
                if let folded = exceptions[v] {
                    out += folded.map { Unicode.Scalar($0)! }
                } else {
                    out += s.properties.lowercaseMapping.unicodeScalars
                }
            }
        }
        return out
    }

    static let exceptions: [UInt32: [UInt32]] = [
        0xB5: [0x3BC], 0xDF: [0x73, 0x73], 0x149: [0x2BC, 0x6E], 0x17F: [0x73], 0x1F0: [0x6A, 0x30C], 0x345: [0x3B9],
        0x390: [0x3B9, 0x308, 0x301], 0x3B0: [0x3C5, 0x308, 0x301], 0x3C2: [0x3C3], 0x3D0: [0x3B2], 0x3D1: [0x3B8],
        0x3D5: [0x3C6], 0x3D6: [0x3C0], 0x3F0: [0x3BA], 0x3F1: [0x3C1], 0x3F5: [0x3B5], 0x587: [0x565, 0x582],
        0x1C80: [0x432], 0x1C81: [0x434], 0x1C82: [0x43E], 0x1C83: [0x441], 0x1C84: [0x442], 0x1C85: [0x442],
        0x1C86: [0x44A], 0x1C87: [0x463], 0x1C88: [0xA64B], 0x1E96: [0x68, 0x331], 0x1E97: [0x74, 0x308],
        0x1E98: [0x77, 0x30A], 0x1E99: [0x79, 0x30A], 0x1E9A: [0x61, 0x2BE], 0x1E9B: [0x1E61], 0x1E9E: [0x73, 0x73],
        0x1F50: [0x3C5, 0x313], 0x1F52: [0x3C5, 0x313, 0x300], 0x1F54: [0x3C5, 0x313, 0x301],
        0x1F56: [0x3C5, 0x313, 0x342], 0x1F80: [0x1F00, 0x3B9], 0x1F81: [0x1F01, 0x3B9], 0x1F82: [0x1F02, 0x3B9],
        0x1F83: [0x1F03, 0x3B9], 0x1F84: [0x1F04, 0x3B9], 0x1F85: [0x1F05, 0x3B9], 0x1F86: [0x1F06, 0x3B9],
        0x1F87: [0x1F07, 0x3B9], 0x1F88: [0x1F00, 0x3B9], 0x1F89: [0x1F01, 0x3B9], 0x1F8A: [0x1F02, 0x3B9],
        0x1F8B: [0x1F03, 0x3B9], 0x1F8C: [0x1F04, 0x3B9], 0x1F8D: [0x1F05, 0x3B9], 0x1F8E: [0x1F06, 0x3B9],
        0x1F8F: [0x1F07, 0x3B9], 0x1F90: [0x1F20, 0x3B9], 0x1F91: [0x1F21, 0x3B9], 0x1F92: [0x1F22, 0x3B9],
        0x1F93: [0x1F23, 0x3B9], 0x1F94: [0x1F24, 0x3B9], 0x1F95: [0x1F25, 0x3B9], 0x1F96: [0x1F26, 0x3B9],
        0x1F97: [0x1F27, 0x3B9], 0x1F98: [0x1F20, 0x3B9], 0x1F99: [0x1F21, 0x3B9], 0x1F9A: [0x1F22, 0x3B9],
        0x1F9B: [0x1F23, 0x3B9], 0x1F9C: [0x1F24, 0x3B9], 0x1F9D: [0x1F25, 0x3B9], 0x1F9E: [0x1F26, 0x3B9],
        0x1F9F: [0x1F27, 0x3B9], 0x1FA0: [0x1F60, 0x3B9], 0x1FA1: [0x1F61, 0x3B9], 0x1FA2: [0x1F62, 0x3B9],
        0x1FA3: [0x1F63, 0x3B9], 0x1FA4: [0x1F64, 0x3B9], 0x1FA5: [0x1F65, 0x3B9], 0x1FA6: [0x1F66, 0x3B9],
        0x1FA7: [0x1F67, 0x3B9], 0x1FA8: [0x1F60, 0x3B9], 0x1FA9: [0x1F61, 0x3B9], 0x1FAA: [0x1F62, 0x3B9],
        0x1FAB: [0x1F63, 0x3B9], 0x1FAC: [0x1F64, 0x3B9], 0x1FAD: [0x1F65, 0x3B9], 0x1FAE: [0x1F66, 0x3B9],
        0x1FAF: [0x1F67, 0x3B9], 0x1FB2: [0x1F70, 0x3B9], 0x1FB3: [0x3B1, 0x3B9], 0x1FB4: [0x3AC, 0x3B9],
        0x1FB6: [0x3B1, 0x342], 0x1FB7: [0x3B1, 0x342, 0x3B9], 0x1FBC: [0x3B1, 0x3B9], 0x1FBE: [0x3B9],
        0x1FC2: [0x1F74, 0x3B9], 0x1FC3: [0x3B7, 0x3B9], 0x1FC4: [0x3AE, 0x3B9], 0x1FC6: [0x3B7, 0x342],
        0x1FC7: [0x3B7, 0x342, 0x3B9], 0x1FCC: [0x3B7, 0x3B9], 0x1FD2: [0x3B9, 0x308, 0x300],
        0x1FD3: [0x3B9, 0x308, 0x301], 0x1FD6: [0x3B9, 0x342], 0x1FD7: [0x3B9, 0x308, 0x342],
        0x1FE2: [0x3C5, 0x308, 0x300], 0x1FE3: [0x3C5, 0x308, 0x301], 0x1FE4: [0x3C1, 0x313], 0x1FE6: [0x3C5, 0x342],
        0x1FE7: [0x3C5, 0x308, 0x342], 0x1FF2: [0x1F7C, 0x3B9], 0x1FF3: [0x3C9, 0x3B9], 0x1FF4: [0x3CE, 0x3B9],
        0x1FF6: [0x3C9, 0x342], 0x1FF7: [0x3C9, 0x342, 0x3B9], 0x1FFC: [0x3C9, 0x3B9], 0xFB00: [0x66, 0x66],
        0xFB01: [0x66, 0x69], 0xFB02: [0x66, 0x6C], 0xFB03: [0x66, 0x66, 0x69], 0xFB04: [0x66, 0x66, 0x6C],
        0xFB05: [0x73, 0x74], 0xFB06: [0x73, 0x74], 0xFB13: [0x574, 0x576], 0xFB14: [0x574, 0x565],
        0xFB15: [0x574, 0x56B], 0xFB16: [0x57E, 0x576], 0xFB17: [0x574, 0x56D],
    ]
}
