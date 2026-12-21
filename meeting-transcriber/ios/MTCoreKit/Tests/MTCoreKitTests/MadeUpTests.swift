import Foundation
import XCTest
@testable import MTCoreKit

/// The made-up line filter against mt.py's answers: every text of made_up_vectors.json (kind, sentences, eight
/// screenings) and the made_up section of core_vectors.json (match key, trims, outro keys, repeated outros, replays of
/// real decoded lines). The regex engine is NSRegularExpression (ICU), as on the phone.
final class MadeUpTests: XCTestCase {
    let rules = Fixtures.rules
    let core = Fixtures.core["made_up"]

    /// mt.py's said() of export_shared.py: a Russian line of 2 s unless its end is given.
    func said(_ text: String, _ t: Double = 0.0, end: Double? = nil) -> TranscriptLine {
        TranscriptLine(t: t, end: end ?? t + 2.0, lang: "ru", conf: 0.9, text: text)
    }

    func testRulesLoad() {
        XCTAssertEqual(rules.digest.count, 64)
        XCTAssertEqual(rules.constants.repeatTimes, 3)
        XCTAssertEqual(rules.constants.lowConf, LanguageRule.lowConf)
        XCTAssertEqual(MadeUpRules.repeatedOutro, Fixtures.core["constants"]["repeated_outro"].string)
        let counts: [MadeUpKind: Int] = rules.lists.mapValues { $0.count }
        let want: [MadeUpKind: Int] = [.always: 36, .media: 71, .doubtful: 15, .meeting: 10, .short: 13]
        XCTAssertEqual(counts, want)
    }

    func testEveryMadeUpVector() {
        let vectors = Fixtures.madeUpVectors.array
        XCTAssertEqual(vectors.count, 500)
        var failures: [String] = []
        for v in vectors {
            let text = v["text"].string!
            let kind = rules.kind(text)?.rawValue
            if JSONValue.optional(kind) != v["kind"] { failures.append("kind \(v["text"]): \(kind ?? "nil") != \(v["kind"])") }
            let sentences = JSONValue.array(rules.sentences(text).map(JSONValue.string))
            if sentences != v["sentences"] { failures.append("sentences \(v["text"]): \(sentences) != \(v["sentences"])") }
            let cases = v["screen"].array
            if cases.count != 8 { failures.append("screen cases \(v["text"]): \(cases.count)") }
            for c in cases {
                let others = c["alone"].bool! ? [] : [said("Und weiter.", 2.0)]
                let got = rules.screen([said(text, 0.0, end: c["end"].double!)] + others, audioEnd: c["audio_end"].double,
                                       context: ScreenContext(rawValue: c["context"].string!)!)[0]
                if JSONValue.optional(got.madeUp) != c["made_up"] || JSONValue.optional(got.text) != c["text"] {
                    failures.append("screen \(v["text"]) \(c): made_up \(got.madeUp ?? "nil"), text \(JSONValue.optional(got.text))")
                }
            }
        }
        XCTAssertEqual(failures, [], "\(failures.count) differences")
    }

    func testMatchKey() {
        let vectors = core["match_key"].array
        XCTAssertEqual(vectors.count, 500)
        for v in vectors { assertSameText(rules.matchKey(v["text"].string!), v["key"].string, "\(v["text"])") }
    }

    func testTheTurkishIIsMappedInTheMatchKey() {
        XCTAssertEqual(rules.matchKey("İzlediğiniz için"), "izlediğiniz için")
        XCTAssertEqual(rules.matchKey("  IZLEDIĞINIZ\tİÇIN  "), "IZLEDIĞINIZ iÇIN")
        XCTAssertEqual(rules.kind("İzlediğiniz için teşekkür ederim"), rules.kind("izlediğiniz için teşekkür ederim"))
    }

    func testSharpSIsAPrivateUseLetterInTheMatchKey() {
        // ICU folds ß and ẞ to "ss" under .caseInsensitive; Python's re.I does not, so the key carries U+E000 for both.
        XCTAssertEqual(rules.matchKey("Tschüß!"), "Tschü\u{E000}!")
        XCTAssertEqual(rules.matchKey("TSCHÜẞ"), "TSCHÜ\u{E000}")
        XCTAssertNil(rules.kind("Tschüß!"))
        XCTAssertEqual(rules.kind("Tschüss!"), .short)
        XCTAssertNil(rules.kind("Laßt mir einen Daumen da!"))
        // A combining mark is not a word character in Python: the tanween after شكرا is taken by \W*.
        XCTAssertEqual(rules.kind("شكراً على المشاهدة"), .media)
    }

    func testOutroKey() {
        let vectors = core["outro_key"].array
        XCTAssertEqual(vectors.count, 500)
        for v in vectors {
            let line = TranscriptLine(t: 0, lang: "ru", conf: 1, text: v["text"].string!)
            assertSameText(rules.outroKey(v["text"].string!), v["key"].string, "\(v["text"])")
            XCTAssertEqual(rules.isOutro(line), v["is_outro"].bool, "\(v["text"])")
        }
    }

