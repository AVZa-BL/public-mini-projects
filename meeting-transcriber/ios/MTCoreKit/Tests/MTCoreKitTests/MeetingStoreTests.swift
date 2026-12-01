import Foundation
import XCTest
@testable import MTCoreKit

/// Folder and file names against mt.py's answers (core_vectors.json: data_folder, hour_stamp, claim_stem,
/// check_name), the name rule, and the phone.json, transcript.json and checkpoint files.
final class MeetingStoreTests: XCTestCase {
    let core = Fixtures.core

    func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mtcorekit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testDataFolderNames() {
        let vectors = core["data_folder"].array
        XCTAssertEqual(vectors.count, 7)
        for v in vectors {
            XCTAssertEqual(MeetingFolder.name(stamp: v["stamp"].string!, name: v["name"].string, number: v["n"].int!),
                           v["folder"].string, "\(v)")
        }
    }

    func testHourStamps() {
        for v in core["hour_stamp"].array {
            XCTAssertEqual(MeetingFolder.hourStamp(folderName: v["folder"].string!), v["hour"].string, "\(v)")
        }
        // strptime refuses these, and mt.py takes the current hour instead.
        for bad in ["20261322-140512", "20260230-140512", "20261122-246012", "weekly", "2026112-1405120"] {
            XCTAssertNil(MeetingFolder.hourStamp(folderName: bad), bad)
        }
        XCTAssertEqual(MeetingFolder.hourStamp(folderName: "20240229-235900"), "24-02-29 23")
        let date = Date(timeIntervalSince1970: 1_795_000_000)                   // 2026-11-18 11:06:40 UTC
        XCTAssertEqual(MeetingFolder.hourStamp(date, timeZone: TimeZone(identifier: "UTC")!), "26-11-18 11")
        XCTAssertEqual(MeetingFolder.stamp(date, timeZone: TimeZone(identifier: "UTC")!), "20261118-110640")
        XCTAssertEqual(MeetingFolder.timestamp(date, timeZone: TimeZone(identifier: "Europe/Berlin")!), "2026-11-18T12:06:40+01:00")
        XCTAssertEqual(MeetingFolder.timestamp(date, timeZone: TimeZone(identifier: "UTC")!), "2026-11-18T11:06:40+00:00")
    }

    func testClaimStem() {
        let vectors = core["claim_stem"].array
        XCTAssertEqual(vectors.count, 9)
        for v in vectors {
            XCTAssertEqual(MeetingFolder.claimStem(v["stem"].string!, existing: v["existing"].strings), v["result"].string, "\(v)")
        }
    }

    func testFolderNamesReadBack() {
        XCTAssertEqual(MeetingFolder.parse("20261129-140500-weekly call")?.name, "weekly call")
        XCTAssertEqual(MeetingFolder.parse("20261129-140500")?.name, "")
        XCTAssertEqual(MeetingFolder.parse("20261129-140500-recording-2")?.stamp, "20261129-140500")
        XCTAssertNil(MeetingFolder.parse("notes"))
        XCTAssertEqual(MeetingFolder.exportStem(folderName: "20261129-140500"), "recording")
        XCTAssertEqual(MeetingFolder.exportStem(folderName: "20261129-140500-Встреча"), "Встреча")
        XCTAssertEqual(MeetingFolder.zipName(folderName: "20261129-140500-weekly"), "20261129-140500-weekly.zip")
        XCTAssertEqual(Transcript.transcriptFileName(stem: "weekly"), "weekly.transcript.txt")
    }

    func testMtPysNameCheck() {
        let vectors = core["check_name"].array
        XCTAssertEqual(vectors.count, 10)
        for v in vectors { XCTAssertEqual(MeetingName.acceptedByMt(v["name"].string!), v["ok"].bool, "\(v)") }
    }

    func testThePhonesNameRuleIsStricterThanMtPys() {
        for good in ["weekly", "Встреча 2", "planning_Q4-2026", "会議", "मीटिंग", "", String(repeating: "x", count: 64)] {
            XCTAssertNil(MeetingName.problem(good), good)
            XCTAssertTrue(MeetingName.acceptedByMt(good), good)
        }
        for bad in ["a/b", "a:b", "a.b", "a?", "x\ty", String(repeating: "x", count: 65), "con", "LPT1", "Com9"] {
            XCTAssertNotNil(MeetingName.problem(bad), bad)
        }
        XCTAssertEqual(MeetingName.clean("  weekly \n"), "weekly")
    }

