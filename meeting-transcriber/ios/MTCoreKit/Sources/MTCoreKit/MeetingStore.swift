import Foundation

// A meeting on the phone is a folder shaped like an mt.py data folder (FORMAT.md section 2): the folder name
// (_data_path, mt.py:5813-5830), the export folder's hour and stem (hour_stamp mt.py:5903-5914, claim_stem
// mt.py:5946-5969), the name rule (check_name mt.py:425-435, and the phone's stricter one), and the files
// phone.json, transcript.json (mt.py:4138) and checkpoint/<a>-<b>.json.

public enum MeetingFiles {
    public static let audio = "audio.wav"
    public static let transcript = "transcript.json"
    public static let phone = "phone.json"
    public static let checkpoint = "checkpoint"
    /// The export folder's name (the Mac app's output folder layout, FORMAT.md section 3).
    public static let exportFolder = "Meeting Transcriber"
}

public enum MeetingFolder {
    /// The time stamp a data folder's name begins with: local time, Gregorian calendar, ASCII digits.
    public static func stamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        format(date, "yyyyMMdd-HHmmss", timeZone)
    }

    /// _data_path (mt.py:5813-5830): `<stamp>-<name>`, `<stamp>` without a name; the n-th folder of that second is
    /// `-<name>-<n>`, or `-recording-<n>` without a name.
    public static func name(stamp: String, name: String?, number: Int = 1) -> String {
        var name = name ?? ""
        if number > 1 {
            if name.isEmpty { name = "recording" }
            name += "-\(number)"
        }
        return stamp + (name.isEmpty ? "" : "-\(name)")
    }

    /// The stamp and the name of a data folder ("20261110-103728-weekly call" -> stamp, "weekly call"), as the Mac app
    /// reads it (Recordings.parse); nil when it does not begin with a stamp.
    public static func parse(_ folderName: String) -> (stamp: String, name: String)? {
        let s = Array(folderName.unicodeScalars)
        guard s.count >= 15, s[8] == "-", (0..<15).allSatisfy({ $0 == 8 || ("0"..."9").contains(s[$0]) }) else {
            return nil
        }
        var rest = s[15...]
        if rest.first == "-" { rest = rest.dropFirst() }
        return (PyText.string(s[0..<15]), PyText.string(rest))
    }

    /// hour_stamp (mt.py:5903-5914): the export subfolder of a meeting, `yy-mm-dd hh`, from its data folder's name;
    /// nil when the name has no valid stamp (mt.py then takes the current hour: `hourStamp(Date())`).
    public static func hourStamp(folderName: String) -> String? {
        let s = Array(folderName.unicodeScalars)
        guard s.count >= 15, s[8] == "-" else { return nil }
        var d: [Int] = []
        for i in 0..<15 where i != 8 {
            guard let v = PyText.digit(s[i]) else { return nil }
            d.append(v)
        }
        let year = d[0] * 1000 + d[1] * 100 + d[2] * 10 + d[3]
        let month = d[4] * 10 + d[5], day = d[6] * 10 + d[7], hour = d[8] * 10 + d[9], minute = d[10] * 10 + d[11]
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard year >= 1, (1...12).contains(month), (1...days[month - 1]).contains(day), hour < 24, minute < 60 else {
            return nil                                    // strptime refuses it
        }
        return "\(PyText.pad2(year % 100))-\(PyText.pad2(month))-\(PyText.pad2(day)) \(PyText.pad2(hour))"
    }

    public static func hourStamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        format(date, "yy-MM-dd HH", timeZone)
    }

    /// claim_stem (mt.py:5946-5969) for a meeting whose files are not yet in the export folder: `stem` when no file
    /// there is called `<stem>.*`, else `stem-2`, `stem-3` …. `existing`: the names of the files of other meetings in
    /// that hour folder.
    public static func claimStem(_ stem: String, existing: [String]) -> String {
        let names = existing.map { Array($0.unicodeScalars) }
        func taken(_ candidate: String) -> Bool {
            let prefix = Array((candidate + ".").unicodeScalars)
            return names.contains { $0.count >= prefix.count && Array($0[0..<prefix.count]) == prefix }
        }
        var candidate = stem, k = 1
        while taken(candidate) {
            k += 1
            candidate = "\(stem)-\(k)"
        }
        return candidate
    }

    /// The stem of a meeting's exported files: its name, or "recording" without one.
    public static func exportStem(folderName: String) -> String {
        let name = parse(folderName)?.name ?? ""
        return name.isEmpty ? "recording" : name
    }

    /// The zip for the Mac app: `<yyyyMMdd-HHmmss>-<name>.zip`, holding the folder with audio.wav only.
    public static func zipName(folderName: String) -> String { folderName + ".zip" }

    /// An ISO 8601 time with the local offset ("2026-11-29T14:05:00+01:00"), as phone.json and speed.json write it.
    public static func timestamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        format(date, "yyyy-MM-dd'T'HH:mm:ssxxx", timeZone)
    }

    static func format(_ date: Date, _ pattern: String, _ timeZone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = timeZone
        f.dateFormat = pattern
        return f.string(from: date)
    }
}

