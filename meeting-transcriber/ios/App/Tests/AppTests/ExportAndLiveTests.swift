import Foundation
import XCTest
import MTCoreKit
@testable import MeetingTranscriber

/// The export folder (the Mac app's layout), translation files, the live track and the model files on disk.
final class ExportAndLiveTests: XCTestCase {
    func paths() throws -> AppPaths {
        let root = try TestFiles.temporaryFolder()
        return AppPaths(documents: root.appendingPathComponent("Documents"), support: root.appendingPathComponent("Support"))
    }

    func document() -> TranscriptDocument {
        TranscriptDocument(source: "phone:iPhone17,2:audio.wav", whisper: "fake-model", lines: [
            .note("Transcribed on the phone (iPhone17,2) with fake-model, Fake 1.0", at: nil),
            TranscriptLine(t: 1.6, end: 8.4, lang: "en", conf: 0.97, text: "Hello there."),
            TranscriptLine(t: 9.6, end: 16.4, lang: "cy", conf: 0.9, text: "Bore da."),
        ])
    }

    func testTheExportHasTheMacAppsLayoutAndAStemPerMeeting() throws {
        let paths = try paths()
        let store = MeetingStore(data: paths.data)
        let date = ISO8601DateFormatter().date(from: "2026-11-22T14:05:12Z")!
        let utc = TimeZone(identifier: "UTC")!
        let first = try store.makeFolder(name: nil, date: date, timeZone: utc)
        let second = try store.makeFolder(name: nil, date: date.addingTimeInterval(60), timeZone: utc)
        try Data(WavHeader.make(dataBytes: 0)).write(to: first.appendingPathComponent(MeetingFiles.audio))
        let exporter = Exporter(paths: paths)
        let english = Translation(language: "English", texts: [nil, nil, nil], untranslated: ["Welsh": 1])
        let written = try exporter.export(first, document: document(), translations: [english])
        let hour = paths.exports.appendingPathComponent("26-11-22 14")
        XCTAssertEqual(written.map(\.lastPathComponent), ["recording.transcript.txt", "recording.English.txt", "recording.wav"])
        XCTAssertTrue(written.allSatisfy { $0.deletingLastPathComponent().path == hour.path })
        XCTAssertEqual(try String(contentsOf: hour.appendingPathComponent("recording.transcript.txt"), encoding: .utf8), """
            # Transcribed on the phone (iPhone17,2) with fake-model, Fake 1.0
            [00:00:01] [en] Hello there.
            [00:00:09] [cy] Bore da.

            """)
        XCTAssertEqual(try String(contentsOf: hour.appendingPathComponent("recording.English.txt"), encoding: .utf8), """
            # 1 line in Welsh was not translated: not available on this iPhone
            # Transcribed on the phone (iPhone17,2) with fake-model, Fake 1.0
            [00:00:01] [en] Hello there.
            [00:00:09] [cy] Bore da.

            """)
        // Another meeting of the same hour takes the next stem; exporting the first again keeps its own.
        XCTAssertEqual(try exporter.export(second, document: document(), translations: [], audio: false)
            .map(\.lastPathComponent), ["recording-2.transcript.txt"])
        XCTAssertEqual(try exporter.stem(first), "recording")
        XCTAssertEqual(exporter.exported(first).text.map(\.lastPathComponent),
                       ["recording.English.txt", "recording.transcript.txt"])
        XCTAssertEqual(exporter.exported(first).audio?.lastPathComponent, "recording.wav")
    }

    func testTwoMeetingsOfAnHourGetTwoStemsBeforeEitherIsExported() throws {
        let paths = try paths()
        let store = MeetingStore(data: paths.data)
        let date = ISO8601DateFormatter().date(from: "2026-11-22T09:10:00Z")!
        let utc = TimeZone(identifier: "UTC")!
        let first = try store.makeFolder(name: nil, date: date, timeZone: utc)
        let second = try store.makeFolder(name: nil, date: date.addingTimeInterval(600), timeZone: utc)
        let other = try store.makeFolder(name: nil, date: date.addingTimeInterval(3600), timeZone: utc)
        let exporter = Exporter(paths: paths)
        XCTAssertNil(exporter.knownStem(first))
        XCTAssertEqual(try exporter.stem(first), "recording")
        XCTAssertEqual(try exporter.stem(second), "recording-2")
        XCTAssertEqual(try exporter.stem(other), "recording")                // another hour
        XCTAssertEqual(try exporter.stem(first), "recording")
        XCTAssertEqual(exporter.knownStem(second), "recording-2")
    }

