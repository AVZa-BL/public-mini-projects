import Foundation
import XCTest
import MTCoreKit
@testable import MeetingTranscriber

/// The shared files, found from this file's path (meeting-transcriber/shared), so the tests read the same files in the
/// simulator and on Linux.
enum TestFiles {
    static let tests = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()  // App/Tests/AppTests
    static let ios = tests.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let shared = ios.deletingLastPathComponent().appendingPathComponent("shared", isDirectory: true)
    static let catalogue = ios.appendingPathComponent("App/Resources/model_catalogue.json")

    static let rules: MadeUpRules = {
        do { return try MadeUpRules(contentsOf: shared.appendingPathComponent("made_up.json")) } catch {
            fatalError("made_up.json: \(error)")
        }
    }()

    static func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mt-tests-\(UUID().uuidString)",
                                                                                isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// Synthetic audio: silence and tones, 16 kHz.
enum Synth {
    static func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * 16000)) }

    static func tone(_ seconds: Double, amplitude: Float, hz: Float = 440) -> [Float] {
        (0..<Int(seconds * 16000)).map { amplitude * sin(2 * Float.pi * hz * Float($0) / 16000) }
    }
}

struct FakeFailure: Error, LocalizedError {
    var errorDescription: String? { "the fake engine failed" }
}

/// A speech engine without a model: loud audio is English, quieter audio German, and each chunk decodes to one
/// segment of its whole length. `credits` makes the German chunks a subtitle credit; `text` makes every chunk that text;
/// `failing` makes every decode fail.
final class FakeEngine: SpeechEngine, @unchecked Sendable {
    let model = "fake-model"
    let engine = "Fake 1.0"
    var credits = false
    var text: String?
    var failing = false
    private let lock = NSLock()
    private var detections = 0
    private var decodes = 0

    var calls: (detections: Int, decodes: Int) {
        lock.lock(); defer { lock.unlock() }
        return (detections, decodes)
    }

    private func count(detection: Bool) {
        lock.lock(); defer { lock.unlock() }
        if detection { detections += 1 } else { decodes += 1 }
    }

    func languages(_ samples: [Float]) async throws -> LanguageProbabilities {
        count(detection: true)
        let peak = samples.map { abs($0) }.max() ?? 0
        return peak > 0.4 ? [("en", 0.97), ("de", 0.02)] : [("de", 0.9), ("en", 0.05)]
    }

    func decode(_ samples: [Float], language: String) async throws -> [DecodedSegment] {
        count(detection: false)
        if failing { throw FakeFailure() }
        let text = self.text.map { " " + $0 }
            ?? (language == "en" ? " Hello there." : credits ? " Субтитры сделал DimaTorzok" : " Guten Tag.")
        return [DecodedSegment(start: 0, end: Double(samples.count) / 16000, text: text, logprob: -0.2, temperature: 0,
                               compression: 1.2)]
    }
}
