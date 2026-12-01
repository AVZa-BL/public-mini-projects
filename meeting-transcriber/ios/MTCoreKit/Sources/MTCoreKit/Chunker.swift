import Foundation

// How speech is cut into chunks before each language decision: the constants of mt.py:22-38, resolve_granularity
// (mt.py:45-52), group_spans (mt.py:1287-1295), the voice detection settings of speech_spans (mt.py:2335-2363) and
// the adaptive re-cut decision, looks_mixed (mt.py:3462-3467) as decode_chunk uses it (mt.py:4054-4060).

/// (seconds a chunk reaches before it closes at the next pause, the pause in milliseconds that splits speech).
public enum Granularity: String, Sendable, CaseIterable, Codable {
    case coarse, normal, fine, finest, adaptive

    /// mt.py:28-31 GRANULARITY; adaptive cuts like normal and re-cuts a mixed-sounding chunk at finest.
    public var minS: Int {
        switch self {
        case .coarse: return 15
        case .normal, .adaptive: return 5
        case .fine: return 2
        case .finest: return 1
        }
    }

    public var pauseMs: Int {
        switch self {
        case .coarse: return 1000
        case .normal, .adaptive: return 700
        case .fine: return 350
        case .finest: return 200
        }
    }
}

/// A stretch of audio in samples, [start, end).
public struct SampleSpan: Sendable, Equatable, Codable {
    public var start: Int
    public var end: Int

    public init(start: Int, end: Int) {
        self.start = start
        self.end = end
    }
}

/// The voice detection options of one granularity (speech_spans, mt.py:2335-2363).
public struct VoiceDetection: Sendable, Equatable {
    public let minSilenceMs: Int
    public let minSpeechMs: Int
    public let maxSpeechS: Int
}

public enum Chunking {
    /// mt.py:22-24, 33, 37-38.
    public static let rate = 16000
    public static let chunkS = 30
    public static let minS = 5
    public static let liveCloseS = 3
    public static let splitConf = 0.99
    public static let splitSecond = 0.03
    /// speech_spans: max_speech_duration_s=CHUNK_S, min_speech_duration_ms=250; the audio is read in windows of
    /// VAD_WINDOW_S.
    public static let minSpeechMs = 250
    public static let vadWindowS = 600
    /// mt.py:32 AUTO_GRANULARITY: with no spoken language given, and with several.
    public static let autoGranularity: (anyLanguage: Granularity, severalLanguages: Granularity) = (.adaptive, .finest)

    public enum Problem: Error, Equatable {
        case unknownGranularity(String)
    }

    /// resolve_granularity (mt.py:45-52): nil or "auto" gives finest with several spoken languages, normal with one
    /// (it is forced: nothing to detect), adaptive with none; a preset name stays.
    public static func resolveGranularity(_ name: String?, languages: [String]) throws -> Granularity {
        if name == nil || name == "auto" {
            return languages.count > 1 ? autoGranularity.severalLanguages : languages.isEmpty ? autoGranularity.anyLanguage : .normal
        }
        guard let name, let granularity = Granularity(rawValue: name) else {
            throw Problem.unknownGranularity(name ?? "")
        }
        return granularity
    }

    /// The voice detection settings of a granularity: the pause that splits speech is its own.
    public static func voiceDetection(_ granularity: Granularity) -> VoiceDetection {
        VoiceDetection(minSilenceMs: granularity.pauseMs, minSpeechMs: minSpeechMs, maxSpeechS: chunkS)
    }

    /// group_spans (mt.py:1287-1295): speech spans merged into chunks of minS..maxS seconds, split at pauses. A span
    /// joins the last chunk while that chunk is shorter than minS and the joined chunk stays within maxS.
    public static func groupSpans(_ spans: [SampleSpan], rate: Int = rate, minS: Int = minS, maxS: Int = chunkS)
        -> [SampleSpan] {
        var chunks: [SampleSpan] = []
        for s in spans {
            if let last = chunks.last, last.end - last.start < minS * rate, s.end - last.start <= maxS * rate {
                chunks[chunks.count - 1].end = s.end
            } else {
                chunks.append(SampleSpan(start: s.start, end: s.end))
            }
        }
        return chunks
    }

    /// looks_mixed (mt.py:3462-3467): whether a chunk's probabilities (best first) suggest more than one language.
    public static func looksMixed(_ probs: LanguageProbabilities) -> Bool {
        guard let top = probs.first else { return false }
        let second = probs.count > 1 ? probs[1].p : 0.0
        return top.p < splitConf || second > splitSecond
    }

    /// decode_chunk (mt.py:4054-4060): an adaptive chunk without a forced language whose probabilities look mixed is
    /// cut again with voice detection at the finest pause and grouped with finest's minimum; when that gives two or
    /// more pieces, each piece gets its own language decision.
    public static func shouldRecut(_ granularity: Granularity, forced: String?, probs: LanguageProbabilities) -> Bool {
        granularity == .adaptive && (forced ?? "").isEmpty && looksMixed(probs)
    }
}
