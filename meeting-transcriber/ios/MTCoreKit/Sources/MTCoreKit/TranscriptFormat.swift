import Foundation

// The transcript text of mt.py, byte for byte: fmt, parse_transcript and render (mt.py:5614-5665), the notes mt.py
// writes (pause_note mt.py:974-978, made_up_note mt.py:4001-4003, header_notes mt.py:4090-4102, the chunk notes of
// decode_chunk and transcribe_lines mt.py:2253, 2304-2305, 4076, 4086), decoded segments to lines (segment_lines
// mt.py:4006-4022) and translation file names (translation_file_name mt.py:5708-5711). The contract is
// shared/FORMAT.md; the test vectors are shared/core_vectors.json.

/// One line of a transcript: speech (`text` set) or a note (`note` set), as the dicts of mt.py's transcript.json.
public struct TranscriptLine: Sendable, Equatable {
    /// Seconds from the start of the audio; nil for an untimed note or a plain line of a loaded text.
    public var t: Double?
    public var end: Double?
    public var lang: String?
    /// The probability of `lang`, rounded to 2 decimals (1.0 for a forced language).
    public var conf: Double
    /// The spoken text; nil for a note.
    public var text: String?
    /// The note text; nil for speech.
    public var note: String?
    /// A language outside the chosen ones that Whisper was sure of, or a chunk without probabilities.
    public var guess: Bool
    public var speaker: String?
    /// Why the line is one Whisper made up on noise (MadeUpRules.screen); such a line is kept in a checkpoint only.
    public var madeUp: String?
    /// What the engine reported of the decode (mt.py's _lp, _temp, _cr). MadeUpRules.screen uses and removes them;
    /// they are never stored.
    public var logprob: Double?
    public var temperature: Double?
    public var compression: Double?
    /// The signs that Whisper may have made the line up, strongest first (`Doubt.mark`); empty: none.
    public var doubt: [String] = []
    /// The signs weigh `Doubt.strength` or more: the line is greyed and marked `[doubtful: signs]` in the files.
    public var doubtful = false

    public init(t: Double?, end: Double? = nil, lang: String?, conf: Double, text: String, guess: Bool = false,
                speaker: String? = nil, madeUp: String? = nil, logprob: Double? = nil, temperature: Double? = nil,
                compression: Double? = nil) {
        self.t = t
        self.end = end
        self.lang = lang
        self.conf = conf
        self.text = text
        self.note = nil
        self.guess = guess
        self.speaker = speaker
        self.madeUp = madeUp
        self.logprob = logprob
        self.temperature = temperature
        self.compression = compression
    }

    /// A note; `t` nil writes `# text`, a time writes `# [hh:mm:ss] text`.
    public static func note(_ text: String, at t: Double?) -> TranscriptLine {
        var line = TranscriptLine(t: t, lang: nil, conf: 1.0, text: "")
        line.text = nil
        line.note = text
        return line
    }

    public var isNote: Bool { note != nil }
    /// Python's `"text" in line`.
    public var isSpeech: Bool { text != nil }
}

extension TranscriptLine: Codable {
    enum CodingKeys: String, CodingKey {
        case t, end, lang, conf, text, note, guess, speaker, doubt, doubtful
        case madeUp = "made_up"
    }