    func testCaseFoldingIsPythons() {
        // outro_key as CPython 3.13 gives it: ß -> ss, final sigma -> sigma, Cherokee to its capitals, ΐ decomposed
        // (its marks are not word characters, so they become the trimmed space).
        func scalars(_ s: String) -> [UInt32] { s.unicodeScalars.map(\.value) }
        XCTAssertEqual(scalars(rules.outroKey("STRAẞE Straße")), scalars("strasse strasse"))
        XCTAssertEqual(scalars(rules.outroKey("ΤΕΛΟΣ τέλος")),
                       [0x3C4, 0x3B5, 0x3BB, 0x3BF, 0x3C3, 0x20, 0x3C4, 0x3AD, 0x3BB, 0x3BF, 0x3C3])
        XCTAssertEqual(scalars(rules.outroKey("\u{AB70}\u{13F8} \u{13A0}")), [0x13A0, 0x13F0, 0x20, 0x13A0])
        XCTAssertEqual(scalars(rules.outroKey("\u{390}")), [0x3B9])
        XCTAssertEqual(CaseFold.fold("\u{390}").map(\.value), [0x3B9, 0x308, 0x301])
    }

    func testTrimCredits() {
        let vectors = core["trim"].array
        XCTAssertEqual(vectors.count, 26)
        for v in vectors {
            let text = v["text"].string!
            let kinds = JSONValue.array(rules.sentenceKinds(text).map { JSONValue.optional($0?.rawValue) })
            XCTAssertEqual(kinds, v["sentence_kinds"], "\(v["text"])")
            for over in [false, true] {
                for recording in [false, true] {
                    let key = "\(over ? "over" : "plain")_\(recording ? "recording" : "media")"
                    assertSameText(rules.trimCredits(text, over: over, recording: recording), v["trimmed"][key].string,
                                   "\(v["text"]) \(key)")
                }
            }
        }
    }

    func testCutLoops() {
        let vectors = core["cut_loops"].array
        XCTAssertEqual(vectors.count, 500)
        var cut = 0
        for v in vectors {
            let got = rules.cutLoops(v["text"].string!)
            assertSameText(got, v["cut"].string, "\(v["text"])")
            assertSameText(rules.cutLoops(got), got, "cutting again: \(v["text"])")
            if !PyText.same(got, v["text"].string!) { cut += 1 }
        }
        XCTAssertGreaterThanOrEqual(cut, 9)
    }

    func testALoopIsCutToThreeCopiesAndRealRepetitionStays() {
        XCTAssertEqual(rules.cutLoops(String(repeating: "Go, go, go! ", count: 3)), "Go, go, go! …")
        XCTAssertEqual(rules.cutLoops("No, no, no, no."), "No, no, no, no.")
        XCTAssertEqual(rules.cutLoops(Array(repeating: "la", count: 7).joined(separator: " ")),
                       Array(repeating: "la", count: 7).joined(separator: " "))
        // A copy is compared by its letters and digits, case folded; a word without any never starts one.
        XCTAssertEqual(rules.cutLoops("Ich sage: " + Array(repeating: "STRAẞE, straße.", count: 8).joined(separator: " ")),
                       "Ich sage: STRAẞE, straße. STRAẞE, …")
        XCTAssertEqual(rules.cutLoops(Array(repeating: "—", count: 12).joined(separator: " ")),
                       Array(repeating: "—", count: 12).joined(separator: " "))
        // Python's str.split: U+001F and U+3000 split words, U+200B does not.
        XCTAssertEqual(rules.cutLoops(Array(repeating: "da", count: 8).joined(separator: "\u{1F}")), "da da da …")
        XCTAssertEqual(rules.cutLoops(Array(repeating: "da", count: 8).joined(separator: "\u{200B}")),
                       Array(repeating: "da", count: 8).joined(separator: "\u{200B}"))
    }

    func testALineWithoutALetterOrDigitOrWithoutDurationIsMadeUp() {
        for text in ["!", "'", "%", "?????", "\u{301}", "…", "♥ ♥"] {
            XCTAssertEqual(rules.madeUp(said(text), context: .media), "no letter or digit", text)
            XCTAssertEqual(rules.madeUp(said(text), context: .recording), "no letter or digit", text)
        }
        for text in ["A", "5", "²", "Да!"] { XCTAssertNil(rules.madeUp(said(text), alone: false), text) }
        let vectors = core["duration"].array
        XCTAssertEqual(vectors.count, 10)
        for v in vectors {
            let line = TranscriptLine(t: v["t"].double, end: v["end"].double, lang: "ru", conf: 0.9, text: "Да.")
            XCTAssertEqual(JSONValue.optional(rules.madeUp(line, alone: false)), v["made_up"], "\(v)")
        }
    }

