import Foundation
@preconcurrency import CoreML
@preconcurrency import WhisperKit
import MTCoreKit

// WhisperKit 1.1.1 behind the pipeline's SpeechEngine: a model loaded from its folder in the app's storage (never
// WhisperKit's own downloader), the language probabilities of a chunk, and the decoding of a chunk in one language.
// Signatures read in argmax-oss-swift v1.1.1 (tag commit 1bbc57cb): WhisperKitConfig (Configurations.swift:7-127),
// WhisperKit.init (WhisperKit.swift:62-100), transcribe(audioArray:decodeOptions:...) (WhisperKit.swift:1017),
// DecodingOptions (Configurations.swift:162-253), ModelComputeOptions (Models.swift:92-118), TranscriptionSegment
// (Models.swift:574-620), TranscriptionTimings (Models.swift:730-770), EnergyVAD (Audio/EnergyVAD.swift:7-56).

/// The compute units: the mel spectrogram on the CPU (WhisperKit's default is the GPU, and Metal work is refused in the
/// background), the encoder and decoder on the Neural Engine. Whether the Neural Engine runs in the background is not
/// known (phone test P5).
enum EngineCompute {
    static let options = ModelComputeOptions(melCompute: .cpuOnly, audioEncoderCompute: .cpuAndNeuralEngine,
                                             textDecoderCompute: .cpuAndNeuralEngine)
    /// What speed.json's key records of it.
    static let key = "cpuAndNeuralEngine"
    /// The engine and its version: speed.json's key and phone.json's engine.
    static let name = "WhisperKit 1.1.1"
    /// The engine note's engine part, the engine and the voice detector ("<engine>, <detector>", as Android's
    /// "whisper.cpp 1.9.6, Silero VAD 6.2.0").
    static let note = "\(name), \(EnergyDetector.name)"
}

