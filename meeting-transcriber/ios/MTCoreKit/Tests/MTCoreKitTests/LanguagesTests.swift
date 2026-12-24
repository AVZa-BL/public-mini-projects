import Foundation
import XCTest
@testable import MTCoreKit

/// languages.json and the language choice against mt.py's answers (core_vectors.json): choose_language, best_allowed,
/// runner_up, decode_unit.
final class LanguagesTests: XCTestCase {
    let core = Fixtures.core

    func testLanguagesJsonHasWhispersHundred() throws {
        let table = try LanguageTable(contentsOf: Fixtures.url("languages.json"))
        XCTAssertEqual(table.languages.count, 100)
        XCTAssertEqual(Set(table.languages.map(\.code)).count, 100)
        XCTAssertEqual(Set(table.languages.map(\.name)).count, 100)
        for code in ["en", "yue", "haw", "jw"] { XCTAssertNotNil(table.name(of: code), code) }
        XCTAssertEqual(table.languages.first, Language(code: "en", name: "English"))
        XCTAssertEqual(table.code(of: "English"), "en")
        XCTAssertEqual(table.lowConf, LanguageRule.lowConf)
        XCTAssertEqual(table.unlistedConf, LanguageRule.unlistedConf)
        XCTAssertEqual(core["constants"]["low_conf"].double, LanguageRule.lowConf)
        XCTAssertEqual(core["constants"]["unlisted_conf"].double, LanguageRule.unlistedConf)
        XCTAssertEqual(core["constants"]["unlisted_sure"].double, LanguageRule.unlistedSure)
    }

    func testTranslationFileNameOfEveryLanguageIsInTheVectors() throws {
        let table = try LanguageTable(contentsOf: Fixtures.url("languages.json"))
        let names = Set(core["translation_file_name"].array.filter { $0["stem"].string == "recording" }
            .compactMap { $0["language"].string })
        for language in table.languages { XCTAssertTrue(names.contains(language.name), language.name) }
    }

    func testChooseLanguage() {
        let vectors = core["choose_language"].array
        XCTAssertEqual(vectors.count, 144)
        for v in vectors {
            let got = LanguageRule.choose(probabilities(v["probs"]), allowed: v["allowed"].strings)
            XCTAssertEqual(got, LanguageChoice(lang: v["lang"].string!, conf: v["conf"].double!, guess: v["guess"].bool!),
                           "\(v)")
        }
    }

    func testBestAllowed() {
        let vectors = core["best_allowed"].array
        XCTAssertEqual(vectors.count, 128)
        for v in vectors {
            let got = LanguageRule.bestAllowed(probabilities(v["probs"]), allowed: v["allowed"].strings)
            XCTAssertEqual(got?.lang, v["lang"].string, "\(v)")
            XCTAssertEqual(got?.conf, v["conf"].double, "\(v)")
        }
        XCTAssertNil(LanguageRule.bestAllowed([("en", 0.9)], allowed: []))
    }

    func testRunnerUp() {
        let vectors = core["runner_up"].array
        XCTAssertEqual(vectors.count, 108)
        for v in vectors {
            XCTAssertEqual(LanguageRule.runnerUp(probabilities(v["probs"]), allowed: v["allowed"].strings,
                                                 lang: v["lang"].string!), v["result"].string, "\(v)")
        }
    }

    func testDecodeUnit() async {
        let vectors = core["decode_unit"].array
        XCTAssertEqual(vectors.count, 25)
        for v in vectors {
            let logprob = v["logprob"].object.mapValues { $0.double! }
            var decoded: [String] = []
            let (segments, choice) = await LanguageRule.decodeUnit(probabilities(v["probs"]), allowed: v["allowed"].strings,
                                                                   forced: v["forced"].string) { lang in
                decoded.append(lang)
                return logprob[lang].map { [DecodedSegment(start: 0, end: 0, text: lang, logprob: $0)] } ?? []
            }
            XCTAssertEqual(decoded, v["decoded"].strings, "\(v)")
            XCTAssertEqual(choice, LanguageChoice(lang: v["lang"].string!, conf: v["conf"].double!, guess: v["guess"].bool!),
                           "\(v)")
            XCTAssertEqual(segments.first?.text, logprob[choice.lang] == nil ? nil : choice.lang, "\(v)")
        }
    }

    func testLogProbabilitiesBecomeProbabilitiesBestFirst() {
        let probs = LanguageRule.probabilities(fromLogProbabilities: ["de": log(0.25), "en": log(0.7), "ru": log(0.05)])
        XCTAssertEqual(probs.map(\.code), ["en", "de", "ru"])
        XCTAssertEqual(probs[0].p, 0.7, accuracy: 1e-12)
        XCTAssertEqual(LanguageRule.choose(probs, allowed: []), LanguageChoice(lang: "en", conf: 0.7, guess: false))
    }
}
