import Foundation
import XCTest
import MTCoreKit
@testable import MeetingTranscriber

/// The pipeline with a fake engine: chunks, language tags, notes, checkpoints, the made-up line filter, resuming.
final class PipelineTests: XCTestCase {
    /// 2 s of silence, 6 s of "English", 2 s of silence, 6 s of "German", 3 s of silence.
    let meeting = Synth.silence(2) + Synth.tone(6, amplitude: 0.5) + Synth.silence(2) + Synth.tone(6, amplitude: 0.3)
        + Synth.silence(3)

    func pipeline(_ engine: FakeEngine, spoken: [String] = []) -> Pipeline {
        let settings = TranscribeSettings(spoken: spoken, granularity: "auto")
        return Pipeline(decoder: ChunkDecoder(engine: engine, detector: RMSVoiceDetector(), rules: TestFiles.rules,
                                              settings: settings), model: engine.model)
    }

    func testTheSpeechIsCutIntoChunksWithTheirLanguages() async throws {
        let engine = FakeEngine()
        let lines = try await pipeline(engine).run(MemoryAudio(meeting))
        XCTAssertEqual(Transcript.render(lines), "[00:00:01] [en] Hello there.\n[00:00:09] [de] Guten Tag.\n")
        XCTAssertEqual(lines.map(\.t), [1.6, 9.6])                       // the spans padded by 0.4 s
        XCTAssertEqual(lines.map(\.conf), [0.97, 0.9])
        XCTAssertEqual(engine.calls.decodes, 2)
    }

    func testOneLanguageSpokenIsForcedAndNotDetected() async throws {
        let engine = FakeEngine()
        let lines = try await pipeline(engine, spoken: ["de"]).run(MemoryAudio(meeting))
        XCTAssertEqual(engine.calls.detections, 0)
        XCTAssertEqual(lines.compactMap(\.lang), ["de", "de"])
        XCTAssertEqual(lines.map(\.conf), [1.0, 1.0])
    }

    func testTheDocumentHasTheEngineNoteAndThePausesInTimeOrder() async throws {
        let lines = try await pipeline(FakeEngine()).run(MemoryAudio(meeting))
        var phone = PhoneState(state: .transcribing, created: "2026-11-29T14:05:00+01:00", limitS: 14400)
        phone.pauses = [PhoneState.Pause(atS: 5, lengthS: 125, reason: .phoneCall)]
        phone.notes = [Transcript.appClosedNote(recordedS: 18)]
        let doc = Pipeline.document(lines: lines, phone: phone, device: "iPhone17,2", model: "fake-model",
                                    engine: "Fake 1.0")
        XCTAssertEqual(doc.source, "phone:iPhone17,2:audio.wav")
        XCTAssertEqual(doc.whisper, "fake-model")
        XCTAssertEqual(Transcript.render(doc.lines), """
            # Transcribed on the phone (iPhone17,2) with fake-model, Fake 1.0
            [00:00:01] [en] Hello there.
            # [00:00:05] Paused here for 2 min 5 s (phone call)
            [00:00:09] [de] Guten Tag.
            # [00:00:18] The recording stopped here: the app was closed

            """)
        // mt.py reads it back with the same lines (parse_transcript).
        XCTAssertEqual(Transcript.parse(Transcript.render(doc.lines)).count, doc.lines.count)
    }

    func testEveryChunkIsCheckpointedAndAResumedRunDecodesOnlyTheRest() async throws {
        final class Saved: @unchecked Sendable {
            let lock = NSLock()
            var items: [ChunkCheckpoint] = []
            func add(_ c: ChunkCheckpoint) { lock.lock(); items.append(c); lock.unlock() }
        }
        let saved = Saved()
        let first = try await pipeline(FakeEngine()).run(MemoryAudio(meeting), checkpoint: { saved.add($0) })
        XCTAssertEqual(saved.items.count, 2)
        XCTAssertEqual(saved.items.map(\.model), ["fake-model", "fake-model"])
        // Cut short after the first chunk: the second run keeps it and decodes the rest only.
        let engine = FakeEngine()
        let again = try await pipeline(engine).run(MemoryAudio(meeting), resume: [saved.items[0]])
        XCTAssertEqual(engine.calls.decodes, 1)
        XCTAssertEqual(Transcript.render(again), Transcript.render(first))
    }

    func testMadeUpLinesAreLeftOutWithANote() async throws {
        let engine = FakeEngine()
        engine.credits = true
        let lines = try await pipeline(engine).run(MemoryAudio(meeting))
        XCTAssertEqual(Transcript.render(lines), """
            [00:00:01] [en] Hello there.
            # [00:00:19] 1 line that Whisper makes up on noise (subtitle credits, outros said again and again) was left out

            """)
    }

    func testALoopSaidAgainIsMarkedDoubtfulAndKeptWithANote() async throws {
        // A phrase 3 times back to back is a loop (weight 2); the same words 8 s later add copy-short (1): doubtful.
        let engine = FakeEngine()
        engine.text = "Hello there, hello there, hello there."
        let lines = try await pipeline(engine).run(MemoryAudio(meeting))
        let spoken = lines.filter(\.isSpeech)
        XCTAssertEqual(spoken.map(\.doubt), [["loop"], ["loop", "copy-short"]])
        XCTAssertEqual(spoken.map(\.doubtful), [false, true])
        XCTAssertEqual(lines.last?.note, Transcript.doubtNote(count: 1))
        XCTAssertTrue(Transcript.render(lines)
            .contains("[00:00:09] [de] [doubtful: loop, copy-short] Hello there, hello there, hello there.\n"))
    }