/// The meeting name: it becomes a folder and file name on the phone, the Mac and Windows.
public enum MeetingName {
    public static let maxLength = 64
    static let reserved = Set(["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] })

    /// The name as typed, without white space at its ends.
    public static func clean(_ name: String) -> String { PyText.strip(name) }

    /// Why the phone does not take a (cleaned) name, or nil. It holds letters (with their marks), digits, spaces, `-`
    /// and `_`, at most 64 characters (UTF-16, as Windows counts), and is no Windows device name: stricter than
    /// mt.py's own check, so every phone name is one mt.py and Windows accept. Empty: no name.
    public static func problem(_ name: String) -> String? {
        for s in name.unicodeScalars {
            switch s.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber:
                continue
            default:
                if s == " " || s == "-" || s == "_" { continue }
                return "A name can hold letters, digits, spaces, - and _ only."
            }
        }
        if name.utf16.count > maxLength { return "A name can be at most \(maxLength) characters long." }
        if reserved.contains(name.uppercased()) { return "\(name) is a device name on Windows: choose another name." }
        return nil
    }

    /// check_name (mt.py:425-435) outside Windows: no `/`, `\`, `:` or NUL.
    public static func acceptedByMt(_ name: String) -> Bool {
        !name.unicodeScalars.contains { $0 == "/" || $0 == "\\" || $0 == ":" || $0 == "\0" }
    }
}

public enum MeetingState: String, Sendable, Codable {
    case recording, unfinished, transcribing, done, failed
}

/// phone.json: the phone's own state of a meeting (mt.py and the Mac app ignore the file).
public struct PhoneState: Sendable, Equatable, Codable {
    public struct Pause: Sendable, Equatable, Codable {
        public var atS: Double
        public var lengthS: Double
        /// PauseReason's text, or nil when the user paused.
        public var reason: String?

        enum CodingKeys: String, CodingKey { case atS = "at_s", lengthS = "length_s", reason }

        public init(atS: Double, lengthS: Double, reason: PauseReason? = nil) {
            self.atS = atS
            self.lengthS = lengthS
            self.reason = reason?.rawValue
        }
    }

    public struct Mic: Sendable, Equatable, Codable {
        /// "measurement" on the iPhone.
        public var source: String
        public var voiceProcessing: Bool
        public var route: String?

        enum CodingKeys: String, CodingKey { case source, voiceProcessing = "voice_processing", route }

        public init(source: String, voiceProcessing: Bool, route: String?) {
            self.source = source
            self.voiceProcessing = voiceProcessing
            self.route = route
        }
    }

    public struct Job: Sendable, Equatable, Codable {
        public var started: String
        public var model: String
        public var audioS: Double
        public var procS: Double
        public var rtf: Double?
        public var thermalMax: String?

        enum CodingKeys: String, CodingKey {
            case started, model, audioS = "audio_s", procS = "proc_s", rtf, thermalMax = "thermal_max"
        }

        public init(started: String, model: String, audioS: Double, procS: Double, thermalMax: String?) {
            self.started = started
            self.model = model
            self.audioS = audioS
            self.procS = procS
            self.rtf = audioS > 0 ? procS / audioS : nil
            self.thermalMax = thermalMax
        }
    }

    public var schema: Int
    public var state: MeetingState
    public var created: String
    public var recordedS: Double
    public var limitS: Double
    /// The languages spoken (codes); empty: any, recognised per chunk.
    public var spoken: [String]
    public var granularity: String
    /// Translation targets by their English names.
    public var translateTo: [String]
    public var model: String?
    public var engine: String?
    public var live: Bool
    public var pauses: [Pause]
    public var mic: Mic?
    public var jobs: [Job]
    /// What happened during the recording, in header_notes form (`[hh:mm:ss] text` is placed at that time): the
    /// microphone changed, the app was closed. The pause notes come from `pauses`.
    public var notes: [String]

    enum CodingKeys: String, CodingKey {
        case schema, state, created, recordedS = "recorded_s", limitS = "limit_s", spoken, granularity
        case translateTo = "translate_to", model, engine, live, pauses, mic, jobs, notes
    }