    func testATranslationReplacesTheSpeechAndKeepsTheNotesAndTags() {
        let t = Translation(language: "German", texts: [nil, "Hallo.", nil], untranslated: [:])
        XCTAssertEqual(t.text(of: document().lines), """
            # Transcribed on the phone (iPhone17,2) with fake-model, Fake 1.0
            [00:00:01] [en] Hallo.
            [00:00:09] [cy] Bore da.

            """)
    }

    func testTheLiveTrackClosesAChunkOncePauseFollowsAndHoldsAShortOne() throws {
        let track = LiveTrack(granularity: .normal)
        let detector = RMSVoiceDetector()
        track.feed(Synth.silence(1) + Synth.tone(6, amplitude: 0.3))
        XCTAssertEqual(try track.cut(final: false, detector: detector), 0)       // the speech has not ended
        track.feed(Synth.silence(2))
        XCTAssertEqual(try track.cut(final: false, detector: detector), 1)
        let next = try XCTUnwrap(track.next())
        XCTAssertEqual(next.span, SampleSpan(start: 9600, end: 118400))
        XCTAssertEqual(next.samples.count, 118400 - 9600)
        track.done(next.span)
        XCTAssertNil(track.next())
        // A short answer is held back while the silence after it is short, and closed by the final cut.
        track.feed(Synth.tone(1, amplitude: 0.3) + Synth.silence(1.5))
        XCTAssertEqual(try track.cut(final: false, detector: detector), 0)
        XCTAssertEqual(try track.cut(final: true, detector: detector), 1)
        XCTAssertEqual(track.backlogS, Double(16000 * 115 / 10 - 118400) / 16000, accuracy: 1e-9)
    }

    func testTheLiveWorkerCheckpointsWhatItDecodesAndTheJobDoesTheTail() async throws {
        let paths = try paths()
        let store = MeetingStore(data: paths.data)
        let folder = try store.makeFolder(name: "weekly")
        let engine = FakeEngine()
        let decoder = ChunkDecoder(engine: engine, detector: RMSVoiceDetector(), rules: TestFiles.rules,
                                   settings: TranscribeSettings(spoken: [], granularity: "auto"))
        final class Shown: @unchecked Sendable {
            let lock = NSLock()
            var last: LiveUpdate?
            func set(_ u: LiveUpdate) { lock.lock(); last = u; lock.unlock() }
            var lines: Int { lock.lock(); defer { lock.unlock() }; return last?.lines.count ?? 0 }
        }
        let shown = Shown()
        let run = LiveRun()
        let track = LiveTrack(granularity: decoder.settings.granularity)
        let worker = LiveWorker(track: track, decoder: decoder, model: engine.model, store: store, folder: folder,
                                publish: { shown.set($0) }, ended: { run.end($0) })
        let audio = Synth.silence(2) + Synth.tone(6, amplitude: 0.5) + Synth.silence(2) + Synth.tone(6, amplitude: 0.3)
            + Synth.silence(3)
        track.feed(Array(audio[0..<(11 * 16000)]))                         // the first chunk is closed, not the second
        worker.start()
        for _ in 0..<100 where shown.lines < 1 { try await Task.sleep(nanoseconds: 50_000_000) }
        await worker.stop()
        XCTAssertEqual(shown.lines, 1)
        XCTAssertNil(run.state.reason)
        let saved = store.checkpoints(in: folder, model: engine.model)
        XCTAssertEqual(saved.map(\.a), [25600])
        // After Stop the job keeps the live chunk and decodes the rest of the recording.
        let job = FakeEngine()
        let pipeline = Pipeline(decoder: ChunkDecoder(engine: job, detector: RMSVoiceDetector(), rules: TestFiles.rules,
                                                      settings: decoder.settings), model: engine.model)
        let lines = try await pipeline.run(MemoryAudio(audio), resume: saved)
        XCTAssertEqual(job.calls.decodes, 1)
        XCTAssertEqual(Transcript.render(lines), "[00:00:01] [en] Hello there.\n[00:00:09] [de] Guten Tag.\n")
    }

