import Foundation
import MTCoreKit

/// Where the app keeps its files. Meetings and exports are under Documents, which the Files app shows ("On My iPhone >
/// Meeting Transcriber"); models, the app's own records and the share sheet's scratch copies are under Application
/// Support. Only models/ and share/ are excluded from backup (AppModel.launched): the meetings, their exports and the
/// app's records are in the iPhone's own iCloud Backup when it is on.
struct AppPaths: Sendable {
    let documents: URL
    let support: URL

    /// The meetings: mt.py's data folder shape (FORMAT.md section 2).
    var data: URL { documents.appendingPathComponent("data", isDirectory: true) }
    /// The export folder: the Mac app's output folder layout (FORMAT.md section 3).
    var exports: URL { documents.appendingPathComponent(MeetingFiles.exportFolder, isDirectory: true) }
    var models: URL { support.appendingPathComponent("models", isDirectory: true) }
    var speedFile: URL { support.appendingPathComponent("speed.json") }
    /// The stem each meeting's files were exported under, so a second export replaces them.
    var stemsFile: URL { support.appendingPathComponent("export-stems.json") }
    /// Scratch files for sharing (the zip for the Mac app, the smaller audio copy).
    var share: URL { support.appendingPathComponent("share", isDirectory: true) }

    static func standard() -> AppPaths {
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return AppPaths(documents: documents, support: support)
    }
}

/// One translation of a transcript: the same lines, the target's text in place of each speech line's own.
struct Translation: Sendable, Equatable {
    /// The target's English name (languages.json), which names the file.
    var language: String
    /// One text per line of the transcript; nil keeps the line as it is (a note, or speech that was not translated).
    var texts: [String?]
    /// Speech lines whose language this phone cannot translate, by that language's English name.
    var untranslated: [String: Int]

    /// The file's text: as render() writes a translation (mt.py:5663-5665), with a note first when lines were left.
    func text(of lines: [TranscriptLine]) -> String {
        guard !untranslated.isEmpty else { return Transcript.render(lines, texts: texts) }
        let count = untranslated.values.reduce(0, +)
        let names = untranslated.keys.sorted().joined(separator: ", ")
        let note = TranscriptLine.note("\(count) line\(count == 1 ? "" : "s") in \(names) "
            + "\(count == 1 ? "was" : "were") not translated: not available on this iPhone", at: nil)
        return Transcript.render([note] + lines, texts: [nil] + texts)
    }
}

/// Writes a meeting's export folder: <exports>/<yy-mm-dd hh>/<stem>.transcript.txt, <stem>.<Language>.txt and
/// <stem>.wav, with the hour the meeting began and a stem no other meeting of that hour uses.
struct Exporter: Sendable {
    let paths: AppPaths

    func hourFolder(_ meetingFolder: URL) -> URL {
        paths.exports.appendingPathComponent(hour(meetingFolder.lastPathComponent), isDirectory: true)
    }

    private func hour(_ folderName: String) -> String {
        MeetingFolder.hourStamp(folderName: folderName) ?? MeetingFolder.hourStamp(Date())
    }