    func testDropRepeatedOutros() {
        let vectors = core["repeated"]["drop"].array
        XCTAssertEqual(vectors.count, 7)
        for v in vectors {
            let lines = v["texts"].strings.enumerated().map { said($0.element, Double($0.offset)) }
            let (kept, dropped) = rules.dropRepeatedOutros(lines, leftOut: v["left_out"].strings.map { said($0) })
            XCTAssertEqual(JSONValue.array(kept.map { .optional($0.text) }), v["kept"], "\(v)")
            XCTAssertEqual(dropped, v["dropped"].int, "\(v)")
        }
    }

    func testMarkRepeatedOutrosChunkByChunk() {
        let vectors = core["repeated"]["mark"].array
        XCTAssertEqual(vectors.count, 4)
        for v in vectors {
            var track = OutroTrack(rules: rules)
            for (i, (texts, step)) in zip(v["chunks"].array, v["steps"].array).enumerated() {
                let lines = texts.strings.enumerated().map { said($0.element, Double(10 * i + $0.offset)) }
                let changed = track.add(lines)
                XCTAssertEqual(!changed.isEmpty, step["withdrawn"].bool, "\(v) step \(i)")
                XCTAssertEqual(JSONValue.array(track.lines.map { .optional($0.madeUp) }), step["made_up"], "\(v) step \(i)")
                XCTAssertTrue(changed.allSatisfy { $0 < i })
            }
        }
    }

    func testReplayOfRealDecodedLines() {
        let vectors = core["replay"].array
        XCTAssertEqual(vectors.count, 150)
        var failures: [String] = []
        for v in vectors {
            let context = ScreenContext(rawValue: v["context"].string!)!
            let live = v["live"].bool!
            var track = OutroTrack(rules: rules)
            var done: [[TranscriptLine]] = []
            for (p, piece) in v["pieces"].array.enumerated() {
                let lines = piece["lines"].array.map { r -> TranscriptLine in
                    var l = TranscriptLine(t: r["t"].double, end: r["end"].double, lang: "x", conf: 1.0, text: r["text"].string!)
                    l.logprob = r["lp"].double
                    l.temperature = r["temp"].double
                    l.compression = r["cr"].double
                    return l
                }
                let screened = rules.screen(lines, audioEnd: piece["audio_end"].double, context: context)
                var withdrawn = false
                var out = screened
                if live {
                    withdrawn = !track.add(screened).isEmpty
                    out = track.chunks.last!
                } else {
                    done.append(screened)
                }
                let got = JSONValue.array(out.map { .object(["text": .optional($0.text), "made_up": .optional($0.madeUp)]) })
                if got != piece["out"] || withdrawn != piece["withdrawn"].bool! {
                    failures.append("\(v["run"].string!) \(context) piece \(p): \(got) withdrawn \(withdrawn), want \(piece["out"]) \(piece["withdrawn"])")
                }
            }
            let (kept, made) = rules.finish(live ? track.chunks : done, context: context)
            let note = made > 0 ? Transcript.madeUpNote(count: made) : nil
            let final = v["final"]
            if JSONValue.array(kept.map { .optional($0.text) }) != final["kept"] || made != final["made_up"].int
                || JSONValue.optional(note) != final["note"] {
                failures.append("\(v["run"].string!) \(context) final: \(kept.map { $0.text ?? "" }) \(made), want \(final)")
            }
        }
        XCTAssertEqual(failures, [], "\(failures.count) differences")
    }

    func testScreeningAgainChangesNothingAndRemovesTheEngineValues() {
        var line = said("Продолжение следует... Субтитры сделал DimaTorzok")
        line.logprob = -0.2
        line.temperature = 0.0
        line.compression = 1.1
        let once = rules.screen([line, said("Да.", 2.0)], audioEnd: 4.0, context: .recording)
        XCTAssertEqual(rules.screen(once, audioEnd: 4.0, context: .recording), once)
        XCTAssertTrue(once.allSatisfy { $0.logprob == nil && $0.temperature == nil && $0.compression == nil })
        XCTAssertEqual(once[0].madeUp, "a subtitle credit")
        XCTAssertNil(once[1].madeUp)
        XCTAssertEqual(MadeUpRules.withoutMadeUp(once).map(\.text), ["Да."])
    }

    func testAHandPortedRuleThatChangedStopsTheLoad() throws {
        let original = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: Fixtures.url("made_up.json"))).object
        for (key, changed) in [("sentence_split", "[.!?]+\\s+"), ("word_char", "\\w"), ("loop_split", "re.split")] {
            var file = original
            file[key] = .string(changed)
            let data = try JSONSerialization.data(withJSONObject: file.mapValues(Self.plain))
            XCTAssertThrowsError(try MadeUpRules(data: data)) { error in
                XCTAssertEqual(error as? MadeUpRules.Problem, .ruleChanged(key))
            }
        }
    }

    static func plain(_ v: JSONValue) -> Any {
        switch v {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n
        case .string(let s): return s
        case .array(let a): return a.map(plain)
        case .object(let o): return o.mapValues(plain)
        }
    }
}