    /// The keys mt.py writes: a note is {t, note}; speech is {t, end, lang, conf, text}, with guess only when true,
    /// speaker and made_up only when set, doubt only when there are signs and doubtful only when true. `t` is written
    /// as null when there is none.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let t { try c.encode(t, forKey: .t) } else { try c.encodeNil(forKey: .t) }
        if let note {
            try c.encode(note, forKey: .note)
            return
        }
        try c.encodeIfPresent(end, forKey: .end)
        if let lang { try c.encode(lang, forKey: .lang) } else { try c.encodeNil(forKey: .lang) }
        try c.encode(conf, forKey: .conf)
        try c.encode(text ?? "", forKey: .text)
        if guess { try c.encode(true, forKey: .guess) }
        try c.encodeIfPresent(speaker, forKey: .speaker)
        try c.encodeIfPresent(madeUp, forKey: .madeUp)
        if !doubt.isEmpty { try c.encode(doubt, forKey: .doubt) }
        if doubtful { try c.encode(true, forKey: .doubtful) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        t = try c.decodeIfPresent(Double.self, forKey: .t)
        end = try c.decodeIfPresent(Double.self, forKey: .end)
        lang = try c.decodeIfPresent(String.self, forKey: .lang)
        conf = try c.decodeIfPresent(Double.self, forKey: .conf) ?? 1.0
        note = try c.decodeIfPresent(String.self, forKey: .note)
        if note == nil {
            text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        } else {
            text = nil
        }
        guess = try c.decodeIfPresent(Bool.self, forKey: .guess) ?? false
        speaker = try c.decodeIfPresent(String.self, forKey: .speaker)
        madeUp = try c.decodeIfPresent(String.self, forKey: .madeUp)
        doubt = try c.decodeIfPresent([String].self, forKey: .doubt) ?? []
        doubtful = try c.decodeIfPresent(Bool.self, forKey: .doubtful) ?? false
        logprob = nil
        temperature = nil
        compression = nil
    }
}

/// One segment the engine decoded: times in seconds from the start of its chunk.
public struct DecodedSegment: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String
    /// The segment's average log-probability, its fallback temperature and compression ratio (WhisperKit:
    /// avgLogprob, temperature, compressionRatio); nil when the engine did not report it.
    public var logprob: Double?
    public var temperature: Double?
    public var compression: Double?

    public init(start: Double, end: Double, text: String, logprob: Double? = nil, temperature: Double? = nil,
                compression: Double? = nil) {
        self.start = start
        self.end = end
        self.text = text
        self.logprob = logprob
        self.temperature = temperature
        self.compression = compression
    }
}

/// Why a recording was paused, written after the pause note.
public enum PauseReason: String, Sendable, Codable {
    case phoneCall = "phone call"
    case otherApp = "another app took the microphone"
}

public enum Transcript {
    /// mt.py ZWSP: put in front of a text that starts with "<" when the line has no speaker, and of a text that
    /// starts like the mark (`Doubt.mark`).
    public static let zwsp = "\u{200B}"
    /// mt.py:54 LOW_CONF: below it the tag is written as a guess, `[xx?]`.
    public static let lowConf = 0.5
    /// mt.py:22 RATE.
    public static let rate = 16000

    /// hms (mt.py:1843-1845): whole seconds, cut; hours with two or more digits.
    public static func hms(_ seconds: Double) -> String {
        let t = PyText.truncate(seconds)
        return "\(PyText.pad2(PyText.floorDiv(t, 3600))):\(PyText.pad2(PyText.floorDiv(PyText.mod(t, 3600), 60))):"
            + PyText.pad2(PyText.mod(t, 60))
    }

    /// fmt (mt.py) without speaker renames: one line of a transcript file. `text`, when not nil or empty, is written
    /// in place of the line's own (a translation). A doubtful line has the mark after the speaker: `[doubtful: s1, s2] `,
    /// or `[doubtful] ` without signs.
    public static func format(_ line: TranscriptLine, text: String? = nil) -> String {
        if let note = line.note {
            return "# " + (line.t.map { "[\(hms($0))] " } ?? "") + note
        }
        let own = line.text ?? ""
        let body = (text?.isEmpty == false) ? text! : own
        guard let t = line.t else { return body }
        let tag = (line.lang ?? "") + (line.conf < lowConf || line.guess ? "?" : "")
        let speaker = line.speaker ?? ""
        let who = speaker.isEmpty ? "" : "<\(speaker)> "
        let mark = line.doubtful ? Doubt.mark + (line.doubt.isEmpty ? "" : ": " + line.doubt.joined(separator: ", ")) + "] " : ""
        let startsLikeMark = body.unicodeScalars.starts(with: Doubt.mark.unicodeScalars)
        let written = (who.isEmpty && body.unicodeScalars.first == "<") || startsLikeMark ? zwsp + body : body
        return "[\(hms(t))] [\(tag)] \(who)\(mark)\(written)"
    }