    private func readStems() -> [String: String] {
        guard let data = try? Data(contentsOf: paths.stemsFile) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private func writeStems(_ stems: [String: String]) throws {
        try FileManager.default.createDirectory(at: paths.support, withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        try e.encode(stems).write(to: paths.stemsFile, options: .atomic)
    }

    /// The stem the meeting was given, or nil (it was never exported or shared).
    func knownStem(_ meetingFolder: URL) -> String? { readStems()[meetingFolder.lastPathComponent] }

    /// The meeting's stem: the one it was given before, else claim_stem among the files of the hour and the stems
    /// other meetings of that hour were given (their files may not be written yet).
    func stem(_ meetingFolder: URL) throws -> String {
        let name = meetingFolder.lastPathComponent
        var stems = readStems()
        if let known = stems[name] { return known }
        let folder = hourFolder(meetingFolder)
        var existing = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        existing += stems.filter { $0.key != name && hour($0.key) == hour(name) }.map { "\($0.value).given" }
        let stem = MeetingFolder.claimStem(MeetingFolder.exportStem(folderName: name), existing: existing)
        stems[name] = stem
        try writeStems(stems)
        return stem
    }

    /// Forgets a meeting's stem (the meeting was deleted).
    func forget(_ meetingFolder: URL) {
        var stems = readStems()
        if stems.removeValue(forKey: meetingFolder.lastPathComponent) != nil { try? writeStems(stems) }
    }

    /// The meeting's folder was renamed: its stem goes with it, so its exported files are still found. The hour folder
    /// is the same, since a rename keeps the time stamp. A zip for the Mac app made before holds the old folder name and
    /// is named after it: it is removed (a new one is made when it is shared again).
    func move(from oldFolder: URL, to newFolder: URL) {
        try? FileManager.default.removeItem(at: paths.share.appendingPathComponent(
            MeetingFolder.zipName(folderName: oldFolder.lastPathComponent)))
        var stems = readStems()
        guard let stem = stems.removeValue(forKey: oldFolder.lastPathComponent) else { return }
        stems[newFolder.lastPathComponent] = stem
        try? writeStems(stems)
    }

    /// The copies the share menu made of a meeting in `share/` (MeetingView): <stem>.wav, <stem>.m4a and the zip for
    /// the Mac app, as far as they exist.
    func shareCopies(_ meetingFolder: URL) -> [URL] {
        var names = [MeetingFolder.zipName(folderName: meetingFolder.lastPathComponent)]
        if let stem = knownStem(meetingFolder) { names += ["\(stem).wav", "\(stem).m4a"] }
        return names.map { paths.share.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Writes the transcript, its translations and the audio; returns the files written.
    @discardableResult
    func export(_ meetingFolder: URL, document: TranscriptDocument, translations: [Translation],
                audio: Bool = true) throws -> [URL] {
        let fm = FileManager.default
        let hour = hourFolder(meetingFolder)
        try fm.createDirectory(at: hour, withIntermediateDirectories: true)
        let stem = try stem(meetingFolder)
        var written: [URL] = []
        let transcript = hour.appendingPathComponent(Transcript.transcriptFileName(stem: stem))
        try Data(Transcript.render(document.lines).utf8).write(to: transcript, options: .atomic)
        written.append(transcript)
        for t in translations {
            let file = hour.appendingPathComponent(Transcript.translationFileName(stem: stem, language: t.language))
            try Data(t.text(of: document.lines).utf8).write(to: file, options: .atomic)
            written.append(file)
        }
        if audio {
            let source = meetingFolder.appendingPathComponent(MeetingFiles.audio)
            let target = hour.appendingPathComponent("\(stem).wav")
            if fm.fileExists(atPath: source.path) {
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.copyItem(at: source, to: target)            // a clone on APFS: no second copy of the bytes
                written.append(target)
            }
        }
        return written
    }

    /// The files of a meeting's export, as far as they exist: the transcript and translations, and the audio.
    func exported(_ meetingFolder: URL) -> (text: [URL], audio: URL?) {
        guard let stem = knownStem(meetingFolder) else { return ([], nil) }
        let hour = hourFolder(meetingFolder)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: hour.path)) ?? []
        let text = names.filter { $0.hasPrefix(stem + ".") && $0.hasSuffix(".txt") }.sorted()
            .map { hour.appendingPathComponent($0) }
        let wav = hour.appendingPathComponent("\(stem).wav")
        return (text, FileManager.default.fileExists(atPath: wav.path) ? wav : nil)
    }
}

/// Reads the names in a zip file, to check what the system's zip of a folder holds (Sharing.macZip).
enum ZipDirectory {
    /// The entry names of a zip's central directory (APPNOTE.TXT 4.3.12 and 4.3.16), or nil when it cannot be read.
    static func entryNames(_ url: URL) -> [String]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size >= 22 else { return nil }
        let tail = min(size, 65_557)
        guard (try? handle.seek(toOffset: size - tail)) != nil, let end = try? handle.readToEnd() else { return nil }
        let bytes = [UInt8](end)
        func u16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func u32(_ b: [UInt8], _ i: Int) -> Int { u16(b, i) | u16(b, i + 2) << 16 }
        guard let eocd = stride(from: bytes.count - 22, through: 0, by: -1).first(where: { u32(bytes, $0) == 0x0605_4B50 })
        else { return nil }
        let count = u16(bytes, eocd + 10), length = u32(bytes, eocd + 12), offset = u32(bytes, eocd + 16)
        guard offset != 0xFFFF_FFFF, (try? handle.seek(toOffset: UInt64(offset))) != nil,
              let data = try? handle.read(upToCount: length) else { return nil }
        let cd = [UInt8](data)
        var names: [String] = []
        var i = 0
        for _ in 0..<count {
            guard i + 46 <= cd.count, u32(cd, i) == 0x0201_4B50 else { return nil }
            let n = u16(cd, i + 28), extra = u16(cd, i + 30), comment = u16(cd, i + 32)
            guard i + 46 + n <= cd.count else { return nil }
            names.append(String(decoding: cd[(i + 46)..<(i + 46 + n)], as: UTF8.self))
            i += 46 + n + extra + comment
        }
        return names
    }
}
