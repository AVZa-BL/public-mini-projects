import Foundation

// Whisper's languages (shared/languages.json) and the language choice of one chunk: best_allowed, choose_language,
// runner_up (mt.py:1807-1836) and the decision of decode_unit (mt.py:3470-3486).

/// Whisper's probabilities for a chunk, best first: (language code, probability).
public typealias LanguageProbabilities = [(code: String, p: Double)]

public struct Language: Sendable, Equatable, Codable {
    public let code: String
    /// The English name the Mac app shows (and the name a translation file is called by).
    public let name: String
}

/// shared/languages.json: Whisper's 100 languages in mt.py's order, by the Mac app's names.
public struct LanguageTable: Sendable, Equatable {
    public let languages: [Language]
    public let lowConf: Double
    public let unlistedConf: Double

    public enum Problem: Error, Equatable {
        case schema(Int)
    }

    public init(data: Data) throws {
        struct File: Decodable {
            let schema: Int
            let low_conf: Double
            let unlisted_conf: Double
            let languages: [Language]
        }
        let file = try JSONDecoder().decode(File.self, from: data)
        guard file.schema == 1 else { throw Problem.schema(file.schema) }
        languages = file.languages
        lowConf = file.low_conf
        unlistedConf = file.unlisted_conf
    }

    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url))
    }

    public func name(of code: String) -> String? { languages.first { $0.code == code }?.name }

    public func code(of name: String) -> String? { languages.first { $0.name == name }?.code }
}

/// The language of one chunk (or piece of one).
public struct LanguageChoice: Sendable, Equatable {
    public var lang: String
    /// The probability of `lang`, rounded to 2 decimals; 1.0 for a forced language.
    public var conf: Double
    public var guess: Bool

    public init(lang: String, conf: Double, guess: Bool) {
        self.lang = lang
        self.conf = conf
        self.guess = guess
    }
}

public enum LanguageRule {
    /// mt.py:54 LOW_CONF: below it the line is a guess, and decode_unit decodes the runner-up as well.
    public static let lowConf = 0.5
    /// mt.py:55 UNLISTED_CONF: a language outside several chosen ones wins a chunk when Whisper is this sure of it.
    public static let unlistedConf = 0.7
    /// mt.py:56 UNLISTED_SURE: an unlisted language that won under this is checked: the best listed language is decoded
    /// too and the likelier decode kept (retryLanguage).
    public static let unlistedSure = 0.95

    /// Probabilities from WhisperKit's detectLangauge, which gives log-probabilities: exp of each, best first (a tie
    /// by code, so the order is the same on every run).
    public static func probabilities(fromLogProbabilities logs: [String: Double]) -> LanguageProbabilities {
        logs.map { (code: $0.key, p: exp($0.value)) }
            .sorted { $0.p > $1.p || ($0.p == $1.p && $0.code < $1.code) }
    }

    /// Python's dict(probs): the last pair of a code wins.
    static func table(_ probs: LanguageProbabilities) -> [String: Double] {
        var table: [String: Double] = [:]
        for pair in probs { table[pair.code] = pair.p }
        return table
    }

    /// Python's max(items, key=...): the first of the largest.
    static func first<T>(maxOf items: [T], by key: (T) -> Double) -> T? {
        var best: T?
        var bestKey = -Double.infinity
        for item in items {
            let k = key(item)
            if best == nil || k > bestKey {
                best = item
                bestKey = k
            }
        }
        return best
    }

    /// best_allowed (mt.py:1807-1813): the likeliest of the allowed languages (the first listed on a tie) with its own
    /// probability, not renormalised. nil when nothing is allowed.
    public static func bestAllowed(_ probs: LanguageProbabilities, allowed: [String]) -> (lang: String, conf: Double)? {
        let table = table(probs)
        guard let best = first(maxOf: allowed, by: { table[$0] ?? 0.0 }) else { return nil }
        return (best, PyText.round(table[best] ?? 0.0, 2))
    }

