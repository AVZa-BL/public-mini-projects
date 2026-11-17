import Foundation
import XCTest
@testable import MTCoreKit

/// The transcript text against mt.py's answers (core_vectors.json): fmt, parse_transcript, render, round trips,
/// notes, segment lines, translation file names.
final class TranscriptFormatTests: XCTestCase {
    let core = Fixtures.core

    func testTheLinePatternsAreTheOnesPortedByHand() {
        let k = core["constants"]
        XCTAssertEqual(k["transcript_line"].string, #"^\[(\d+):(\d\d):(\d\d)\] \[([^\]?\s]+)(\?)?\] (?:<([^<>]+)> )?"#
                       + #"(\[doubtful(?:: ([a-z][a-z-]*(?:, [a-z][a-z-]*)*))?\] )?(.*)$"#)
        XCTAssertEqual(k["doubt_mark"].string, Doubt.mark)
        XCTAssertEqual(k["note_line"].string, #"^# (?:\[(\d+):(\d\d):(\d\d)\] )?(.*)$"#)
        assertSameText(k["zwsp"].string, Transcript.zwsp)
        XCTAssertEqual(k["low_conf"].double, Transcript.lowConf)
        XCTAssertEqual(k["rate"].int, Transcript.rate)
    }

    func testNoteTemplatesAreMtPys() {
        let t = core["constants"]["note_templates"]
        XCTAssertEqual(t["not_recognised"].string?.replacingOccurrences(of: "{s}", with: "6"),
                       Transcript.notRecognisedNote(seconds: 6))
        XCTAssertEqual(t["chunk_failed"].string?.replacingOccurrences(of: "{error}", with: "ValueError: bad"),
                       Transcript.chunkFailedNote(error: "ValueError: bad"))
        XCTAssertEqual(t["coverage"].string?.replacingOccurrences(of: "{percent}", with: "90")
                        .replacingOccurrences(of: "{s}", with: "10"),
                       Transcript.coverageNote(speechS: 100, unrecognisedS: 10))
        // round() as Python rounds: 2.5 s -> 2, 3.5 s -> 4.
        XCTAssertEqual(Transcript.notRecognisedNote(seconds: 2.5), "speech not recognised for 2 s")
        XCTAssertEqual(Transcript.notRecognisedNote(seconds: 3.5), "speech not recognised for 4 s")
    }

    func testHms() {
        for v in core["hms"].array {
            XCTAssertEqual(Transcript.hms(v["seconds"].double!), v["text"].string, "\(v)")
        }
    }

    func testFmt() {
        let vectors = core["fmt"].array
        XCTAssertEqual(vectors.count, 25)
        for v in vectors {
            assertSameText(Transcript.format(line(from: v["line"]), text: v["text"].string), v["out"].string, "\(v)")
        }
    }

    func testParseTranscript() {
        let vectors = core["parse_transcript"].array
        XCTAssertEqual(vectors.count, 7)
        for v in vectors {
            let got = JSONValue.array(Transcript.parse(v["text"].string!).map(pyDict))
            XCTAssertEqual(got, v["lines"], "\(v["text"])")
        }
    }

    func testRender() {
        for v in core["render"].array {
            let lines = v["lines"].array.map(line(from:))
            let texts: [String?]? = v["texts"].isNull ? nil : v["texts"].array.map(\.string)
            assertSameText(Transcript.render(lines, texts: texts), v["out"].string, "\(v)")
        }
        // mt.py's `texts or [None] * n`: an empty list of texts writes the lines' own texts, as no list does.
        let one = Transcript.parse("[00:00:01] [en] own\n")
        XCTAssertEqual(Transcript.render(one, texts: []), "[00:00:01] [en] own\n")
    }

    func testRoundTripVectorsComeBackByteForByte() {
        let vectors = core["round_trip"].array
        XCTAssertEqual(vectors.count, 3)
        for v in vectors {
            let text = v["text"].string!
            XCTAssertEqual(Array(Transcript.render(Transcript.parse(text)).utf8), Array(text.utf8))
        }
    }

    func testRoundTripOfPhoneLines() {
        // What the phone writes: an untimed engine note, a timed note, a guess, a ZWSP line, Chinese, over 100 h, a
        // pause with its cause, the made-up note.
        let lines: [TranscriptLine] = [
            .note(Transcript.engineNote(device: "iPhone17,2", model: "openai_whisper-base", engine: "WhisperKit 1.1.1"),
                  at: nil),
            TranscriptLine(t: 4.12, end: 8.9, lang: "en", conf: 0.98, text: "Let's start."),
            TranscriptLine(t: 9.4, lang: "de", conf: 0.41, text: "Danke."),
            TranscriptLine(t: 10, lang: "fr", conf: 0.91, text: "Bonjour.", guess: true),
            TranscriptLine(t: 12, lang: "en", conf: 0.9, text: "<laughs> fine"),
            TranscriptLine(t: 15, lang: "zh", conf: 0.8, text: "谢谢大家。"),
        ] + Transcript.headerNotes([Transcript.pauseNote(recordedS: 1200, pausedS: 125, reason: .phoneCall)]) + [
            TranscriptLine(t: 360_001.7, lang: "ru", conf: 0.88, text: "Хорошо."),
            .note(Transcript.madeUpNote(count: 3), at: nil),
        ]
        let text = Transcript.render(lines)
        XCTAssertEqual(text, """
            # Transcribed on the phone (iPhone17,2) with openai_whisper-base, WhisperKit 1.1.1
            [00:00:04] [en] Let's start.
            [00:00:09] [de?] Danke.
            [00:00:10] [fr?] Bonjour.
            [00:00:12] [en] \u{200B}<laughs> fine
            [00:00:15] [zh] 谢谢大家。
            # [00:20:00] Paused here for 2 min 5 s (phone call)
            [100:00:01] [ru] Хорошо.
            # 3 lines that Whisper makes up on noise (subtitle credits, outros said again and again) were left out

            """)
        let again = Transcript.parse(text)
        XCTAssertEqual(Array(Transcript.render(again).utf8), Array(text.utf8))
        XCTAssertEqual(again[4].text, "<laughs> fine")              // the ZWSP is read back off
        XCTAssertNil(again[4].speaker)
        XCTAssertEqual(again[2].conf, 0.0)                          // [de?]
        XCTAssertEqual(again[6].t, 1200)
    }

    func testTranscriptJsonLinesRoundTrip() throws {
        let lines: [TranscriptLine] = [
            .note("Transcribed on the phone", at: nil),
            .note("Paused here for 2 s", at: 65),
            TranscriptLine(t: 4.12, end: 8.9, lang: "en", conf: 0.98, text: "Let's start with the budget."),
            TranscriptLine(t: 9.4, end: 14.0, lang: "de", conf: 0.41, text: "Danke, das passt.", guess: true),
        ]
        let data = try JSONEncoder().encode(lines)
        let decoded = try JSONDecoder().decode([TranscriptLine].self, from: data)
        XCTAssertEqual(decoded, lines)
        let raw = try JSONDecoder().decode(JSONValue.self, from: data).array
        XCTAssertEqual(raw[0], .object(["t": .null, "note": .string("Transcribed on the phone")]))
        XCTAssertEqual(raw[2], .object(["t": .number(4.12), "end": .number(8.9), "lang": .string("en"),
                                        "conf": .number(0.98), "text": .string("Let's start with the budget.")]))
        XCTAssertEqual(raw[3]["guess"], .bool(true))
        XCTAssertTrue(raw[2]["guess"].isNull)                       // only when true
    }

    func testPauseNote() {
        let vectors = core["pause_note"].array
        XCTAssertEqual(vectors.count, 9)
        for v in vectors {
            XCTAssertEqual(Transcript.pauseNote(recordedS: v["recorded_s"].double!, pausedS: v["paused_s"].double!),
                           v["note"].string, "\(v)")
        }
        XCTAssertEqual(Transcript.pauseNote(recordedS: 1200, pausedS: 125, reason: .otherApp),
                       "[00:20:00] Paused here for 2 min 5 s (another app took the microphone)")
    }

    func testMadeUpNote() {
        for v in core["made_up_note"].array {
            XCTAssertEqual(Transcript.madeUpNote(count: v["count"].int!, track: v["track"].int), v["note"].string, "\(v)")
        }
    }

    func testHeaderNotes() {
        for v in core["header_notes"].array {
            let got = JSONValue.array(Transcript.headerNotes(v["notes"].strings).map(pyDict))
            XCTAssertEqual(got, v["lines"], "\(v)")
        }
        XCTAssertEqual(Transcript.headerNotes([Transcript.appClosedNote(recordedS: 3725.9)]),
                       [.note("The recording stopped here: the app was closed", at: 3725)])
    }

    func testSegmentLines() {
        let vectors = core["segment_lines"].array
        XCTAssertEqual(vectors.count, 5)
        for v in vectors {
            let segments = v["segs"].array.map {
                DecodedSegment(start: $0["start"].double!, end: $0["end"].double!, text: $0["text"].string!,
                               logprob: $0["logprob"].double, temperature: $0["temp"].double, compression: $0["cr"].double)
            }
            let got = Transcript.segmentLines(segments, a: v["a"].int!, lang: v["lang"].string!, conf: v["conf"].double!,
                                              guess: v["guess"].bool!, speaker: v["speaker"].string)
            XCTAssertEqual(JSONValue.array(got.map(pyDict)), v["lines"], "\(v)")
        }
    }

    func testTranslationFileNames() {
        let vectors = core["translation_file_name"].array
        XCTAssertEqual(vectors.count, 133)
        for v in vectors {
            assertSameText(Transcript.translationFileName(stem: v["stem"].string!, language: v["language"].string!),
                           v["name"].string, "\(v)")
        }
    }

    func testInTimeOrderKeepsTheOrderOfOneSecondAndPutsUntimedNotesFirst() {
        let lines: [TranscriptLine] = [
            TranscriptLine(t: 5, lang: "en", conf: 1, text: "b"),
            .note("at 5", at: 5),
            .note("untimed", at: nil),
            TranscriptLine(t: 1, lang: "en", conf: 1, text: "a"),
        ]
        XCTAssertEqual(Transcript.inTimeOrder(lines).map { $0.text ?? $0.note! }, ["untimed", "a", "b", "at 5"])
    }

    func testPythonRounding() {
        // Python's round(x, n): the exact binary value decides, a tie goes to the even digit.
        let cases: [(Double, Int, Double)] = [
            (0.495, 2, 0.49), (0.125, 2, 0.12), (0.135, 2, 0.14), (0.15, 1, 0.1), (0.45, 1, 0.5), (0.25, 1, 0.2),
            (2.675, 2, 2.67), (1.0, 2, 1.0), (0.005, 2, 0.01), (-0.125, 2, -0.12), (3600.05, 1, 3600.1), (0.0, 2, 0.0),
            (1e-30, 2, 0.0), (61.04, 1, 61.0), (62.96, 1, 63.0),
        ]
        for (x, digits, want) in cases {
            XCTAssertEqual(PyText.round(x, digits), want, "round(\(x), \(digits))")
        }
        XCTAssertEqual(PyText.roundToInt(2.5), 2)
        XCTAssertEqual(PyText.roundToInt(3.5), 4)
        XCTAssertEqual(PyText.roundToInt(-0.5), 0)
        // lineTime is round(t, 1); the answers are CPython 3.13's.
        let times: [(Double, Double)] = [(0.15, 0.1), (0.45, 0.5), (48800.0 / 16000, 3.0), (1.25, 1.2), (2.35, 2.4),
                                         (7200.05, 7200.1), (0, 0)]
        for (x, want) in times {
            XCTAssertEqual(Transcript.lineTime(x), want, "round(\(x), 1)")
        }
    }

    func testPythonSplitLinesAndStrip() {
        XCTAssertEqual(PyText.splitLines("a\r\nb\rc\u{2028}d\n\ne\n"), ["a", "b", "c", "d", "", "e"])
        XCTAssertEqual(PyText.splitLines(""), [])
        XCTAssertEqual(PyText.strip("\u{3000}\u{85} x \u{1F}"), "x")
        XCTAssertEqual(PyText.strip("\u{200B}x"), "\u{200B}x")      // U+200B is not white space for Python
    }
}
