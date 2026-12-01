import Foundation

// The models the iPhone can download (App/Resources/model_catalogue.json): Hugging Face
// argmaxinc/whisperkit-coreml at one pinned revision, every file with its size and sha256. A model counts as installed
// only when every file has its size and its sha256; the app computes the hash, this file says what to check.

public struct CatalogueFile: Sendable, Equatable, Codable {
    /// The path inside the model's folder, e.g. "AudioEncoder.mlmodelc/weights/weight.bin".
    public let path: String
    public let size: Int64
    /// Lower-case hex.
    public let sha256: String

    /// Whether a downloaded file is this one (the hash in either case of hex).
    public func matches(size: Int64, sha256 hash: String) -> Bool {
        size == self.size && hash.lowercased() == sha256
    }
}

public struct CatalogueModel: Sendable, Equatable, Codable {
    /// The folder name in the repository, which WhisperKit also uses as the model's name.
    public let id: String
    /// tiny 1, base 2, small 3, large/turbo 4.
    public let rank: Int
    public let family: String
    /// The sum of the file sizes.
    public let bytes: Int64
    /// The name Settings shows, e.g. "Large (turbo), 627 MB".
    public let label: String
    public let files: [CatalogueFile]

    public var ladderModel: LadderModel { LadderModel(id: id, rank: rank, family: family, bytes: bytes) }
}

/// What to do with one file of a model, given what is on disk.
public enum FileCheck: Sendable, Equatable {
    /// Missing (`have` 0) or cut short: fetch the rest.
    case download(CatalogueFile, have: Int64)
    /// Its full size, not yet checked: compute the sha256 and compare (a mismatch: delete it, "Download damaged; try
    /// again").
    case verify(CatalogueFile)
    /// Larger than it should be: delete it and download again.
    case replace(CatalogueFile)
}

public struct ModelCatalogue: Sendable, Equatable, Codable {
    public let schema: Int
    public let repo: String
    public let revision: String
    /// The download URL of a file: {repo}, {revision}, {model} and {path} filled in.
    public let url: String
    /// The ladder, largest first.
    public let models: [CatalogueModel]

    public enum Problem: Error, Equatable {
        case schema(Int)
        case sizes(String)
        case hash(String)
        case ranks
        case url(String)
    }

    public init(data: Data) throws {
        self = try JSONDecoder().decode(ModelCatalogue.self, from: data)
        try validate()
    }

    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url))
    }

    /// The catalogue's own consistency: schema 1, each model's bytes the sum of its files, every sha256 64 hex digits,
    /// ranks unique, a URL template with every field.
    public func validate() throws {
        guard schema == 1 else { throw Problem.schema(schema) }
        for m in models {
            guard m.files.reduce(Int64(0), { $0 + $1.size }) == m.bytes else { throw Problem.sizes(m.id) }
            for f in m.files {
                let hex = f.sha256.unicodeScalars
                guard hex.count == 64, hex.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
                    throw Problem.hash("\(m.id)/\(f.path)")
                }
            }
        }
        guard Set(models.map(\.rank)).count == models.count else { throw Problem.ranks }
        for field in ["{repo}", "{revision}", "{model}", "{path}"] where !url.contains(field) {
            throw Problem.url(field)
        }
    }

    public func model(_ id: String) -> CatalogueModel? { models.first { $0.id == id } }

    /// The speed check's ladder.
    public var ladder: [LadderModel] { models.map(\.ladderModel) }

    /// Where a file is downloaded from: always the pinned revision.
    public func downloadURL(model: CatalogueModel, file: CatalogueFile) -> URL? {
        URL(string: url.replacingOccurrences(of: "{repo}", with: repo)
            .replacingOccurrences(of: "{revision}", with: revision)
            .replacingOccurrences(of: "{model}", with: model.id)
            .replacingOccurrences(of: "{path}", with: file.path))
    }

    /// What is left to do for a model: `sizes` are the sizes on disk by path (a missing path: not there), `verified`
    /// the paths whose sha256 was already found right. Empty: installed.
    public func plan(_ model: CatalogueModel, sizes: [String: Int64], verified: Set<String>) -> [FileCheck] {
        model.files.compactMap { f in
            let have = sizes[f.path] ?? 0
            if have > f.size { return .replace(f) }
            if have < f.size { return .download(f, have: have) }
            return verified.contains(f.path) ? nil : .verify(f)
        }
    }

    /// The bytes still to download for a model.
    public func remainingBytes(_ model: CatalogueModel, sizes: [String: Int64]) -> Int64 {
        model.files.reduce(Int64(0)) { total, f in
            let have = sizes[f.path] ?? 0
            return total + (have > f.size ? f.size : f.size - have)
        }
    }
}