    func testARenamedMeetingKeepsItsStemSoDeleteRemovesItsFilesAndShareCopies() throws {
        let paths = try paths()
        let store = MeetingStore(data: paths.data)
        let date = ISO8601DateFormatter().date(from: "2026-11-22T14:05:12Z")!
        let old = try store.makeFolder(name: "weekly", date: date, timeZone: TimeZone(identifier: "UTC")!)
        try Data(WavHeader.make(dataBytes: 0)).write(to: old.appendingPathComponent(MeetingFiles.audio))
        let exporter = Exporter(paths: paths)
        let german = Translation(language: "German", texts: [nil, nil, nil], untranslated: [:])
        let written = try exporter.export(old, document: document(), translations: [german])
        XCTAssertEqual(written.map(\.lastPathComponent), ["weekly.transcript.txt", "weekly.German.txt", "weekly.wav"])
        // The share menu's copies (MeetingView): the audio, the smaller copy, the zip for the Mac app.
        try FileManager.default.createDirectory(at: paths.share, withIntermediateDirectories: true)
        for name in ["weekly.wav", "weekly.m4a", MeetingFolder.zipName(folderName: old.lastPathComponent)] {
            XCTAssertTrue(FileManager.default.createFile(atPath: paths.share.appendingPathComponent(name).path, contents: Data()))
        }
        XCTAssertEqual(exporter.shareCopies(old).map(\.lastPathComponent).sorted(),
                       ["20261122-140512-weekly.zip", "weekly.m4a", "weekly.wav"])
        // AppModel.rename: the folder is moved and the stem goes with it; the zip named after the old folder goes.
        let stamp = try XCTUnwrap(MeetingFolder.parse(old.lastPathComponent)).stamp
        let renamed = paths.data.appendingPathComponent(MeetingFolder.name(stamp: stamp, name: "Board"), isDirectory: true)
        try FileManager.default.moveItem(at: old, to: renamed)
        exporter.move(from: old, to: renamed)
        XCTAssertNil(exporter.knownStem(old))
        XCTAssertEqual(exporter.knownStem(renamed), "weekly")
        let found = exporter.exported(renamed)
        XCTAssertEqual(found.text + [found.audio].compactMap { $0 }, [written[1], written[0], written[2]])
        XCTAssertEqual(exporter.shareCopies(renamed).map(\.lastPathComponent).sorted(), ["weekly.m4a", "weekly.wav"])
        // A second export replaces the same files.
        XCTAssertEqual(try exporter.export(renamed, document: document(), translations: [], audio: false), [written[0]])
        // AppModel.delete: the exported files and the share copies go; nothing of the meeting is left.
        for url in found.text + [found.audio].compactMap({ $0 }) + exporter.shareCopies(renamed) {
            try FileManager.default.removeItem(at: url)
        }
        exporter.forget(renamed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: exporter.hourFolder(renamed).path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: paths.share.path), [])
        XCTAssertNil(exporter.knownStem(renamed))
    }

    /// The live worker on the 19 s meeting of PipelineTests, with what it showed and why it ended.
    final class LiveRun: @unchecked Sendable {
        let lock = NSLock()
        var shown = 0
        var reason: String?
        func show(_ u: LiveUpdate) { lock.lock(); shown = u.lines.count; lock.unlock() }
        func end(_ r: String) { lock.lock(); if reason == nil { reason = r } else { reason! += " / again: " + r }; lock.unlock() }
        var state: (shown: Int, reason: String?) { lock.lock(); defer { lock.unlock() }; return (shown, reason) }
    }

    static let meeting = Synth.silence(2) + Synth.tone(6, amplitude: 0.5) + Synth.silence(2) + Synth.tone(6, amplitude: 0.3)
        + Synth.silence(3)

    func jobLines(_ resume: [ChunkCheckpoint], decodes: Int, file: StaticString = #filePath, line: UInt = #line)
        async throws -> String {
        let job = FakeEngine()
        let pipeline = Pipeline(decoder: ChunkDecoder(engine: job, detector: RMSVoiceDetector(), rules: TestFiles.rules,
                                                      settings: TranscribeSettings(spoken: [], granularity: "auto")),
                                model: job.model)
        let lines = try await pipeline.run(MemoryAudio(Self.meeting), resume: resume)
        XCTAssertEqual(job.calls.decodes, decodes, file: file, line: line)
        return Transcript.render(lines)
    }

    func testACheckpointThatCannotBeWrittenEndsLiveAndTheJobDecodesTheRest() async throws {
        let paths = try paths()
        let store = MeetingStore(data: paths.data)
        let folder = try store.makeFolder(name: "weekly")
        let engine = FakeEngine()
        let settings = TranscribeSettings(spoken: [], granularity: "auto")
        let decoder = ChunkDecoder(engine: engine, detector: RMSVoiceDetector(), rules: TestFiles.rules, settings: settings)
        // The live chunks, as the worker's track cuts them.
        let probe = LiveTrack(granularity: settings.granularity)
        probe.feed(Self.meeting)
        try probe.cut(final: false, detector: RMSVoiceDetector())
        let spans = probe.pending
        XCTAssertEqual(spans.count, 2)
        // The second chunk's checkpoint cannot be written: a folder with a file in it stands where its file goes.
        let blocked = folder.appendingPathComponent(MeetingFiles.checkpoint, isDirectory: true)
            .appendingPathComponent(ChunkCheckpoint(a: spans[1].start, b: spans[1].end, model: "", lines: []).fileName)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: blocked.appendingPathComponent("x").path, contents: Data()))
        let run = LiveRun()
        let track = LiveTrack(granularity: settings.granularity)
        let worker = LiveWorker(track: track, decoder: decoder, model: engine.model, store: store, folder: folder,
                                publish: { run.show($0) }, ended: { run.end($0) })
        track.feed(Self.meeting)
        worker.start()
        for _ in 0..<100 where run.state.reason == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        await worker.stop()
        XCTAssertEqual(run.state.reason?.hasPrefix("the live transcript could not be saved"), true, "\(run.state)")
        XCTAssertEqual(run.state.shown, 1)
        XCTAssertEqual(engine.calls.decodes, 2)
        // What is kept is the run of checkpoints from the first chunk, without a gap.
        let saved = store.checkpoints(in: folder, model: engine.model)
        XCTAssertEqual(saved.map { SampleSpan(start: $0.a, end: $0.b) }, [spans[0]])
        // The track takes no more audio and holds none.
        let fed = track.fed
        track.feed(Synth.tone(5, amplitude: 0.5))
        XCTAssertEqual(track.fed, fed)
        XCTAssertNil(track.next()?.span)
        // The job keeps the first chunk and decodes everything after it.
        let lines = try await jobLines(saved, decodes: 1)
        XCTAssertEqual(lines, "[00:00:01] [en] Hello there.\n[00:00:09] [de] Guten Tag.\n")
    }

    func testAFailureInTheBackgroundEndsLiveAndLeavesTheChunkToTheJob() async throws {
        let paths = try paths()
        let store = MeetingStore(data: paths.data)
        let folder = try store.makeFolder(name: "weekly")
        let engine = FakeEngine()
        engine.failing = true
        let decoder = ChunkDecoder(engine: engine, detector: RMSVoiceDetector(), rules: TestFiles.rules,
                                   settings: TranscribeSettings(spoken: [], granularity: "auto"))
        let run = LiveRun()
        let track = LiveTrack(granularity: decoder.settings.granularity)
        let worker = LiveWorker(track: track, decoder: decoder, model: engine.model, store: store, folder: folder,
                                publish: { run.show($0) }, ended: { run.end($0) })
        worker.setBackground(true)
        track.feed(Self.meeting)
        worker.start()
        for _ in 0..<100 where run.state.reason == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        await worker.stop()
        XCTAssertEqual(run.state.reason?.hasPrefix("a chunk could not be decoded in the background"), true, "\(run.state)")
        XCTAssertEqual(run.state.shown, 0)
        XCTAssertEqual(engine.calls.decodes, 1)                            // nothing after the failed chunk
        XCTAssertEqual(store.checkpoints(in: folder, model: engine.model), [])
        // The audio is let go, and none is taken in from now on (it is in audio.wav).
        let fed = track.fed
        track.feed(Synth.tone(5, amplitude: 0.5))
        XCTAssertEqual(track.fed, fed)
        XCTAssertNil(track.next()?.span)
        let lines = try await jobLines([], decodes: 2)
        XCTAssertEqual(lines, "[00:00:01] [en] Hello there.\n[00:00:09] [de] Guten Tag.\n")
    }

    func testAFailureInTheForegroundIsANoteThatTheJobDecodesAgain() async throws {
        let paths = try paths()
        let store = MeetingStore(data: paths.data)
        let folder = try store.makeFolder(name: "weekly")
        let engine = FakeEngine()
        engine.failing = true
        let decoder = ChunkDecoder(engine: engine, detector: RMSVoiceDetector(), rules: TestFiles.rules,
                                   settings: TranscribeSettings(spoken: [], granularity: "auto"))
        let run = LiveRun()
        let track = LiveTrack(granularity: decoder.settings.granularity)
        let worker = LiveWorker(track: track, decoder: decoder, model: engine.model, store: store, folder: folder,
                                publish: { run.show($0) }, ended: { run.end($0) })
        track.feed(Self.meeting)
        worker.start()
        for _ in 0..<100 where store.checkpoints(in: folder, model: engine.model).count < 2 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        await worker.stop()
        XCTAssertNil(run.state.reason)
        let saved = store.checkpoints(in: folder, model: engine.model)
        XCTAssertEqual(saved.count, 2)
        XCTAssertTrue(saved.allSatisfy { Pipeline.isFailure($0.lines) })
        // The job decodes the failed chunks again (mt.py's Checkpoint.resume drops them).
        let lines = try await jobLines(saved, decodes: 2)
        XCTAssertEqual(lines, "[00:00:01] [en] Hello there.\n[00:00:09] [de] Guten Tag.\n")
    }

    func testTheCatalogueGivesEveryModelItsPinnedTokenizer() throws {
        let root = try TestFiles.temporaryFolder()
        let files = try ModelFiles(catalogueData: Data(contentsOf: TestFiles.catalogue), root: root)
        XCTAssertEqual(files.tokenizers.count, 4)
        let tiny = try XCTUnwrap(files.catalogue.model("openai_whisper-tiny"))
        let items = try files.items(tiny)
        XCTAssertEqual(items.count, tiny.files.count + 2)
        XCTAssertEqual(items.last?.source.absoluteString, "https://huggingface.co/openai/whisper-tiny/resolve/"
            + "169d4a4341b33bc18d8881c4b69c2e104e1cc0af/tokenizer_config.json")
        XCTAssertEqual(files.tokenizers["openai_whisper-large-v3-v20240930_626MB"]?.repo, "openai/whisper-large-v3")
        XCTAssertEqual(files.totalBytes(tiny), tiny.bytes + 2_480_466 + 282_683)
        XCTAssertEqual(files.remainingBytes(tiny), files.totalBytes(tiny))
        XCTAssertFalse(files.isInstalled(tiny))
        // Every file there in full: each is hashed once; a wrong one is deleted.
        let fakeHash: [String: String] = Dictionary(uniqueKeysWithValues: items.map { ($0.file.path, $0.file.sha256) })
        for item in items {
            let url = files.folder(tiny.id).appendingPathComponent(item.file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(item.file.size))
            try handle.close()
        }
        let broken = "tokenizer.json"
        let damaged = try files.verify(tiny) { url in
            let path = String(url.path.dropFirst(files.folder(tiny.id).path.count + 1))
            return path == broken ? String(repeating: "0", count: 64) : fakeHash[path]!
        }
        XCTAssertEqual(damaged, [broken])
        XCTAssertEqual(files.plan(tiny), [.download(items.first { $0.file.path == broken }!.file, have: 0)])
        XCTAssertEqual(files.installed, [])
    }
}
