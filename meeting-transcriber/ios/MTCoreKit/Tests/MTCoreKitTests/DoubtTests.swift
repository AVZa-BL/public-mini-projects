import Foundation
import XCTest
@testable import MTCoreKit

/// The signs that Whisper may have made a line up, against mt.py's answers (core_vectors.json "doubt", "doubt_note",
/// made_up "looped" and "letters", and the constants), and the mark they give a line in the files. The same as
/// Android's DoubtTest.kt.
final class DoubtTests: XCTestCase {
    let rules = Fixtures.rules
    let core = Fixtures.core

    func said(_ t: Double, _ end: Double?, _ text: String) -> TranscriptLine {
        TranscriptLine(t: t, end: end, lang: "en", conf: 0.9, text: text)
    }

    func testTheConstantsAreMtPys() {
        let k = core["constants"]
        XCTAssertEqual(k["doubt_signs"].array.map { $0[0].string! }, Doubt.weights.map(\.sign))
        XCTAssertEqual(k["doubt_signs"].array.map { $0[1].int! }, Doubt.weights.map(\.weight))
        XCTAssertEqual(k["doubt_strength"].int, Doubt.strength)
        XCTAssertEqual(k["doubt_mark"].string, Doubt.mark)
        XCTAssertEqual(k["fast_lps"].double, Doubt.fastLps)
        XCTAssertEqual(k["quick_lps"].double, Doubt.quickLps)
        XCTAssertEqual(k["speed_min_s"].double, Doubt.speedMinS)
        XCTAssertEqual(k["copy_s"].double, Doubt.copyS)
        XCTAssertEqual(k["repeat_s"].double, Doubt.repeatS)
        XCTAssertEqual(k["repeat_times"].int, Doubt.repeatTimes)
        XCTAssertTrue(Doubt.textSigns.isSubset(of: Set(Doubt.weights.map(\.sign))))
    }

    func testLoopsAreMtPys() {
        let vectors = core["made_up"]["looped"].array
        XCTAssertEqual(vectors.count, 516)                            // the corpus and 16 edges
        XCTAssertGreaterThanOrEqual(vectors.filter { $0["looped"].bool! }.count, 30)
        for v in vectors {
            XCTAssertEqual(Doubt.looped(v["text"].string!, rules: rules), v["looped"].bool, "\(v["text"])")
        }
    }

    func testLettersAreMtPys() {
        let vectors = core["made_up"]["letters"].array
        XCTAssertEqual(vectors.count, 500)
        for v in vectors {
            XCTAssertEqual(Doubt.letters(v["text"].string!), v["letters"].double, "\(v["text"])")
        }
        XCTAssertEqual(Doubt.letters("谢谢ありabc 12!"), 2.5 * 4 + 3)
    }

    func testMarksAreMtPys() {
        let vectors = core["doubt"].array
        XCTAssertEqual(vectors.count, 12)
        var seen = Set<String>()
        var doubtful = 0
        for v in vectors {
            let lines = v["lines"].array.map { said($0["t"].double!, $0["end"].double, $0["text"].string!) }
            let got = Doubt.mark(lines, rules: rules)
            for (k, want) in v["out"].array.enumerated() {
                XCTAssertEqual(got[k].doubt, want["doubt"].strings, "\(v["lines"]) line \(k)")
                XCTAssertEqual(got[k].doubtful, want["doubtful"].bool, "\(v["lines"]) line \(k)")
                seen.formUnion(want["doubt"].strings)
                if got[k].doubtful { doubtful += 1 }
            }
        }
        XCTAssertEqual(seen, Doubt.textSigns)                         // every sign the phone works out is tested
        XCTAssertGreaterThan(doubtful, 0)
    }

    func testTheNoteIsMtPys() {
        let vectors = core["doubt_note"].array
        XCTAssertEqual(vectors.count, 4)
        for v in vectors {
            XCTAssertEqual(Transcript.doubtNote(count: v["count"].int!, track: v["track"].int), v["note"].string, "\(v)")
        }
    }