    func testAFailedChunkIsANoteAndAllFailedIsAnError() async throws {
        let engine = FakeEngine()
        engine.failing = true
        do {
            _ = try await pipeline(engine).run(MemoryAudio(meeting))
            XCTFail("every chunk failed, yet no error")
        } catch {
            XCTAssertEqual(error as? PipelineError, .everyChunkFailed)
        }
        XCTAssertEqual(ChunkDecoder.failedNote(FakeFailure(), at: 16000).note,
                       "chunk failed (FakeFailure: the fake engine failed)")
        XCTAssertEqual(ChunkDecoder.failedNote(FakeFailure(), at: 16000).t, 1.0)
    }

    func testAResumedRunDecodesTheChunksThatFailedAgain() async throws {
        final class Saved: @unchecked Sendable {
            let lock = NSLock()
            var items: [ChunkCheckpoint] = []
            func add(_ c: ChunkCheckpoint) { lock.lock(); items.append(c); lock.unlock() }
        }
        // The run where every chunk failed: an error, and each chunk checkpointed with its failure note.
        let saved = Saved()
        let broken = FakeEngine()
        broken.failing = true
        do {
            _ = try await pipeline(broken).run(MemoryAudio(meeting), checkpoint: { saved.add($0) })
            XCTFail("every chunk failed, yet no error")
        } catch {
            XCTAssertEqual(error as? PipelineError, .everyChunkFailed)
        }
        XCTAssertEqual(saved.items.count, 2)
        XCTAssertTrue(saved.items.allSatisfy { Pipeline.isFailure($0.lines) })
        // Continue with the engine failing still: the failed chunks are decoded again, and it is an error again.
        let still = FakeEngine()
        still.failing = true
        do {
            _ = try await pipeline(still).run(MemoryAudio(meeting), resume: saved.items)
            XCTFail("every chunk failed again, yet no error")
        } catch {
            XCTAssertEqual(error as? PipelineError, .everyChunkFailed)
        }
        XCTAssertEqual(still.calls.decodes, 2)
        // Continue with a working engine: both chunks are decoded, as a run from the start decodes them.
        let full = try await pipeline(FakeEngine()).run(MemoryAudio(meeting))
        let engine = FakeEngine()
        let lines = try await pipeline(engine).run(MemoryAudio(meeting), resume: saved.items)
        XCTAssertEqual(engine.calls.decodes, 2)
        XCTAssertEqual(Transcript.render(lines), Transcript.render(full))
        // A failed chunk before a good one (a live chunk that failed in the foreground): its span is decoded again,
        // the good one is kept.
        let good = Saved()
        _ = try await pipeline(FakeEngine()).run(MemoryAudio(meeting), checkpoint: { good.add($0) })
        let mixed = [saved.items[0], good.items[1]]
        let again = FakeEngine()
        let resumed = try await pipeline(again).run(MemoryAudio(meeting), resume: mixed)
        XCTAssertEqual(again.calls.decodes, 1)
        XCTAssertEqual(Transcript.render(resumed), Transcript.render(full))
        // Only a single "chunk failed" note is a failure (mt.py's is_failure).
        XCTAssertFalse(Pipeline.isFailure(good.items[0].lines))
        XCTAssertFalse(Pipeline.isFailure([saved.items[0].lines[0], good.items[0].lines[0]]))
    }

    func testSilenceGivesTheNoSpeechNote() async throws {
        let lines = try await pipeline(FakeEngine()).run(MemoryAudio(Synth.silence(4)))
        XCTAssertEqual(Transcript.render(lines), "# [00:00:04] No speech was found in audio.wav\n")
    }

    func testTheNotRecognisedNoteIsReadBack() {
        XCTAssertEqual(Pipeline.unrecognisedSeconds(Transcript.notRecognisedNote(seconds: 6.4)), 6)
        XCTAssertNil(Pipeline.unrecognisedSeconds("decoded 90 % of the speech found"))
    }

    func testALongRecordingIsReadWindowByWindowWithoutLosingSpeech() throws {
        // Speech across a window's end is left to the next window, which starts where that speech starts (windows of
        // 4 s here, 600 s on the phone).
        let audio = MemoryAudio(Synth.silence(1) + Synth.tone(3, amplitude: 0.3) + Synth.silence(1))
        let spans = try SpeechSpans.find(in: audio, from: 0, options: Chunking.voiceDetection(.normal),
                                         detector: RMSVoiceDetector(), windowS: 4)
        XCTAssertEqual(spans, [SampleSpan(start: 9600, end: 70400)])
        // Speech longer than a window is cut at the window's end, as mt.py's speech_spans cuts it.
        let short = try SpeechSpans.find(in: audio, from: 0, options: Chunking.voiceDetection(.normal),
                                         detector: RMSVoiceDetector(), windowS: 2)
        XCTAssertEqual(short, [SampleSpan(start: 9600, end: 41600), SampleSpan(start: 41600, end: 70400)])
    }

    func testALongSpanIsSplitAtAPauseUnderThirtySeconds() {
        // 50 s of speech with a 0.5 s pause at 25 s: one span at normal (the pause is under 700 ms), so it is split there.
        let frame = 1600
        var active = [Bool](repeating: true, count: 500)
        for i in 250..<255 { active[i] = false }
        let spans = SpeechSpans.spans(active, frame: frame, total: 500 * frame, options: Chunking.voiceDetection(.normal))
        XCTAssertEqual(spans.count, 2)
        XCTAssertTrue(spans.allSatisfy { $0.end - $0.start <= 30 * 16000 })
        // The 0.5 s between them is shared out by the padding, half to each.
        XCTAssertEqual(spans, [SampleSpan(start: 0, end: 250 * frame + 4000), SampleSpan(start: 255 * frame - 4000, end: 500 * frame)])
    }
}