    func testPhoneJsonRoundTripAndTheFormatExample() throws {
        var state = PhoneState(state: .done, created: "2026-11-29T14:05:00+01:00", limitS: 14400, spoken: ["en", "ru"],
                               translateTo: ["English"])
        state.recordedS = 3601.5
        state.model = "openai_whisper-large-v3-v20240930_626MB"
        state.engine = "WhisperKit 1.1.1"
        state.pauses = [PhoneState.Pause(atS: 1200, lengthS: 125, reason: .phoneCall)]
        state.mic = PhoneState.Mic(source: "measurement", voiceProcessing: false, route: "Built-in Microphone")
        state.jobs = [PhoneState.Job(started: "2026-11-29T15:05:12+01:00", model: "openai_whisper-large-v3-v20240930_626MB",
                                     audioS: 3601.5, procS: 610.2, thermalMax: "fair")]
        let data = try MeetingStore.encoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(PhoneState.self, from: data), state)
        // The recording's notes go with it; a file without them reads as none.
        var noted = state
        noted.notes = ["[00:20:00] The microphone changed to Headset Microphone"]
        XCTAssertEqual(try JSONDecoder().decode(PhoneState.self, from: MeetingStore.encoder().encode(noted)), noted)
        // FORMAT.md's example reads as the same state (its rtf is the rounded 0.17).
        let example = """
            {"schema": 1, "state": "done",
             "created": "2026-11-29T14:05:00+01:00", "recorded_s": 3601.5, "limit_s": 14400,
             "spoken": ["en", "ru"], "granularity": "auto", "translate_to": ["English"],
             "model": "openai_whisper-large-v3-v20240930_626MB", "engine": "WhisperKit 1.1.1", "live": false,
             "pauses": [{"at_s": 1200.0, "length_s": 125.0, "reason": "phone call"}],
             "mic": {"source": "measurement", "voice_processing": false, "route": "Built-in Microphone"},
             "jobs": [{"started": "2026-11-29T15:05:12+01:00", "model": "openai_whisper-large-v3-v20240930_626MB",
                       "audio_s": 3601.5, "proc_s": 610.2, "rtf": 0.17, "thermal_max": "fair"}]}
            """
        var read = try JSONDecoder().decode(PhoneState.self, from: Data(example.utf8))
        XCTAssertEqual(read.jobs[0].rtf, 0.17)
        read.jobs[0].rtf = state.jobs[0].rtf
        XCTAssertEqual(read, state)
        // A file with only the state still reads.
        XCTAssertEqual(try JSONDecoder().decode(PhoneState.self, from: Data(#"{"state":"recording"}"#.utf8)).limitS, 14400)
    }

    func testTranscriptJsonHasMtPysShape() throws {
        let doc = TranscriptDocument(source: TranscriptDocument.phoneSource(device: "iPhone17,2"),
                                     whisper: "openai_whisper-large-v3-v20240930_626MB", lines: [
                                         .note("Transcribed on the phone (iPhone17,2) with openai_whisper-large-v3-v20240930_626MB, WhisperKit 1.1.1", at: nil),
                                         TranscriptLine(t: 4.1, end: 8.9, lang: "en", conf: 0.98, text: "Let's start with the budget."),
                                         TranscriptLine(t: 9.4, end: 14.0, lang: "de", conf: 0.41, text: "Danke, das passt.", guess: true),
                                     ])
        let folder = try temporaryFolder()
        let store = MeetingStore(data: folder)
        XCTAssertFalse(store.hasTranscript(folder))
        try store.writeTranscript(doc, to: folder)
        XCTAssertTrue(store.hasTranscript(folder))
        XCTAssertEqual(try store.readTranscript(folder), doc)
        let raw = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: folder.appendingPathComponent("transcript.json")))
        XCTAssertEqual(raw["source"], "phone:iPhone17,2:audio.wav")
        XCTAssertEqual(raw["translations"], .object([:]))
        XCTAssertEqual(raw["lines"][0], .object(["t": .null, "note": .string(doc.lines[0].note!)]))
        XCTAssertEqual(raw["lines"][2]["guess"], .bool(true))
        XCTAssertEqual(Set(raw.object.keys), ["source", "whisper", "lines", "translations"])
    }