    public init(state: MeetingState, created: String, limitS: Double, spoken: [String] = [], granularity: String = "auto",
                translateTo: [String] = [], live: Bool = false) {
        schema = 1
        self.state = state
        self.created = created
        recordedS = 0
        self.limitS = limitS
        self.spoken = spoken
        self.granularity = granularity
        self.translateTo = translateTo
        model = nil
        engine = nil
        self.live = live
        pauses = []
        mic = nil
        jobs = []
        notes = []
    }

    /// Missing keys take their defaults, so a file of an older build still reads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        state = try c.decode(MeetingState.self, forKey: .state)
        created = try c.decodeIfPresent(String.self, forKey: .created) ?? ""
        recordedS = try c.decodeIfPresent(Double.self, forKey: .recordedS) ?? 0
        limitS = try c.decodeIfPresent(Double.self, forKey: .limitS) ?? 14400
        spoken = try c.decodeIfPresent([String].self, forKey: .spoken) ?? []
        granularity = try c.decodeIfPresent(String.self, forKey: .granularity) ?? "auto"
        translateTo = try c.decodeIfPresent([String].self, forKey: .translateTo) ?? []
        model = try c.decodeIfPresent(String.self, forKey: .model)
        engine = try c.decodeIfPresent(String.self, forKey: .engine)
        live = try c.decodeIfPresent(Bool.self, forKey: .live) ?? false
        pauses = try c.decodeIfPresent([Pause].self, forKey: .pauses) ?? []
        mic = try c.decodeIfPresent(Mic.self, forKey: .mic)
        jobs = try c.decodeIfPresent([Job].self, forKey: .jobs) ?? []
        notes = try c.decodeIfPresent([String].self, forKey: .notes) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema, forKey: .schema)
        try c.encode(state, forKey: .state)
        try c.encode(created, forKey: .created)
        try c.encode(recordedS, forKey: .recordedS)
        try c.encode(limitS, forKey: .limitS)
        try c.encode(spoken, forKey: .spoken)
        try c.encode(granularity, forKey: .granularity)
        try c.encode(translateTo, forKey: .translateTo)
        if let model { try c.encode(model, forKey: .model) } else { try c.encodeNil(forKey: .model) }
        if let engine { try c.encode(engine, forKey: .engine) } else { try c.encodeNil(forKey: .engine) }
        try c.encode(live, forKey: .live)
        try c.encode(pauses, forKey: .pauses)
        if let mic { try c.encode(mic, forKey: .mic) } else { try c.encodeNil(forKey: .mic) }
        try c.encode(jobs, forKey: .jobs)
        try c.encode(notes, forKey: .notes)
    }
}

/// transcript.json as mt.py writes it (mt.py:4138): written only when the transcription is complete. `translations`
/// is always {} on the phone (the translations are in the .txt files).
public struct TranscriptDocument: Sendable, Equatable, Codable {
    public var source: String
    public var whisper: String
    public var lines: [TranscriptLine]

    enum CodingKeys: String, CodingKey { case source, whisper, lines, translations }

    public init(source: String, whisper: String, lines: [TranscriptLine]) {
        self.source = source
        self.whisper = whisper
        self.lines = lines
    }

    /// "phone:iPhone17,2:audio.wav".
    public static func phoneSource(device: String) -> String { "phone:\(device):\(MeetingFiles.audio)" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        whisper = try c.decodeIfPresent(String.self, forKey: .whisper) ?? ""
        lines = try c.decode([TranscriptLine].self, forKey: .lines)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(source, forKey: .source)
        try c.encode(whisper, forKey: .whisper)
        try c.encode(lines, forKey: .lines)
        _ = c.nestedContainer(keyedBy: CodingKeys.self, forKey: .translations)
    }
}

/// One finished chunk of a transcription that is not complete: checkpoint/<a>-<b>.json, the lines of samples a..b
/// (made-up lines kept with their mark, they are counted at the end) and the model they were decoded with.
public struct ChunkCheckpoint: Sendable, Equatable, Codable {
    public var a: Int
    public var b: Int
    public var model: String
    public var lines: [TranscriptLine]

    public init(a: Int, b: Int, model: String, lines: [TranscriptLine]) {
        self.a = a
        self.b = b
        self.model = model
        self.lines = lines
    }

    public var fileName: String { "\(a)-\(b).json" }

    /// The samples a file name stands for ("16000-480000.json"), or nil.
    public static func span(fileName: String) -> SampleSpan? {
        guard fileName.hasSuffix(".json") else { return nil }
        let parts = fileName.dropLast(5).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]), a >= 0, b >= a else { return nil }
        return SampleSpan(start: a, end: b)
    }
}

