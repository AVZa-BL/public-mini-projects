import Foundation
import XCTest
@testable import MTCoreKit

/// Chunking against mt.py's constants and answers (core_vectors.json): resolve_granularity, group_spans, looks_mixed.
final class ChunkerTests: XCTestCase {
    let core = Fixtures.core

    func testConstantsAreMtPys() {
        let k = core["constants"]
        XCTAssertEqual(k["rate"].int, Chunking.rate)
        XCTAssertEqual(k["chunk_s"].int, Chunking.chunkS)
        XCTAssertEqual(k["min_s"].int, Chunking.minS)
        XCTAssertEqual(k["live_close_s"].int, Chunking.liveCloseS)
        XCTAssertEqual(k["split_conf"].double, Chunking.splitConf)
        XCTAssertEqual(k["split_second"].double, Chunking.splitSecond)
        XCTAssertEqual(k["vad"]["max_speech_s"].int, Chunking.chunkS)
        XCTAssertEqual(k["vad"]["min_speech_ms"].int, Chunking.minSpeechMs)
        XCTAssertEqual(k["vad"]["window_s"].int, Chunking.vadWindowS)
        XCTAssertEqual(k["auto_granularity"].strings,
                       [Chunking.autoGranularity.anyLanguage.rawValue, Chunking.autoGranularity.severalLanguages.rawValue])
        let table = k["granularity"].object
        XCTAssertEqual(Set(table.keys), Set(Granularity.allCases.map(\.rawValue)))
        for g in Granularity.allCases {
            XCTAssertEqual(table[g.rawValue]?.array.map { $0.int! }, [g.minS, g.pauseMs], g.rawValue)
            XCTAssertEqual(Chunking.voiceDetection(g), VoiceDetection(minSilenceMs: g.pauseMs, minSpeechMs: 250, maxSpeechS: 30))
        }
    }

    func testResolveGranularity() {
        let vectors = core["resolve_granularity"].array
        XCTAssertEqual(vectors.count, 32)
        for v in vectors {
            let name = v["granularity"].string
            let spoken = v["languages"].strings
            if v["error"].bool == true {
                XCTAssertThrowsError(try Chunking.resolveGranularity(name, languages: spoken), "\(v)")
            } else {
                XCTAssertEqual(try Chunking.resolveGranularity(name, languages: spoken).rawValue, v["result"].string, "\(v)")
            }
        }
    }

    func testGroupSpans() {
        let vectors = core["group_spans"].array
        XCTAssertEqual(vectors.count, 12)
        for v in vectors {
            let spans = v["spans"].array.map { SampleSpan(start: $0[0].int!, end: $0[1].int!) }
            let got = Chunking.groupSpans(spans, rate: v["rate"].int!, minS: v["min_s"].int!, maxS: v["max_s"].int!)
            XCTAssertEqual(got, v["chunks"].array.map { SampleSpan(start: $0[0].int!, end: $0[1].int!) }, "\(v)")
        }
    }

    func testLooksMixed() {
        let vectors = core["looks_mixed"].array
        XCTAssertEqual(vectors.count, 9)
        for v in vectors {
            XCTAssertEqual(Chunking.looksMixed(probabilities(v["probs"])), v["result"].bool, "\(v)")
        }
    }

    func testOnlyAnAdaptiveChunkWithoutAForcedLanguageIsCutAgain() {
        let mixed: LanguageProbabilities = [("en", 0.9), ("de", 0.1)]
        XCTAssertTrue(Chunking.shouldRecut(.adaptive, forced: nil, probs: mixed))
        XCTAssertFalse(Chunking.shouldRecut(.adaptive, forced: "en", probs: mixed))
        XCTAssertFalse(Chunking.shouldRecut(.normal, forced: nil, probs: mixed))
        XCTAssertFalse(Chunking.shouldRecut(.adaptive, forced: nil, probs: [("en", 0.995)]))
    }
}
