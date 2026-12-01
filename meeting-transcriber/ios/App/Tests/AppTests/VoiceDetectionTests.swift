import Foundation
import XCTest
import MTCoreKit
@testable import MeetingTranscriber

/// The voice detector's threshold for each window (EnergyThreshold): never above WhisperKit's default of 0.02, lower
/// over a quiet noise floor, so that quiet or distant speech is found.
final class VoiceDetectionTests: XCTestCase {
    /// Reproducible noise, uniform in -a...a (RMS a / sqrt 3), from a 64-bit linear congruential generator.
    struct Noise {
        var state: UInt64

        mutating func next() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Double(state >> 11) / Double(UInt64(1) << 53)) * 2 - 1
        }

        mutating func samples(_ seconds: Double, rms: Float) -> [Float] {
            let a = rms * Float(3).squareRoot()
            return (0..<Int(seconds * 16000)).map { _ in a * next() }
        }
    }

    /// Speech-like: a 300 Hz tone whose level rises and falls three times a second, scaled to an RMS of `rms`.
    static func burst(_ seconds: Double, rms: Float) -> [Float] {
        let raw = (0..<Int(seconds * 16000)).map { i -> Float in
            let t = Float(i) / 16000
            return (0.55 + 0.45 * abs(sin(2 * Float.pi * 3 * t))) * sin(2 * Float.pi * 300 * t)
        }
        let level = (raw.reduce(0) { $0 + $1 * $1 } / Float(raw.count)).squareRoot()
        return raw.map { $0 * rms / level }
    }

    func testTheFramesAreCutAsEnergyVADCutsThem() {
        // 0.1 s frames without overlap, the last one shorter, RMS = sqrt(mean of the squares).
        let samples = [Float](repeating: 0.5, count: 1600) + [Float](repeating: -0.25, count: 100)
        XCTAssertEqual(EnergyThreshold.frameRMS(samples), [0.5, 0.25])
        XCTAssertEqual(EnergyThreshold.frameRMS([]), [])
        XCTAssertEqual(EnergyThreshold.adaptive([]), EnergyThreshold.highest)
    }

    func testQuietSpeechOverAQuietFloorIsFound() {
        // Eight bursts at RMS 0.006 (about -44 dBFS), 1 s apart, over a floor at RMS 0.0008 (about -62 dBFS).
        var noise = Noise(state: 7)
        var audio: [Float] = []
        var bursts: [Range<Int>] = []
        for _ in 0..<8 {
            audio += noise.samples(1, rms: 0.0008)
            let start = audio.count
            audio += zip(Self.burst(1.5, rms: 0.006), noise.samples(1.5, rms: 0.0008)).map { $0 + $1 }
            bursts.append(start..<audio.count)
        }
        audio += noise.samples(1, rms: 0.0008)
        let threshold = EnergyThreshold.adaptive(audio)
        XCTAssertGreaterThanOrEqual(threshold, EnergyThreshold.lowest)
        XCTAssertLessThan(threshold, 0.006)
        // Every frame of every burst is speech, and no frame of the floor (the bursts start on a frame's start).
        let active = EnergyThreshold.activity(audio)
        for (i, speech) in active.enumerated() {
            XCTAssertEqual(speech, bursts.contains { $0.contains(i * 1600 + 800) }, "frame \(i)")
        }
        let spans = SpeechSpans.spans(active, frame: EnergyThreshold.frameSamples, total: audio.count,
                                      options: Chunking.voiceDetection(.normal))
        XCTAssertEqual(spans, bursts.map { SampleSpan(start: $0.lowerBound - 6400, end: $0.upperBound + 6400) })
        // WhisperKit's default threshold of 0.02 finds none of them.
        XCTAssertFalse(EnergyThreshold.frameRMS(audio).contains { $0 > EnergyThreshold.highest })
    }

    func testASilentOrSteadyQuietWindowHasNoSpeech() {
        XCTAssertEqual(EnergyThreshold.adaptive(Synth.silence(20)), EnergyThreshold.lowest)
        XCTAssertFalse(EnergyThreshold.activity(Synth.silence(20)).contains(true))
        var noise = Noise(state: 11)
        for rms: Float in [0.0008, 0.001, 0.0025, 0.005] {
            let hiss = noise.samples(20, rms: rms)
            let active = EnergyThreshold.activity(hiss)
            XCTAssertFalse(active.contains(true), "steady noise at RMS \(rms)")
            XCTAssertEqual(SpeechSpans.spans(active, frame: EnergyThreshold.frameSamples, total: hiss.count,
                                             options: Chunking.voiceDetection(.normal)), [])
        }
    }

    func testALoudFloorGivesAtMostTheDefaultThreshold() {
        var noise = Noise(state: 13)
        for rms: Float in [0.01, 0.03, 0.2] {
            XCTAssertEqual(EnergyThreshold.adaptive(noise.samples(10, rms: rms)), EnergyThreshold.highest, "RMS \(rms)")
        }
        XCTAssertEqual(EnergyThreshold.highest, 0.02)                         // EnergyVAD's default (v1.1.1)
    }

    func testEveryFrameAboveTheDefaultIsStillSpeech() {
        // Never less sensitive than EnergyVAD with its default: each frame above 0.02 stays speech.
        let audio = Synth.silence(2) + Synth.tone(6, amplitude: 0.5) + Synth.silence(2) + Synth.tone(6, amplitude: 0.03)
            + Synth.silence(3)
        let fixed = EnergyThreshold.frameRMS(audio).map { $0 > EnergyThreshold.highest }
        let adaptive = EnergyThreshold.activity(audio)
        XCTAssertEqual(fixed.count, adaptive.count)
        XCTAssertTrue(zip(fixed, adaptive).allSatisfy { !$0 || $1 })
        XCTAssertTrue(adaptive.contains(true))
    }

    /// EnergyDetector without WhisperKit: EnergyThreshold's frames and threshold.
    struct AdaptiveDetector: VoiceDetector {
        var frameSamples: Int { EnergyThreshold.frameSamples }
        func activity(_ samples: [Float]) -> [Bool] { EnergyThreshold.activity(samples) }
    }

    /// Whole chunks sound mixed (English 0.9, German 0.05); records the length of each English decode.
    final class MixedEngine: SpeechEngine, @unchecked Sendable {
        let model = "fake-model"
        let engine = "Fake 1.0"
        private let lock = NSLock()
        private var lengths: [Int] = []

        var decoded: [Int] {
            lock.lock(); defer { lock.unlock() }
            return lengths
        }

        func languages(_ samples: [Float]) async throws -> LanguageProbabilities { [("en", 0.9), ("de", 0.05)] }

        private func record(_ count: Int) {
            lock.lock(); defer { lock.unlock() }
            lengths.append(count)
        }

        func decode(_ samples: [Float], language: String) async throws -> [DecodedSegment] {
            if language == "en" { record(samples.count) }
            return [DecodedSegment(start: 0, end: Double(samples.count) / 16000, text: " Hello there.", logprob: -0.2,
                                   temperature: 0, compression: 1.2)]
        }
    }

    func testAChunkCutAgainLeavesNoQuietVoiceOut() async throws {
        // A loud voice, a quiet one and the loud one again, with no pause. The chunk's own threshold is above the
        // quiet voice, so the re-cut finds only the loud parts; every sample must still be decoded once.
        let chunk = Self.burst(3, rms: 0.012) + Self.burst(4, rms: 0.004) + Self.burst(3, rms: 0.012)
        XCTAssertGreaterThan(EnergyThreshold.adaptive(chunk), 0.004)
        let engine = MixedEngine()
        let decoder = ChunkDecoder(engine: engine, detector: AdaptiveDetector(), rules: TestFiles.rules,
                                   settings: TranscribeSettings(allowed: [], granularity: .adaptive))
        let lines = try await decoder.decode(chunk, at: 0)
        XCTAssertGreaterThanOrEqual(engine.decoded.count, 2, "the chunk is cut again")
        XCTAssertEqual(engine.decoded.reduce(0, +), chunk.count)
        XCTAssertEqual(lines.filter { $0.isNote }.count, 0)
    }

    func testTheRecutPiecesCoverTheChunk() {
        let pieces = [SampleSpan(start: 3200, end: 48000), SampleSpan(start: 112000, end: 150000)]
        XCTAssertEqual(ChunkDecoder.tile(pieces, count: 160000),
                       [SampleSpan(start: 0, end: 112000), SampleSpan(start: 112000, end: 160000)])
        XCTAssertEqual(ChunkDecoder.tile([pieces[0]], count: 160000), [pieces[0]])   // one piece: not cut again
    }
}