    func testOtherSignsStayAndMadeUpLinesNotesAndUntimedLinesArePassedOver() {
        var first = said(0, 2, "We meet on Monday then.")
        first.doubt = ["quick", "no-speech", "lang-island"]
        var madeUp = said(2, 4, "We meet on Monday then.")
        madeUp.madeUp = "a test"
        let lines = [first, .note("a note", at: 1), madeUp, said(4, 6, "We meet on Monday then."),
                     TranscriptLine(t: nil, lang: nil, conf: 1, text: "We meet on Monday then.")]
        let got = Doubt.mark(lines, rules: rules)
        XCTAssertEqual(got[0].doubt, ["no-speech", "lang-island"])   // the Mac's signs stay; quick is worked out again
        XCTAssertTrue(got[0].doubtful)
        XCTAssertEqual(got[1], lines[1])
        XCTAssertEqual(got[2], lines[2])
        XCTAssertEqual(got[3].doubt, ["copy"])                       // the copy of line 0: the made-up line is skipped
        XCTAssertFalse(got[3].doubtful)
        XCTAssertEqual(got[4], lines[4])
        XCTAssertEqual(Doubt.mark(got, rules: rules), got)           // marking again changes nothing
    }

    func testLinesAreTakenInTimeOrderAndKeepTheirPlace() {
        let lines = [said(30, 31, "And that is all."), said(3, 5, "Thank you all."), said(0, 2, "Thank you all.")]
        XCTAssertEqual(Doubt.mark(lines, rules: rules).map(\.doubt), [[], ["copy"], []])
    }

    func testADoubtfulLineIsMarkedInTheFileAndReadBack() {
        var line = said(7, 9, "Спасибо.")
        line.speaker = "Them"
        line.doubt = ["copy", "repeated"]
        line.doubtful = true
        assertSameText(Transcript.format(line), "[00:00:07] [en] <Them> [doubtful: copy, repeated] Спасибо.")
        assertSameText(Transcript.format(line, text: "Thanks."), "[00:00:07] [en] <Them> [doubtful: copy, repeated] Thanks.")
        var weak = said(7, 9, "fine")
        weak.doubt = ["quick"]
        XCTAssertEqual(Transcript.format(weak), "[00:00:07] [en] fine")
        let back = Transcript.parse(Transcript.render([line]))
        XCTAssertEqual(back.count, 1)
        XCTAssertEqual(back[0].doubt, ["copy", "repeated"])
        XCTAssertTrue(back[0].doubtful)
        assertSameText(back[0].text, "Спасибо.")
        XCTAssertEqual(back[0].speaker, "Them")
        for (text, doubtful) in [("[doubtful: loop] is what I said", false), ("<laughs> fine", true),
                                 ("[doubtful] twice", true), ("[doubtful] once", false)] {
            var l = said(1, 2, text)
            l.doubt = doubtful ? ["no-speech"] : []
            l.doubtful = doubtful
            let again = Transcript.parse(Transcript.render([l]))
            assertSameText(again.first?.text, text, text)
            XCTAssertEqual(again.first?.doubtful, doubtful, text)
        }
        let odd = Transcript.parse("[00:00:01] [en] [doubtful: Loop] a\n[00:00:02] [en] [doubtful:loop] b\n[00:00:03] [en] [doubtful] \n")
        XCTAssertEqual(odd.map(\.text), ["[doubtful: Loop] a", "[doubtful:loop] b", "[doubtful]"])
        XCTAssertFalse(odd.contains { $0.doubtful })
    }

    func testTheJsonKeysAreWrittenOnlyWhenSet() throws {
        var line = said(1, 2, "x")
        line.doubt = ["loop", "quick"]
        line.doubtful = true
        let data = try JSONEncoder().encode(line)
        let raw = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(raw["doubt"], .array([.string("loop"), .string("quick")]))
        XCTAssertEqual(raw["doubtful"], .bool(true))
        XCTAssertEqual(try JSONDecoder().decode(TranscriptLine.self, from: data), line)
        var weak = said(1, 2, "x")
        weak.doubt = ["quick"]
        XCTAssertTrue(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(weak))["doubtful"].isNull)
        XCTAssertTrue(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(said(1, 2, "x")))["doubt"].isNull)
    }
}
