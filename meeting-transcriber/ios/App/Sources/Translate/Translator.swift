import Foundation
@preconcurrency import Translation
import MTCoreKit

// Offline translation with Apple's Translation framework, on the phone (spec section 2.6). Each speech line is
// translated from its own language (its tag) into the target; notes stay as they are; a line already in the target
// language stays too. A line whose language Apple does not translate keeps its text, and the file says how many.
// TranslationSession(installedSource:target:) (iOS 26.0) needs the pair installed; the Translation languages screen
// downloads pairs with the system's consent (.translationTask, prepareTranslation()).

enum TranslationProblem: LocalizedError, Equatable {
    /// The pair is supported but not downloaded: Settings > Translation languages.
    case notInstalled(source: String, target: String)
    case unsupportedTarget(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled(let source, let target):
            return "\(source) to \(target) is not downloaded yet: Settings > Translation languages."
        case .unsupportedTarget(let target): return "This iPhone cannot translate into \(target)."
        }
    }
}

struct Translator: Sendable {
    let table: LanguageTable
    /// Requests per call of translations(from:).
    static let batch = 40

    /// The languages Apple translates on this phone, by their language code (the Whisper code for most).
    static func supported() async -> [String: Locale.Language] {
        let languages = await LanguageAvailability().supportedLanguages
        var out: [String: Locale.Language] = [:]
        for language in languages {
            guard let code = language.languageCode?.identifier, out[code] == nil else { continue }
            out[code] = language
        }
        return out
    }

    /// languages.json's languages Apple can translate into, in mt.py's order.
    func targets() async -> [Language] {
        let supported = await Self.supported()
        return table.languages.filter { supported[$0.code] != nil }
    }

    /// Whether the pair is downloaded, supported but not downloaded, or not offered.
    static func status(from source: Locale.Language, to target: Locale.Language) async -> LanguageAvailability.Status {
        await LanguageAvailability().status(from: source, to: target)
    }

    func translate(_ document: TranscriptDocument, to target: Language) async throws -> Translation {
        let supported = await Self.supported()
        guard let goal = supported[target.code] else { throw TranslationProblem.unsupportedTarget(target.name) }
        var texts = [String?](repeating: nil, count: document.lines.count)
        var untranslated: [String: Int] = [:]
        var bySource: [String: [Int]] = [:]
        for (i, line) in document.lines.enumerated() where line.isSpeech && !(line.text ?? "").isEmpty {
            bySource[line.lang ?? "", default: []].append(i)
        }
        for code in bySource.keys.sorted() {
            let indices = bySource[code] ?? []
            if code == target.code { continue }
            let name = table.name(of: code) ?? code
            guard let source = supported[code] else {
                untranslated[name, default: 0] += indices.count
                continue
            }
            switch await Self.status(from: source, to: goal) {
            case .installed:
                break
            case .supported:
                throw TranslationProblem.notInstalled(source: name, target: target.name)
            case .unsupported:
                untranslated[name, default: 0] += indices.count
                continue
            @unknown default:
                untranslated[name, default: 0] += indices.count
                continue
            }
            let session = TranslationSession(installedSource: source, target: goal)
            for start in stride(from: 0, to: indices.count, by: Self.batch) {
                try Task.checkCancellation()
                let part = indices[start..<min(indices.count, start + Self.batch)]
                let requests = part.map {
                    TranslationSession.Request(sourceText: document.lines[$0].text ?? "", clientIdentifier: String($0))
                }
                for response in try await session.translations(from: requests) {
                    if let id = response.clientIdentifier.flatMap({ Int($0) }), texts.indices.contains(id) {
                        texts[id] = response.targetText
                    }
                }
            }
        }
        return Translation(language: target.name, texts: texts, untranslated: untranslated)
    }

    /// The languages of a document's speech that are not downloaded for `target` but could be, as (source, target).
    func missingPairs(_ document: TranscriptDocument, to target: Language) async -> [(Locale.Language, Locale.Language)] {
        let supported = await Self.supported()
        guard let goal = supported[target.code] else { return [] }
        let codes = Set(document.lines.compactMap { $0.isSpeech ? $0.lang : nil }).subtracting([target.code])
        var out: [(Locale.Language, Locale.Language)] = []
        for code in codes.sorted() {
            guard let source = supported[code] else { continue }
            if await Self.status(from: source, to: goal) == .supported { out.append((source, goal)) }
        }
        return out
    }
}