    func testCheckpointsAreKeptPerModel() throws {
        let folder = try temporaryFolder()
        let store = MeetingStore(data: folder)
        var made = TranscriptLine(t: 31, end: 59, lang: "ru", conf: 0.9, text: "Продолжение следует...")
        made.madeUp = "a video's outro or channel plug"
        let first = ChunkCheckpoint(a: 0, b: 480_000, model: "openai_whisper-base",
                                    lines: [TranscriptLine(t: 0.5, end: 2, lang: "en", conf: 0.98, text: "Hello.")])
        let second = ChunkCheckpoint(a: 480_000, b: 960_000, model: "openai_whisper-base", lines: [made])
        let other = ChunkCheckpoint(a: 960_000, b: 1_000_000, model: "openai_whisper-tiny", lines: [])
        for c in [second, other, first] { try store.writeCheckpoint(c, in: folder) }
        try Data("{".utf8).write(to: folder.appendingPathComponent("checkpoint/5-6.json"))
        XCTAssertEqual(store.checkpoints(in: folder, model: "openai_whisper-base"), [first, second])
        XCTAssertEqual(store.checkpoints(in: folder, model: "openai_whisper-tiny"), [other])
        XCTAssertEqual(store.checkpoints(in: folder, model: "openai_whisper-base")[1].lines[0].madeUp, made.madeUp)
        XCTAssertEqual(ChunkCheckpoint.span(fileName: "480000-960000.json"), SampleSpan(start: 480_000, end: 960_000))
        XCTAssertNil(ChunkCheckpoint.span(fileName: "x-1.json"))
        try store.removeCheckpoints(in: folder)
        XCTAssertEqual(store.checkpoints(in: folder, model: "openai_whisper-base"), [])
    }

    func testFoldersOfOneSecondAreNumberedAsMtPyNumbersThem() throws {
        let store = MeetingStore(data: try temporaryFolder().appendingPathComponent("data"))
        let date = Date(timeIntervalSince1970: 1_795_000_000)
        let utc = TimeZone(identifier: "UTC")!
        let names = try [("weekly"), ("weekly"), (""), (""), ("weekly")].map {
            try store.makeFolder(name: $0, date: date, timeZone: utc).lastPathComponent
        }
        XCTAssertEqual(names, ["20261118-110640-weekly", "20261118-110640-weekly-2", "20261118-110640",
                               "20261118-110640-recording-2", "20261118-110640-weekly-3"])
        try FileManager.default.createDirectory(at: store.data.appendingPathComponent("not a meeting"), withIntermediateDirectories: true)
        let later = try store.makeFolder(name: "later", date: date.addingTimeInterval(60), timeZone: utc)
        XCTAssertEqual(try store.folders().first, later)
        XCTAssertEqual(try store.folders().count, 6)
    }

    func testARecordingCutShortIsRepairedAtStartUp() throws {
        let store = MeetingStore(data: try temporaryFolder())
        let cut = try store.makeFolder(name: "cut")
        try store.writePhone(PhoneState(state: .recording, created: "2026-11-29T14:05:00+01:00", limitS: 14400), to: cut)
        try (WavHeader.make(dataBytes: 0) + Data(count: 64_001)).write(to: cut.appendingPathComponent("audio.wav"))
        let done = try store.makeFolder(name: "done")
        try store.writePhone(PhoneState(state: .done, created: "2026-11-29T15:05:00+01:00", limitS: 14400), to: done)
        try (WavHeader.make(dataBytes: 0) + Data(count: 100)).write(to: done.appendingPathComponent("audio.wav"))
        let repaired = store.repairInterrupted()
        XCTAssertEqual(repaired.map(\.folder), [cut])
        XCTAssertEqual(repaired.first?.seconds, 2.0)
        let audio = try Data(contentsOf: cut.appendingPathComponent("audio.wav"))
        XCTAssertEqual(WavHeader.parse(audio)?.dataBytes, 64_000)
        XCTAssertEqual(audio.count, 44 + 64_000)
        XCTAssertEqual(WavHeader.parse(try Data(contentsOf: done.appendingPathComponent("audio.wav")))?.dataBytes, 0)
    }
}