    /// render (mt.py:5663-5665): every line and LF; `texts` (translations) as zip() pairs them, so the shorter list
    /// decides how many lines are written. No texts or an empty list writes every line's own text (`texts or [None] * n`).
    public static func render(_ lines: [TranscriptLine], texts: [String?]? = nil) -> String {
        let texts = texts?.isEmpty == false ? texts : nil
        let count = texts.map { min($0.count, lines.count) } ?? lines.count
        var out: [String] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            out.append(format(lines[i], text: texts?[i] ?? nil))
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// parse_transcript (mt.py): our own lines and notes; any other non-empty line is kept as plain text. `[xx?]`
    /// reads back as conf 0.0, `[xx]` as 1.0; the mark of a doubtful line as `doubtful` and its signs as `doubt`.
    public static func parse(_ text: String) -> [TranscriptLine] {
        var lines: [TranscriptLine] = []
        for rawLine in PyText.splitLines(text) {
            let raw = PyText.strip(Array(rawLine.unicodeScalars)[...])
            if raw.isEmpty { continue }
            if let (t, body) = matchNote(raw) {
                lines.append(.note(PyText.string(body), at: t.map(Double.init)))
                continue
            }
            if let m = matchSpeech(raw) {
                var body = m.body
                if body.first == "\u{200B}" { body = body.dropFirst() }
                var line = TranscriptLine(t: Double(m.t), lang: PyText.string(m.lang), conf: m.guess ? 0.0 : 1.0,
                                          text: PyText.string(body))
                if let speaker = m.speaker { line.speaker = PyText.string(speaker) }
                if let doubt = m.doubt {
                    line.doubt = doubt
                    line.doubtful = true
                }
                lines.append(line)
            } else {
                lines.append(TranscriptLine(t: nil, lang: nil, conf: 1.0, text: PyText.string(raw)))
            }
        }
        return lines
    }

    /// translation_file_name (mt.py:5708-5711): `<stem>.<Language>.txt`, every run of characters other than letters,
    /// digits, `_` and `-` made one `_`, `_` trimmed from the ends; "translation" when nothing is left.
    public static func translationFileName(stem: String, language: String) -> String {
        var out: [Unicode.Scalar] = []
        var inRun = false
        for s in language.unicodeScalars {
            if PyText.isWord(s) || s == "-" {
                out.append(s)
                inRun = false
            } else if !inRun {
                out.append("_")
                inRun = true
            }
        }
        let name = PyText.string(PyText.trim(out[...]) { $0 == "_" })
        return "\(stem).\(name.isEmpty ? "translation" : name).txt"
    }

    /// The transcript file of an export folder (FORMAT.md section 3).
    public static func transcriptFileName(stem: String) -> String { "\(stem).transcript.txt" }

    /// round(seconds, 1) as Python rounds it: the time of a note mt.py writes at a chunk's start (round(a / RATE, 1)) or
    /// at the end of the audio (round(total, 1)).
    public static func lineTime(_ seconds: Double) -> Double { PyText.round(seconds, 1) }

    /// in_time_order (mt.py:4116-4118), with untimed notes first: a stable sort by time.
    public static func inTimeOrder(_ lines: [TranscriptLine]) -> [TranscriptLine] {
        lines.enumerated().sorted { a, b in
            switch (a.element.t, b.element.t) {
            case (nil, nil): return a.offset < b.offset
            case (nil, _): return true
            case (_, nil): return false
            case let (x?, y?): return x < y || (x == y && a.offset < b.offset)
            }
        }.map(\.element)
    }

    /// segment_lines (mt.py:4006-4022): the lines of decoded segments of a chunk that starts at sample `a`; times
    /// rounded to 0.1 s as Python rounds; empty segments left out.
    public static func segmentLines(_ segments: [DecodedSegment], a: Int, lang: String, conf: Double, guess: Bool,
                                    speaker: String? = nil) -> [TranscriptLine] {
        var out: [TranscriptLine] = []
        let start = Double(a) / Double(rate)
        for s in segments {
            let text = PyText.strip(Array(s.text.unicodeScalars)[...])
            if text.isEmpty { continue }
            var line = TranscriptLine(t: PyText.round(start + s.start, 1), end: PyText.round(start + s.end, 1), lang: lang,
                                      conf: conf, text: PyText.string(text), guess: guess)
            if let speaker, !speaker.isEmpty { line.speaker = speaker }
            line.logprob = s.logprob
            line.temperature = s.temperature
            line.compression = s.compression
            out.append(line)
        }
        return out
    }

    // MARK: notes

    /// pause_note (mt.py:974-978): `[hh:mm:ss] Paused here for 2 min 5 s`, then ` (phone call)` or ` (another app
    /// took the microphone)` when that was the cause (FORMAT.md). headerNotes places it at its time.
    public static func pauseNote(recordedS: Double, pausedS: Double, reason: PauseReason? = nil) -> String {
        let paused = PyText.roundToInt(pausedS)
        let length = paused >= 60 ? "\(PyText.floorDiv(paused, 60)) min \(PyText.mod(paused, 60)) s" : "\(paused) s"
        return "[\(hms(recordedS))] Paused here for \(length)" + (reason.map { " (\($0.rawValue))" } ?? "")
    }

    /// doubt_note (mt.py): how many lines `Doubt.mark` marked doubtful; `track` is mt.py's position[0], nil on the phone
    /// (one track).
    public static func doubtNote(count: Int, track: Int? = nil) -> String {
        let them = count == 1 ? "it" : "them"
        return "\(count) line\(count != 1 ? "s" : "")" + (track.map { " on track \($0)" } ?? "")
            + " marked doubtful: Whisper may have made \(them) up (the mark names the signs); kept, check \(them) against the audio"
    }

    /// made_up_note (mt.py:4001-4003); `track` is mt.py's position[0], nil on the phone (one track).
    public static func madeUpNote(count: Int, track: Int? = nil) -> String {
        "\(count) line\(count != 1 ? "s" : "") that Whisper makes up on noise (subtitle credits, outros said again and "
            + "again) \(count == 1 ? "was" : "were") left out" + (track.map { " on track \($0)" } ?? "")
    }

    /// decode_chunk (mt.py:4076, 4086): a chunk, or a piece of one, that gave no text; seconds rounded as Python
    /// rounds.
    public static func notRecognisedNote(seconds: Double) -> String {
        "speech not recognised for \(PyText.roundToInt(seconds)) s"
    }

    /// transcribe_lines (mt.py:2253): a chunk whose decoding failed; `error` is "<type>: <message>".
    public static func chunkFailedNote(error: String) -> String { "chunk failed (\(error))" }

    /// transcribe_lines (mt.py:2303-2305): how much of the speech found was decoded.
    public static func coverageNote(speechS: Double, unrecognisedS: Double) -> String {
        "decoded \(PyText.roundToInt(100 * (speechS - unrecognisedS) / speechS)) % of the speech found"
            + " (\(PyText.roundToInt(unrecognisedS)) s not recognised)"
    }

    /// The phone's engine note (FORMAT.md): `Transcribed on the phone (<device>) with <model>, <engine>`, where the
    /// engine names the speech engine and the voice detector, e.g. `WhisperKit 1.1.1, energy VAD`.
    public static func engineNote(device: String, model: String, engine: String) -> String {
        "Transcribed on the phone (\(device)) with \(model), \(engine)"
    }

    /// The phone's note for a recording the app was closed during (FORMAT.md), placed at its time by headerNotes.
    public static func appClosedNote(recordedS: Double) -> String {
        "[\(hms(recordedS))] The recording stopped here: the app was closed"
    }

    /// header_notes (mt.py:4090-4102): notes given at the start; `[hh:mm:ss] text` is placed at that time, anything
    /// else at t 0.
    public static func headerNotes(_ notes: [String]) -> [TranscriptLine] {
        var out: [TranscriptLine] = []
        for n in notes {
            let s = PyText.strip(Array(n.unicodeScalars)[...])
            if s.isEmpty { continue }
            if let (t, body) = matchTimedNote(s) {
                out.append(.note(PyText.string(body), at: Double(t)))
            } else {
                out.append(.note(n, at: 0))
            }
        }
        return out
    }

    // MARK: the line patterns, as Python's re reads them

    /// `[h+:mm:ss]` at `i` (\d is any decimal digit, as in Python): the seconds and the index after `]`.
    static func matchTime(_ s: ArraySlice<Unicode.Scalar>, _ i: Int) -> (Int, Int)? {
        var i = i
        guard i < s.endIndex, s[i] == "[" else { return nil }
        i += 1
        var hours = 0, digits = 0
        while i < s.endIndex, let d = PyText.digit(s[i]) {
            guard digits < 15 else { return nil }          // more hours than a Double holds exactly: not a time
            hours = hours * 10 + d
            digits += 1
            i += 1
        }
        guard digits > 0, i < s.endIndex, s[i] == ":" else { return nil }
        i += 1
        guard i + 1 < s.endIndex, let m1 = PyText.digit(s[i]), let m2 = PyText.digit(s[i + 1]) else { return nil }
        i += 2
        guard i < s.endIndex, s[i] == ":" else { return nil }
        i += 1
        guard i + 1 < s.endIndex, let s1 = PyText.digit(s[i]), let s2 = PyText.digit(s[i + 1]) else { return nil }
        i += 2
        guard i < s.endIndex, s[i] == "]" else { return nil }
        return (hours * 3600 + (m1 * 10 + m2) * 60 + s1 * 10 + s2, i + 1)
    }

    /// NOTE_LINE `^# (?:\[(\d+):(\d\d):(\d\d)\] )?(.*)$` (mt.py:5616) on a stripped line.
    static func matchNote(_ s: ArraySlice<Unicode.Scalar>) -> (Int?, ArraySlice<Unicode.Scalar>)? {
        let i = s.startIndex
        guard s.count >= 2, s[i] == "#", s[i + 1] == " " else { return nil }
        if let (t, after) = matchTime(s, i + 2), after < s.endIndex, s[after] == " " {
            return (t, s[(after + 1)...])
        }
        return (nil, s[(i + 2)...])
    }

    struct SpeechMatch {
        var t: Int
        var lang: ArraySlice<Unicode.Scalar>
        var guess: Bool
        var speaker: ArraySlice<Unicode.Scalar>?
        /// The signs of the mark, empty for `[doubtful] `; nil without a mark.
        var doubt: [String]?
        var body: ArraySlice<Unicode.Scalar>
    }

    /// LINE (mt.py) on a stripped line:
    /// `^\[(\d+):(\d\d):(\d\d)\] \[([^\]?\s]+)(\?)?\] (?:<([^<>]+)> )?(\[doubtful(?:: ([a-z][a-z-]*(?:, [a-z][a-z-]*)*))?\] )?(.*)$`
    static func matchSpeech(_ s: ArraySlice<Unicode.Scalar>) -> SpeechMatch? {
        guard let (t, after) = matchTime(s, s.startIndex) else { return nil }
        var i = after
        guard i + 1 < s.endIndex, s[i] == " ", s[i + 1] == "[" else { return nil }
        i += 2
        let tagStart = i
        while i < s.endIndex, s[i] != "]", s[i] != "?", !PyText.isSpace(s[i]) { i += 1 }
        guard i > tagStart else { return nil }
        let lang = s[tagStart..<i]
        var guess = false
        if i < s.endIndex, s[i] == "?" {
            guess = true
            i += 1
        }
        guard i + 1 < s.endIndex, s[i] == "]", s[i + 1] == " " else {
            // "[xx] " needs the space after it; a line that ends right after the tag has none (`(.*)` then has nothing
            // to follow, and the pattern needs " " before it).
            return nil
        }
        i += 2
        var speaker: ArraySlice<Unicode.Scalar>?
        if i < s.endIndex, s[i] == "<" {
            var j = i + 1
            while j < s.endIndex, s[j] != "<", s[j] != ">" { j += 1 }
            if j > i + 1, j + 1 < s.endIndex, s[j] == ">", s[j + 1] == " " {
                speaker = s[(i + 1)..<j]
                i = j + 2
            }
        }
        let mark = matchMark(s, i)
        return SpeechMatch(t: t, lang: lang, guess: guess, speaker: speaker, doubt: mark?.signs, body: s[(mark?.after ?? i)...])
    }

    /// `\[doubtful(?:: ([a-z][a-z-]*(?:, [a-z][a-z-]*)*))?\] ` at `i`: the signs and where the text begins. A sign is an
    /// ASCII small letter, then small letters and "-"; anything else is no mark, and stays in the text.
    static func matchMark(_ s: ArraySlice<Unicode.Scalar>, _ i: Int) -> (signs: [String], after: Int)? {
        let head = Array(Doubt.mark.unicodeScalars)
        guard s.endIndex - i >= head.count, s[i..<i + head.count].elementsEqual(head) else { return nil }
        func small(_ c: Unicode.Scalar) -> Bool { c.value >= 0x61 && c.value <= 0x7A }
        var k = i + head.count
        var signs: [String] = []
        if k + 1 < s.endIndex, s[k] == ":", s[k + 1] == " " {
            k += 2
            while true {
                let start = k
                guard k < s.endIndex, small(s[k]) else { return nil }
                while k < s.endIndex, small(s[k]) || s[k] == "-" { k += 1 }
                signs.append(PyText.string(s[start..<k]))
                if k + 1 < s.endIndex, s[k] == ",", s[k + 1] == " " { k += 2 } else { break }
            }
        }
        guard k + 1 < s.endIndex, s[k] == "]", s[k + 1] == " " else { return nil }
        return (signs, k + 2)
    }

    /// header_notes' `\[(\d+):(\d\d):(\d\d)\]\s+(.+)$` (re.match on the stripped note).
    static func matchTimedNote(_ s: ArraySlice<Unicode.Scalar>) -> (Int, ArraySlice<Unicode.Scalar>)? {
        guard let (t, after) = matchTime(s, s.startIndex) else { return nil }
        var i = after
        while i < s.endIndex, PyText.isSpace(s[i]) { i += 1 }
        guard i > after, i < s.endIndex else { return nil }
        let body = s[i...]
        guard !body.contains("\n") else { return nil }      // `.` does not match a line end
        return (t, body)
    }
}

// MARK: - Python's text rules

/// Python's own definitions where Swift's or ICU's differ: white space (str.isspace, re's \s), word characters (re's
/// \w), strip, splitlines, decimal digits, and round() and int() on floats. Text is handled as Unicode scalars (code
/// points), as Python does; Swift's String compares and slices by grapheme clusters and canonical equivalence.
enum PyText {
    /// str.isspace and re's \s for str patterns (the same set in CPython 3.13).
    static func isSpace(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x09...0x0D, 0x1C...0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    /// re's \w for str patterns: str.isalnum() (a letter, L*, or a character with a numeric value) or "_".
    static func isWord(_ s: Unicode.Scalar) -> Bool {
        if s == "_" { return true }
        switch s.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
            return true
        default:
            return s.properties.numericType != nil
        }
    }