/// One caller at a time: WhisperKit keeps state between the calls of a transcription (timings, the decoder's caches).
actor SerialGate {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty {
            busy = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}

/// A WhisperKit model, loaded. Its methods take turns (SerialGate), so the instance may be shared between tasks.
final class WhisperEngine: SpeechEngine, @unchecked Sendable {
    let model: String
    let engine = EngineCompute.name
    /// Seconds the load took (Core ML specialises a model the first time: a minute or two for the large one).
    let loadSeconds: Double
    private let kit: WhisperKit
    private let gate = SerialGate()
    private let lock = NSLock()
    private var tokens = 0.0
    private var seconds = 0.0

    private init(model: String, kit: WhisperKit, loadSeconds: Double) {
        self.model = model
        self.kit = kit
        self.loadSeconds = loadSeconds
    }

    /// Loads the model from its folder; nothing is downloaded (download: false, the tokenizer is in the folder).
    static func load(model: String, folder: URL) async throws -> WhisperEngine {
        let started = Date()
        let config = WhisperKitConfig(model: model, modelFolder: folder.path, tokenizerFolder: folder,
                                      computeOptions: EngineCompute.options, verbose: false, logLevel: .none,
                                      prewarm: true, load: true, download: false)
        let kit = try await WhisperKit(config)
        return WhisperEngine(model: model, kit: kit, loadSeconds: Date().timeIntervalSince(started))
    }

    private func serial<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        await gate.enter()
        do {
            let value = try await body()
            await gate.leave()
            return value
        } catch {
            await gate.leave()
            throw error
        }
    }

    private func addTimings(_ timings: TranscriptionTimings) {
        lock.lock(); defer { lock.unlock() }
        tokens += timings.totalDecodingLoops
        seconds += timings.fullPipeline
    }

    /// Tokens per second over the decodes since the last call (TranscriptionTimings.tokensPerSecond's rule), or nil.
    func takeTokensPerSecond() -> Double? {
        lock.lock(); defer { lock.unlock() }
        let rate = seconds > 0 ? tokens / seconds : nil
        tokens = 0
        seconds = 0
        return rate
    }

    func languages(_ samples: [Float]) async throws -> LanguageProbabilities {
        try await serial {
            do {
                return try await allLanguages(samples)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // WhisperKit's own detection gives the sampled language only (TextDecoder.swift:518-523).
                let found = try await kit.detectLangauge(audioArray: samples)
                return LanguageRule.probabilities(fromLogProbabilities: found.langProbs.mapValues { Double($0) })
            }
        }
    }

    /// Every language's probability: the steps of WhisperKit.detectLangauge (WhisperKit.swift:546-597) and of
    /// TextDecoder.detectLanguage's one decoder step (TextDecoder.swift:447-488), with the log-softmax taken over all
    /// language tokens, where WhisperKit keeps only the one it samples.
    private func allLanguages(_ samples: [Float]) async throws -> LanguageProbabilities {
        guard let tokenizer = kit.tokenizer, kit.textDecoder.isModelMultilingual else { throw WhisperError.tokenizerUnavailable() }
        let start = tokenizer.specialTokens.startOfTranscriptToken
        let window = kit.featureExtractor.windowSamples ?? Constants.defaultWindowSamples
        guard let inputs = try kit.textDecoder.prepareDecoderInputs(withPrompt: [start]) as? DecodingInputs,
              let audio = kit.audioProcessor.padOrTrim(fromArray: samples, startAt: 0, toLength: window),
              let mel = try await kit.featureExtractor.logMelSpectrogram(fromAudio: audio),
              let encoded = try await kit.audioEncoder.encodeFeatures(mel) as? MLMultiArray else {
            throw WhisperError.transcriptionFailed("no encoder output")
        }
        inputs.inputIds[0] = NSNumber(value: start)
        inputs.cacheLength[0] = NSNumber(value: 0)
        let step = TextDecoderMLMultiArrayInputType(inputIds: inputs.inputIds, cacheLength: inputs.cacheLength,
                                                    keyCache: inputs.keyCache, valueCache: inputs.valueCache,
                                                    kvCacheUpdateMask: inputs.kvCacheUpdateMask,
                                                    encoderOutputEmbeds: encoded,
                                                    decoderKeyPaddingMask: inputs.decoderKeyPaddingMask)
        guard let logits = (try await kit.textDecoder.predictLogits(step) as? TextDecoderMLMultiArrayOutputType)?.logits else {
            throw WhisperError.decodingLogitsFailed()
        }
        var byCode: [String: Double] = [:]
        for (token, lp) in Self.logSoftmax(logits, tokens: Array(tokenizer.allLanguageTokens)) {
            let code = tokenizer.decode(tokens: [token]).trimmingCharacters(in: CharacterSet(charactersIn: "<|>"))
            if !code.isEmpty { byCode[code] = lp }
        }
        guard !byCode.isEmpty else { throw WhisperError.decodingFailed("no language probabilities") }
        return LanguageRule.probabilities(fromLogProbabilities: byCode)
    }

    /// The log-softmax of the logits of `tokens` alone (Whisper's detect_language: every other token suppressed). The
    /// logits have the shape [1, 1, vocabulary] (LanguageLogitsFilter, LogitsFilter.swift:273-281).
    static func logSoftmax(_ logits: MLMultiArray, tokens: [Int]) -> [Int: Double] {
        var values: [(Int, Double)] = []
        values.reserveCapacity(tokens.count)
        for token in tokens {
            let v = logits[[0, 0, NSNumber(value: token)]].doubleValue
            if v.isFinite { values.append((token, v)) }
        }
        guard let top = values.map(\.1).max() else { return [:] }
        let logSum = top + log(values.reduce(0.0) { $0 + exp($1.1 - top) })
        return Dictionary(uniqueKeysWithValues: values.map { ($0.0, $0.1 - logSum) })
    }

    func decode(_ samples: [Float], language: String) async throws -> [DecodedSegment] {
        try await serial {
            // A language set and detection off (Configurations.swift:229); WhisperKit's temperature fallback and
            // thresholds as they are; no chunking of its own (the chunks are ours, at most 30 s). WhisperKit decodes a
            // window only while more than windowClipTime of audio is left (TranscribeTask.swift:112-115): its 1 s
            // default would skip a piece of a second or less, so it is the shortest speech kept, 0.25 s.
            let options = DecodingOptions(task: .transcribe, language: language, usePrefillPrompt: true,
                                          detectLanguage: false, skipSpecialTokens: true, withoutTimestamps: false,
                                          windowClipTime: 0.25, suppressBlank: true, chunkingStrategy: nil)
            let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
            var out: [DecodedSegment] = []
            for result in results {
                addTimings(result.timings)
                for s in result.segments {
                    out.append(DecodedSegment(start: Double(s.start), end: Double(s.end), text: s.text,
                                              logprob: Double(s.avgLogprob), temperature: Double(s.temperature),
                                              compression: Double(s.compressionRatio)))
                }
            }
            return out
        }
    }
}

/// WhisperKit's EnergyVAD (frames of 0.1 s) as the pipeline's voice detector, with the threshold EnergyThreshold
/// computes for each window it is given (SpeechSpans.swift) in place of its fixed default of 0.02.
/// EnergyVAD(energyThreshold:) is its convenience init (EnergyVAD.swift:16-28 in v1.1.1).
struct EnergyDetector: VoiceDetector {
    /// What the engine note calls it.
    static let name = "energy VAD"
    private let frame = EnergyVAD().frameLengthSamples

    var frameSamples: Int { frame }

    func activity(_ samples: [Float]) -> [Bool] {
        EnergyVAD(energyThreshold: EnergyThreshold.adaptive(samples, frame: frame)).voiceActivity(in: samples)
    }
}

/// Holds one loaded model at a time (a phone has memory for one): ModelSlot, so a second caller waits for a load in
/// progress instead of loading a second model beside it.
final class EngineHost: Sendable {
    private let slot = ModelSlot<WhisperEngine>()

    /// The model, loaded from `folder` unless it is the one already loaded. `fresh` is true when it was loaded now.
    func engine(_ model: String, folder: URL) async throws -> (engine: WhisperEngine, fresh: Bool) {
        let (engine, fresh) = try await slot.get(model) { try await WhisperEngine.load(model: model, folder: folder) }
        return (engine, fresh)
    }

    func unload() async {
        await slot.unload()
    }
}
