import Foundation
import XCTest
@testable import MTCoreKit

/// App/Resources/model_catalogue.json: its shape, its sums and hashes, the pinned revision, the download plan.
final class CatalogueTests: XCTestCase {
    func catalogue() throws -> ModelCatalogue { try ModelCatalogue(contentsOf: Fixtures.catalogueURL) }

    func testItParsesAndHoldsTheLadderLargestFirst() throws {
        let c = try catalogue()
        XCTAssertEqual(c.schema, 1)
        XCTAssertEqual(c.repo, "argmaxinc/whisperkit-coreml")
        XCTAssertEqual(c.revision, "0f63a7800b00dd0226abd051b906c246e1907482")
        XCTAssertEqual(c.models.map(\.id), ["openai_whisper-large-v3-v20240930_626MB", "openai_whisper-small",
                                            "openai_whisper-base", "openai_whisper-tiny"])
        XCTAssertEqual(c.models.map(\.rank), [4, 3, 2, 1])
        XCTAssertEqual(c.models.map(\.family), ["turbo", "small", "base", "tiny"])
        XCTAssertEqual(c.models.map(\.bytes), [626_718_238, 486_487_465, 146_719_453, 76_635_397])
        XCTAssertEqual(c.models.map(\.label), ["Large (turbo), 627 MB", "Small, 486 MB", "Base, 147 MB", "Tiny, 77 MB"])
        XCTAssertEqual(c.models.map(\.files.count), [17, 19, 19, 19])
    }

    func testSizesAddUpHashesAreHexAndRanksUnique() throws {
        let c = try catalogue()
        XCTAssertNoThrow(try c.validate())
        for m in c.models {
            XCTAssertEqual(m.files.reduce(Int64(0)) { $0 + $1.size }, m.bytes, m.id)
            XCTAssertEqual(Set(m.files.map(\.path)).count, m.files.count, m.id)
            for f in m.files {
                XCTAssertEqual(f.sha256.count, 64)
                XCTAssertNotNil(f.sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression), f.path)
                XCTAssertGreaterThan(f.size, 0, f.path)
            }
        }
        XCTAssertEqual(Set(c.models.map(\.rank)).count, c.models.count)
    }

    func testTheWeightFilesAreTheSpecsTable() throws {
        // The two weight files of each model as the Hugging Face API lists them at the pinned revision (lfs.oid).
        let want: [String: [(String, Int64, String)]] = [
            "openai_whisper-large-v3-v20240930_626MB": [
                ("AudioEncoder.mlmodelc/weights/weight.bin", 421_968_768, "e4740fa28ed65907af754af893dfce98473fafb84dd8d718ad346985fe7678c1"),
                ("TextDecoder.mlmodelc/weights/weight.bin", 203_199_860, "d69700903d518ada33170ab77faaaf464496fb9ff65752c6d5a6109aa2fb02db")],
            "openai_whisper-small": [
                ("AudioEncoder.mlmodelc/weights/weight.bin", 176_323_456, "fe35cef2c9406993a635639b16f373f6debb0215ac115b7bf93fa03c8e10310b"),
                ("TextDecoder.mlmodelc/weights/weight.bin", 307_287_346, "bfea8044a8f38e8d33f56585b1e75ce023d3845e2a945e20480bd7e16558016e")],
            "openai_whisper-base": [
                ("AudioEncoder.mlmodelc/weights/weight.bin", 41_189_632, "061ff4d74e5de3937b31288465d6c6f2697f92d121c80b23f51dd26bbdfe642b"),
                ("TextDecoder.mlmodelc/weights/weight.bin", 104_122_162, "72325d42a4a4ccc8a6fa974ede6cdf2e0770685a5c4f9da94f41495b94d8d174")],
            "openai_whisper-tiny": [
                ("AudioEncoder.mlmodelc/weights/weight.bin", 16_422_784, "bcd0879f6d1c61832765c7ec05d883d0dcbf1504057b13095fd315484196fc5e"),
                ("TextDecoder.mlmodelc/weights/weight.bin", 59_216_434, "d0313e1a4ffa88538c141cc3c73e6eb0e3dc54db9d574b21c7c034de688e4951")],
        ]
        let c = try catalogue()
        for (id, files) in want {
            let model = try XCTUnwrap(c.model(id))
            for (path, size, sha) in files {
                let f = try XCTUnwrap(model.files.first { $0.path == path }, "\(id)/\(path)")
                XCTAssertEqual(f.size, size, "\(id)/\(path)")
                XCTAssertEqual(f.sha256, sha, "\(id)/\(path)")
            }
        }
    }

    func testDownloadsComeFromThePinnedRevision() throws {
        let c = try catalogue()
        let tiny = try XCTUnwrap(c.model("openai_whisper-tiny"))
        let file = try XCTUnwrap(tiny.files.first { $0.path == "AudioEncoder.mlmodelc/weights/weight.bin" })
        XCTAssertEqual(c.downloadURL(model: tiny, file: file)?.absoluteString,
                       "https://huggingface.co/argmaxinc/whisperkit-coreml/resolve/0f63a7800b00dd0226abd051b906c246e1907482/"
                       + "openai_whisper-tiny/AudioEncoder.mlmodelc/weights/weight.bin")
        for m in c.models {
            for f in m.files { XCTAssertNotNil(c.downloadURL(model: m, file: f), f.path) }
        }
    }

    func testThePlanSaysWhatIsLeft() throws {
        let c = try catalogue()
        let tiny = try XCTUnwrap(c.model("openai_whisper-tiny"))
        let (a, b, d) = (tiny.files[0], tiny.files[1], tiny.files[2])
        XCTAssertEqual(c.plan(tiny, sizes: [:], verified: []).count, tiny.files.count)
        XCTAssertEqual(c.remainingBytes(tiny, sizes: [:]), tiny.bytes)
        var sizes = Dictionary(uniqueKeysWithValues: tiny.files.map { ($0.path, $0.size) })
        let verified = Set(tiny.files.map(\.path))
        XCTAssertEqual(c.plan(tiny, sizes: sizes, verified: verified), [])
        XCTAssertEqual(c.remainingBytes(tiny, sizes: sizes), 0)
        sizes[a.path] = 0
        sizes[b.path] = b.size + 1
        sizes[d.path] = nil
        let plan = c.plan(tiny, sizes: sizes, verified: verified.subtracting([tiny.files[3].path]))
        XCTAssertEqual(plan, [.download(a, have: 0), .replace(b), .download(d, have: 0), .verify(tiny.files[3])])
        XCTAssertEqual(c.remainingBytes(tiny, sizes: sizes), a.size + b.size + d.size)
        XCTAssertTrue(a.matches(size: a.size, sha256: a.sha256.uppercased()))
        XCTAssertFalse(a.matches(size: a.size - 1, sha256: a.sha256))
    }

    func testABrokenCatalogueIsRefused() throws {
        var json = try String(contentsOf: Fixtures.catalogueURL, encoding: .utf8)
        json = json.replacingOccurrences(of: "\"bytes\": 76635397", with: "\"bytes\": 76635398")
        XCTAssertThrowsError(try ModelCatalogue(data: Data(json.utf8))) { error in
            XCTAssertEqual(error as? ModelCatalogue.Problem, .sizes("openai_whisper-tiny"))
        }
    }
}