/// The phone's data folder, `<app storage>/data`, and the files of its meetings.
public struct MeetingStore: Sendable {
    public let data: URL

    public init(data: URL) {
        self.data = data
    }

    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    /// Makes a new meeting folder (the data folder too, if missing); another folder of that second and name gives
    /// `-2`, `-3` … as mt.py's _new_dir and the Mac app's DataFolder.make do.
    public func makeFolder(name: String?, date: Date = Date(), timeZone: TimeZone = .current) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: data, withIntermediateDirectories: true)
        let stamp = MeetingFolder.stamp(date, timeZone: timeZone)
        for number in 1...999 {
            let folder = data.appendingPathComponent(MeetingFolder.name(stamp: stamp, name: name, number: number),
                                                     isDirectory: true)
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                return folder
            } catch {
                if fm.fileExists(atPath: folder.path) { continue }   // taken: the next number
                throw error
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// The meeting folders, newest first (by the stamp of their names).
    public func folders() throws -> [URL] {
        let names = try FileManager.default.contentsOfDirectory(atPath: data.path)
        return names.filter { MeetingFolder.parse($0) != nil }
            .sorted { a, b in
                let (x, y) = (MeetingFolder.parse(a)!, MeetingFolder.parse(b)!)
                return x.stamp != y.stamp ? x.stamp > y.stamp : a > b
            }
            .map { data.appendingPathComponent($0, isDirectory: true) }
    }

    public func readPhone(_ folder: URL) throws -> PhoneState {
        try JSONDecoder().decode(PhoneState.self, from: Data(contentsOf: folder.appendingPathComponent(MeetingFiles.phone)))
    }

    /// Written whole or not at all.
    public func writePhone(_ state: PhoneState, to folder: URL) throws {
        try Self.encoder().encode(state).write(to: folder.appendingPathComponent(MeetingFiles.phone), options: .atomic)
    }

    public func readTranscript(_ folder: URL) throws -> TranscriptDocument {
        try JSONDecoder().decode(TranscriptDocument.self,
                                 from: Data(contentsOf: folder.appendingPathComponent(MeetingFiles.transcript)))
    }

    /// Written whole or not at all; its presence marks the transcription complete.
    public func writeTranscript(_ document: TranscriptDocument, to folder: URL) throws {
        try Self.encoder().encode(document)
            .write(to: folder.appendingPathComponent(MeetingFiles.transcript), options: .atomic)
    }

    public func hasTranscript(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(MeetingFiles.transcript).path)
    }

    public func writeCheckpoint(_ checkpoint: ChunkCheckpoint, in folder: URL) throws {
        let dir = folder.appendingPathComponent(MeetingFiles.checkpoint, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Self.encoder().encode(checkpoint).write(to: dir.appendingPathComponent(checkpoint.fileName), options: .atomic)
    }

    /// The finished chunks of an unfinished transcription made with `model`, by start; chunks of another model, and
    /// files that do not read, are left out (a transcription with another model starts from the beginning).
    public func checkpoints(in folder: URL, model: String) -> [ChunkCheckpoint] {
        let dir = folder.appendingPathComponent(MeetingFiles.checkpoint, isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.compactMap { name -> ChunkCheckpoint? in
            guard let span = ChunkCheckpoint.span(fileName: name),
                  let bytes = try? Data(contentsOf: dir.appendingPathComponent(name)),
                  let checkpoint = try? JSONDecoder().decode(ChunkCheckpoint.self, from: bytes),
                  checkpoint.model == model, checkpoint.a == span.start, checkpoint.b == span.end else { return nil }
            return checkpoint
        }.sorted { $0.a < $1.a }
    }

    public func removeCheckpoints(in folder: URL) throws {
        let dir = folder.appendingPathComponent(MeetingFiles.checkpoint, isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
    }

    /// At start-up: every meeting whose phone.json still says `recording` was cut short (the app was closed). Its
    /// audio.wav gets the sizes from its length (WavHeader.repair). Returns those folders with the seconds of audio
    /// they hold; the app then writes their notes and state.
    public func repairInterrupted() -> [(folder: URL, seconds: Double)] {
        var repaired: [(folder: URL, seconds: Double)] = []
        for folder in (try? folders()) ?? [] {
            guard let state = try? readPhone(folder), state.state == .recording else { continue }
            let audio = folder.appendingPathComponent(MeetingFiles.audio)
            guard FileManager.default.fileExists(atPath: audio.path), let bytes = try? WavHeader.repair(fileAt: audio) else {
                continue
            }
            repaired.append((folder, WavHeader.seconds(dataBytes: bytes)))
        }
        return repaired
    }
}
