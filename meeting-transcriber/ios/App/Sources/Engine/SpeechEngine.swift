import Foundation
import MTCoreKit

// What the pipeline needs of a speech engine, a voice detector and an audio source. On the phone WhisperKit provides the
// first two (Transcriber.swift) and audio.wav the third; the tests give fakes. Foundation only.

/// A loaded speech model. Calls may come from several tasks; an implementation runs them one at a time.
protocol SpeechEngine: Sendable {
    /// The model's name, as the catalogue and transcript.json's "whisper" write it.
    var model: String { get }
    /// The engine and its version, for the engine note: "WhisperKit 1.1.1".
    var engine: String { get }
    /// Every language's probability for the audio (its first 30 s), best first. Empty: none could be had.
    func languages(_ samples: [Float]) async throws -> LanguageProbabilities
    /// The segments of the audio (at most 30 s) decoded in `language`; times from the start of `samples`.
    func decode(_ samples: [Float], language: String) async throws -> [DecodedSegment]
}

/// Speech or not, frame by frame.
protocol VoiceDetector: Sendable {
    /// The samples one frame covers; the last frame may be shorter.
    var frameSamples: Int { get }
    func activity(_ samples: [Float]) -> [Bool]
}

/// 16 kHz mono samples, read a range at a time, so a recording of hours is never held in memory whole.
protocol AudioSource: Sendable {
    var sampleCount: Int { get }
    /// Samples in -1...1; a range past the end is cut to the end.
    func samples(_ range: Range<Int>) throws -> [Float]
}

/// Audio held in memory: the speed check's clip, a live track's recent audio, the tests.
struct MemoryAudio: AudioSource {
    let data: [Float]

    init(_ data: [Float]) {
        self.data = data
    }

    var sampleCount: Int { data.count }

    func samples(_ range: Range<Int>) throws -> [Float] {
        let r = range.clamped(to: 0..<data.count)
        return Array(data[r])
    }
}

/// A 16-bit PCM WAV file with the 44-byte header the recorder writes (WavHeader). The length comes from the file's size,
/// so a file that is still growing, or whose header was not patched, reads to its end.
struct WavFileAudio: AudioSource {
    let url: URL
    let sampleCount: Int

    init(url: URL) throws {
        self.url = url
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        sampleCount = WavHeader.dataBytes(fileSize: size?.intValue ?? 0) / 2
    }

    func samples(_ range: Range<Int>) throws -> [Float] {
        let r = range.clamped(to: 0..<sampleCount)
        guard !r.isEmpty else { return [] }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(WavHeader.size + r.lowerBound * 2))
        let data = try handle.read(upToCount: r.count * 2) ?? Data()
        let n = data.count / 2
        var out = [Float](repeating: 0, count: n)
        data.withUnsafeBytes { raw in
            for i in 0..<n {
                out[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 2 * i, as: Int16.self))) / 32768
            }
        }
        return out
    }
}

/// One model in memory at a time (a phone has memory for one), loaded once. An actor is reentrant at an `await`, and
/// no model is held while one loads, so a caller that comes while a load runs waits for it instead of starting a second
/// one: two models never load at the same time, and the same model is never loaded twice. Foundation only, so the
/// tests run it with a fake loader.
actor ModelSlot<Model: Sendable> {
    private var current: (name: String, model: Model)?
    private var loading: (id: Int, name: String, task: Task<Model, Error>)?
    private var nextID = 0

    /// The model called `name`, loaded with `load` unless it is the one held. `fresh` is true when it was loaded now.
    func get(_ name: String, load: @escaping @Sendable () async throws -> Model) async throws -> (model: Model, fresh: Bool) {
        while let pending = loading {
            let result = await pending.task.result
            // The caller that started it may not have run yet; whoever sees the load end first takes its result, so
            // this loop never waits again on a load that has ended.
            if loading?.id == pending.id { settle(pending.id, pending.name, result) }
        }
        if let current, current.name == name { return (current.model, false) }
        current = nil                                   // the old model goes before the new one comes
        nextID += 1
        let id = nextID
        let task = Task { try await load() }
        loading = (id, name, task)
        let result = await task.result
        if loading?.id == id { settle(id, name, result) }
        return (try result.get(), true)
    }

    private func settle(_ id: Int, _ name: String, _ result: Result<Model, Error>) {
        loading = nil
        if case .success(let model) = result { current = (name, model) }
    }

    func unload() {
        current = nil
    }

    var name: String? { current?.name }
}