    /// choose_language (mt.py:1816-1829). `allowed` empty: any language.
    public static func choose(_ probs: LanguageProbabilities, allowed: [String]) -> LanguageChoice {
        guard let top = probs.first else {
            return LanguageChoice(lang: allowed.first ?? "en", conf: 0.0, guess: true)
        }
        if allowed.count > 1 && !allowed.contains(top.code) {
            if top.p >= unlistedConf {
                return LanguageChoice(lang: top.code, conf: PyText.round(top.p, 2), guess: true)
            }
            let best = bestAllowed(probs, allowed: allowed)!          // allowed has two or more
            return LanguageChoice(lang: best.lang, conf: best.conf, guess: false)
        }
        return LanguageChoice(lang: top.code, conf: PyText.round(top.p, 2), guess: false)
    }

    /// runner_up (mt.py:1832-1836): the likeliest allowed language other than `lang`, or nil.
    public static func runnerUp(_ probs: LanguageProbabilities, allowed: [String], lang: String) -> String? {
        let table = table(probs)
        return first(maxOf: allowed.filter { $0 != lang }, by: { table[$0] ?? 0.0 })
    }

    /// The first decision of decode_unit (mt.py:3472-3475): a forced language (the one language spoken) with conf 1.0
    /// and no detection, else choose_language.
    public static func decide(_ probs: LanguageProbabilities, allowed: [String], forced: String?) -> LanguageChoice {
        if let forced, !forced.isEmpty { return LanguageChoice(lang: forced, conf: 1.0, guess: false) }
        return choose(probs, allowed: allowed)
    }

    /// retry_language (mt.py): the second language to decode when the first choice is in doubt (never when forced).
    /// Unsure (conf below lowConf, not a guess): the runner-up among several allowed ones, or with none allowed
    /// Whisper's own second choice. An unlisted language that won (a guess) under unlistedSure: the best listed one.
    /// nil: decode once.
    public static func retryLanguage(_ probs: LanguageProbabilities, allowed: [String], forced: String?,
                                     choice: LanguageChoice) -> String? {
        if let forced, !forced.isEmpty { return nil }
        if choice.guess && allowed.count > 1 && !allowed.contains(choice.lang) && choice.conf < unlistedSure {
            return bestAllowed(probs, allowed: allowed)?.lang
        }
        guard !choice.guess, choice.conf < lowConf else { return nil }
        let other: String?
        if allowed.count > 1 {
            other = runnerUp(probs, allowed: allowed, lang: choice.lang)
        } else if allowed.isEmpty && probs.count > 1 {
            other = probs[1].code
        } else {
            other = nil
        }
        return other?.isEmpty == false ? other : nil
    }

    /// mean_logprob (mt.py:1839-1840): the mean log-probability of a decode; -infinity for no segments. Segments
    /// without a log-probability are left out of the mean.
    public static func meanLogprob(_ segments: [DecodedSegment]) -> Double {
        let values = segments.compactMap(\.logprob)
        guard !values.isEmpty else { return -.infinity }
        return values.reduce(0, +) / Double(values.count)
    }

    /// decode_unit (mt.py): decide, decode, and when in doubt decode the retry language too and keep the likelier one
    /// (by mean log-probability; the first on a tie). conf and guess stay those of the first choice.
    public static func decodeUnit(_ probs: LanguageProbabilities, allowed: [String], forced: String?,
                                  decode: (String) async throws -> [DecodedSegment]) async rethrows
        -> (segments: [DecodedSegment], choice: LanguageChoice) {
        var choice = decide(probs, allowed: allowed, forced: forced)
        var segments = try await decode(choice.lang)
        if let other = retryLanguage(probs, allowed: allowed, forced: forced, choice: choice) {
            let alternative = try await decode(other)
            if meanLogprob(alternative) > meanLogprob(segments) {
                segments = alternative
                choice.lang = other
            }
        }
        return (segments, choice)
    }
}
