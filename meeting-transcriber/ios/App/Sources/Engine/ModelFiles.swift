import Foundation
import MTCoreKit

/// The tokenizer of a model: WhisperKit looks for tokenizer.json in the model's folder and fetches it from the Hub's
/// unpinned main branch when it is missing (ModelUtilities.loadTokenizer). The catalogue therefore pins it too: each
/// model's "tokenizer" names an openai/whisper-* repository at one revision, with every file's size and sha256, and the
/// files are put in the model's folder.
struct TokenizerFiles: Sendable, Equatable, Decodable {
    let repo: String
    let revision: String
    /// {repo}, {revision} and {path} filled in.
    let url: String
    let files: [CatalogueFile]

    func downloadURL(_ file: CatalogueFile) -> URL? {
        URL(string: url.replacingOccurrences(of: "{repo}", with: repo)
            .replacingOccurrences(of: "{revision}", with: revision)
            .replacingOccurrences(of: "{path}", with: file.path))
    }
}

/// One file to have: where it comes from and where it goes in the model's folder.
struct ModelItem: Sendable, Equatable {
    let file: CatalogueFile
    let source: URL
}

/// The models on disk: <models>/<model id>/ with the catalogue's files, and .verified.json, the paths whose sha256 was
/// found right (with their size), so a file is hashed once.
struct ModelFiles: Sendable {
    let catalogue: ModelCatalogue
    let tokenizers: [String: TokenizerFiles]
    let root: URL

    enum Problem: LocalizedError, Equatable {
        case noTokenizer(String)
        case url(String)

        var errorDescription: String? {
            switch self {
            case .noTokenizer(let id): return "The model catalogue has no tokenizer for \(id)."
            case .url(let path): return "The model catalogue gives no download address for \(path)."
            }
        }
    }

    /// Reads model_catalogue.json: the catalogue (checked by ModelCatalogue) and each model's tokenizer.
    init(catalogueData data: Data, root: URL) throws {
        struct Extras: Decodable {
            struct Model: Decodable {
                let id: String
                let tokenizer: TokenizerFiles?
            }
            let models: [Model]
        }
        catalogue = try ModelCatalogue(data: data)
        var tokenizers: [String: TokenizerFiles] = [:]
        for m in try JSONDecoder().decode(Extras.self, from: data).models {
            guard let t = m.tokenizer else { throw Problem.noTokenizer(m.id) }
            tokenizers[m.id] = t
        }
        self.tokenizers = tokenizers
        self.root = root
    }

    func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    /// Every file of a model, the tokenizer's included.
    func items(_ model: CatalogueModel) throws -> [ModelItem] {
        guard let tokenizer = tokenizers[model.id] else { throw Problem.noTokenizer(model.id) }
        var out: [ModelItem] = []
        for f in model.files {
            guard let url = catalogue.downloadURL(model: model, file: f) else { throw Problem.url(f.path) }
            out.append(ModelItem(file: f, source: url))
        }
        for f in tokenizer.files {
            guard let url = tokenizer.downloadURL(f) else { throw Problem.url(f.path) }
            out.append(ModelItem(file: f, source: url))
        }
        return out
    }

    /// All the bytes a model takes on disk, the tokenizer's included.
    func totalBytes(_ model: CatalogueModel) -> Int64 {
        model.bytes + (tokenizers[model.id]?.files.reduce(Int64(0)) { $0 + $1.size } ?? 0)
    }

    func sizes(_ model: CatalogueModel) -> [String: Int64] {
        var out: [String: Int64] = [:]
        let base = folder(model.id)
        for item in (try? items(model)) ?? [] {
            let path = base.appendingPathComponent(item.file.path).path
            if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber {
                out[item.file.path] = size.int64Value
            }
        }
        return out
    }

    private func verifiedURL(_ id: String) -> URL { folder(id).appendingPathComponent(".verified.json") }

    /// The files whose hash was found right, as long as they still have that size.
    func verified(_ model: CatalogueModel) -> Set<String> {
        guard let data = try? Data(contentsOf: verifiedURL(model.id)),
              let record = try? JSONDecoder().decode([String: Int64].self, from: data) else { return [] }
        let sizes = sizes(model)
        return Set(record.filter { sizes[$0.key] == $0.value }.keys)
    }

    func markVerified(_ model: CatalogueModel, _ file: CatalogueFile) throws {
        var record: [String: Int64] = [:]
        if let data = try? Data(contentsOf: verifiedURL(model.id)) {
            record = (try? JSONDecoder().decode([String: Int64].self, from: data)) ?? [:]
        }
        record[file.path] = file.size
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        try e.encode(record).write(to: verifiedURL(model.id), options: .atomic)
    }

    /// What is left to do for every file of a model (ModelCatalogue.plan's rule, the tokenizer's files included).
    func plan(_ model: CatalogueModel) -> [FileCheck] {
        let sizes = sizes(model)
        let verified = verified(model)
        let files = ((try? items(model)) ?? []).map(\.file)
        return files.compactMap { f in
            let have = sizes[f.path] ?? 0
            if have > f.size { return .replace(f) }
            if have < f.size { return .download(f, have: have) }
            return verified.contains(f.path) ? nil : .verify(f)
        }
    }

    /// Every file there with its size and its hash checked.
    func isInstalled(_ model: CatalogueModel) -> Bool { plan(model).isEmpty }

    /// The ids of the models that are complete on disk.
    var installed: Set<String> { Set(catalogue.models.filter(isInstalled).map(\.id)) }

    /// The bytes still to download for a model.
    func remainingBytes(_ model: CatalogueModel) -> Int64 {
        let sizes = sizes(model)
        return ((try? items(model)) ?? []).reduce(Int64(0)) { total, item in
            let have = sizes[item.file.path] ?? 0
            return total + (have > item.file.size ? item.file.size : item.file.size - have)
        }
    }

    /// The bytes a model's folder holds now.
    func bytesOnDisk(_ model: CatalogueModel) -> Int64 { sizes(model).values.reduce(0, +) }

    func remove(_ model: CatalogueModel) throws {
        let f = folder(model.id)
        if FileManager.default.fileExists(atPath: f.path) { try FileManager.default.removeItem(at: f) }
    }

    /// Checks every file of a model that is there in full but not yet checked: a wrong hash deletes the file. `hash`
    /// gives a file's lower-case hex sha256 (CryptoKit on the phone). Returns the paths that were damaged.
    func verify(_ model: CatalogueModel, hash: (URL) throws -> String) throws -> [String] {
        var damaged: [String] = []
        for check in plan(model) {
            switch check {
            case .verify(let f):
                let url = folder(model.id).appendingPathComponent(f.path)
                if f.matches(size: f.size, sha256: try hash(url)) {
                    try markVerified(model, f)
                } else {
                    try? FileManager.default.removeItem(at: url)
                    damaged.append(f.path)
                }
            case .replace(let f):
                try? FileManager.default.removeItem(at: folder(model.id).appendingPathComponent(f.path))
            case .download:
                break
            }
        }
        return damaged
    }
}
