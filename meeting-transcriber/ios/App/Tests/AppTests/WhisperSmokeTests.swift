#if canImport(WhisperKit)
import Foundation
import XCTest
import MTCoreKit
@testable import MeetingTranscriber

/// WhisperKit end to end on the simulator (CPU only there): openai_whisper-tiny (77 MB) downloaded from the pinned
/// revision and checked, loaded from its folder, and the speed-check clip transcribed by the app's pipeline. It runs
/// only with MT_MODEL_SMOKE=1, the workflow's manual run with model_smoke (xcodebuild passes TEST_RUNNER_MT_MODEL_SMOKE).
final class WhisperSmokeTests: XCTestCase {
    func testTinyTranscribesTheClip() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MT_MODEL_SMOKE"] == "1", "MT_MODEL_SMOKE is not 1")
        let root = try TestFiles.temporaryFolder()
        let files = try ModelFiles(catalogueData: Data(contentsOf: TestFiles.catalogue), root: root)
        let tiny = try XCTUnwrap(files.catalogue.model("openai_whisper-tiny"))
        for item in try files.items(tiny) {
            let (temporary, response) = try await URLSession.shared.download(from: item.source)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, item.file.path)
            let target = files.folder(tiny.id).appendingPathComponent(item.file.path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: temporary, to: target)
        }
        XCTAssertEqual(try files.verify(tiny, hash: ModelDownloader.sha256), [])
        XCTAssertTrue(files.isInstalled(tiny))

        let engine = try await WhisperEngine.load(model: tiny.id, folder: files.folder(tiny.id))
        let clip = try WavFileAudio(url: TestFiles.shared.appendingPathComponent("speedcheck/clip.wav"))
        let settings = TranscribeSettings(spoken: [], granularity: "auto")
        let pipeline = Pipeline(decoder: ChunkDecoder(engine: engine, detector: EnergyDetector(), rules: TestFiles.rules,
                                                      settings: settings), model: tiny.id)
        let lines = try await pipeline.run(clip)
        print(Transcript.render(lines))
        XCTAssertFalse(lines.filter(\.isSpeech).isEmpty)
        // Every language's probability, not only the one WhisperKit samples.
        let probabilities = try await engine.languages(try clip.samples(0..<(9 * 16000)))
        XCTAssertGreaterThan(probabilities.count, 50)
        XCTAssertEqual(probabilities.reduce(0) { $0 + $1.p }, 1, accuracy: 0.01)
    }
}
#endif