    /// re's \d: a decimal digit (Nd) and its value.
    static func digit(_ s: Unicode.Scalar) -> Int? {
        guard s.properties.numericType == .decimal, let v = s.properties.numericValue else { return nil }
        return Int(v)
    }

    static func string<S: Sequence>(_ scalars: S) -> String where S.Element == Unicode.Scalar {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    static func trim(_ s: ArraySlice<Unicode.Scalar>, _ drop: (Unicode.Scalar) -> Bool) -> ArraySlice<Unicode.Scalar> {
        var a = s.startIndex, b = s.endIndex
        while a < b, drop(s[a]) { a += 1 }
        while b > a, drop(s[b - 1]) { b -= 1 }
        return s[a..<b]
    }

    /// str.strip().
    static func strip(_ s: ArraySlice<Unicode.Scalar>) -> ArraySlice<Unicode.Scalar> { trim(s, isSpace) }

    static func strip(_ text: String) -> String { string(strip(Array(text.unicodeScalars)[...])) }

    /// str.splitlines(): \n, \r, \r\n, \v, \f, \x1c, \x1d, \x1e, \x85, U+2028, U+2029 end a line.
    static func splitLines(_ text: String) -> [String] {
        let s = Array(text.unicodeScalars)
        var lines: [String] = []
        var start = 0, i = 0
        while i < s.count {
            switch s[i].value {
            case 0x0A, 0x0B, 0x0C, 0x0D, 0x1C, 0x1D, 0x1E, 0x85, 0x2028, 0x2029:
                lines.append(string(s[start..<i]))
                if s[i] == "\r", i + 1 < s.count, s[i + 1] == "\n" { i += 1 }
                i += 1
                start = i
            default:
                i += 1
            }
        }
        if start < s.count { lines.append(string(s[start...])) }
        return lines
    }

    /// The same text code point for code point (Python's ==; Swift's == on String treats canonically equivalent
    /// texts as equal).
    static func same(_ a: String, _ b: String) -> Bool { a.unicodeScalars.elementsEqual(b.unicodeScalars) }

    /// Python's round(x, digits) for 0...3 digits: the decimal nearest to the exact binary value of x, a tie to the even
    /// digit, read back as the nearest double. Exact while |x| * 10^digits < 2^53.
    static func round(_ x: Double, _ digits: Int) -> Double {
        precondition((0...3).contains(digits), "round: 0 to 3 digits")
        guard x.isFinite, x != 0 else { return x }
        let scale: UInt64 = [1, 10, 100, 1000][digits]
        let magnitude = Swift.abs(x)
        let significand = magnitude.significandBitPattern | (magnitude.isNormal ? (1 << 52) : 0)
        let exponent = magnitude.isNormal ? Int(magnitude.exponentBitPattern) - 1075 : -1074
        if exponent >= 0 { return x }                     // a whole number already
        let shift = -exponent
        let product = significand * scale                 // < 2^53 * 2^10: fits
        var quotient: UInt64
        if shift >= 64 {
            quotient = 0                                  // below 2^-11: rounds to 0
        } else {
            quotient = product >> UInt64(shift)
            let remainder = product & ((1 << UInt64(shift)) - 1)
            let half: UInt64 = 1 << UInt64(shift - 1)
            if remainder > half || (remainder == half && quotient & 1 == 1) { quotient += 1 }
        }
        let rounded = Double(quotient) / Double(scale)
        return x < 0 ? -rounded : rounded
    }

    /// Python's round(x) on a float: to the nearest whole number, a tie to the even one.
    static func roundToInt(_ x: Double) -> Int {
        guard x.isFinite, Swift.abs(x) < 9e18 else { return 0 }
        return Int(x.rounded(.toNearestOrEven))
    }

    /// Python's int(x) on a float: toward zero.
    static func truncate(_ x: Double) -> Int {
        guard x.isFinite, Swift.abs(x) < 9e18 else { return 0 }
        return Int(x.rounded(.towardZero))
    }

    /// Python's // and % on ints (floor division).
    static func floorDiv(_ a: Int, _ b: Int) -> Int {
        let q = a / b
        return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q
    }

    static func mod(_ a: Int, _ b: Int) -> Int { a - floorDiv(a, b) * b }

    /// f"{n:02}".
    static func pad2(_ n: Int) -> String { (0..<10).contains(n) ? "0\(n)" : "\(n)" }
}
