import Foundation
import CryptoKit
import MTCoreKit

/// Downloads a model's files from the catalogue's pinned revision with a background URLSession (the transfer goes on
/// when the app is in the background), one file at a time, and checks every file's sha256 before the model counts as
/// installed (spec section 9). A failed transfer keeps its resume data, and the next try starts from it. "Wi-Fi only"
/// uses a session that may not use the cellular network.
final class ModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    enum Problem: LocalizedError {
        case http(Int, String)
        case noSpace(needed: Int64, free: Int64)
        case damaged([String])

        var errorDescription: String? {
            switch self {
            case .http(let status, let path): return "The download of \(path) failed (HTTP \(status))."
            case .noSpace(let needed, let free):
                return "Not enough free space: the model needs \(Self.mb(needed)), \(Self.mb(free)) are free."
            case .damaged: return "Download damaged; try again."
            }
        }

        static func mb(_ bytes: Int64) -> String { "\(Int((Double(bytes) / 1_000_000).rounded())) MB" }
    }

    private struct Pending {
        let destination: URL
        let continuation: CheckedContinuation<Void, Error>
        let progress: @Sendable (Int64) -> Void
    }

    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]
    private var resumeData: [URL: Data] = [:]
    private var sessions: [Bool: URLSession] = [:]
    private var finishEvents: [CheckedContinuation<Void, Never>] = []
    /// Where a finished transfer goes when the app was not running when it ended (from the catalogue).
    private let destination: @Sendable (URL) -> URL?
    private let identifierPrefix: String

    init(identifierPrefix: String, destination: @escaping @Sendable (URL) -> URL?) {
        self.identifierPrefix = identifierPrefix
        self.destination = destination
        super.init()
    }

    static func sessionIdentifier(prefix: String, wifiOnly: Bool) -> String {
        "\(prefix).models.\(wifiOnly ? "wifi" : "any")"
    }

    /// The session for this setting, made once (a background session's identifier may be used by one session only).
    private func session(wifiOnly: Bool) -> URLSession {
        lock.lock(); defer { lock.unlock() }
        if let s = sessions[wifiOnly] { return s }
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier(prefix: identifierPrefix,
                                                                                               wifiOnly: wifiOnly))
        config.allowsCellularAccess = !wifiOnly
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        sessions[wifiOnly] = s
        return s
    }

    /// The app was launched or woken for a background session's events (AppDelegate): the session is made again, and
    /// this returns once its events are delivered.
    func handleEvents(identifier: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            finishEvents.append(continuation)
            lock.unlock()
            _ = session(wifiOnly: identifier.hasSuffix(".wifi"))
        }
    }

    /// Downloads every file of the model that is missing, then checks them. `progress` gets the model's bytes on disk.
    func install(_ model: CatalogueModel, files: ModelFiles, wifiOnly: Bool, freeBytes: Int64,
                 progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        let total = files.totalBytes(model)
        let left = files.remainingBytes(model)
        if left > 0 && Double(left) * 1.1 > Double(freeBytes) { throw Problem.noSpace(needed: left, free: freeBytes) }
        let folder = files.folder(model.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Files there in full are checked first, so a damaged one is fetched in this same run.
        var damaged = try files.verify(model, hash: Self.sha256)
        for item in try files.items(model) {
            try Task.checkCancellation()
            guard case .download? = files.plan(model).first(where: { $0.path == item.file.path }) else { continue }
            let target = folder.appendingPathComponent(item.file.path)
            try? FileManager.default.removeItem(at: target)          // a file cut short is fetched again whole
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let before = total - files.remainingBytes(model)
            try await fetch(item.source, to: target, wifiOnly: wifiOnly) { written in progress(before + written, total) }
            if let status = Self.status(of: target), status != 200 {
                try? FileManager.default.removeItem(at: target)
                throw Problem.http(status, item.file.path)
            }
            damaged += try files.verify(model, hash: Self.sha256)
        }
        progress(total - files.remainingBytes(model), total)
        if !files.isInstalled(model) {
            throw Problem.damaged(damaged.isEmpty ? files.plan(model).map(\.path) : damaged)
        }
    }

    // MARK: one transfer

    private func fetch(_ url: URL, to target: URL, wifiOnly: Bool, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let session = session(wifiOnly: wifiOnly)
        let box = TaskBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let task = self.start(url, session: session)
                box.set(task)
                self.register(task.taskIdentifier, Pending(destination: target, continuation: continuation,
                                                           progress: progress))
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    private func start(_ url: URL, session: URLSession) -> URLSessionDownloadTask {
        lock.lock()
        let data = resumeData.removeValue(forKey: url)
        lock.unlock()
        if let data { return session.downloadTask(withResumeData: data) }
        return session.downloadTask(with: url)
    }

    private func register(_ id: Int, _ p: Pending) {
        lock.lock()
        pending[id] = p
        lock.unlock()
    }

    private func take(_ id: Int) -> Pending? {
        lock.lock(); defer { lock.unlock() }
        return pending.removeValue(forKey: id)
    }

    private func peek(_ id: Int) -> Pending? {
        lock.lock(); defer { lock.unlock() }
        return pending[id]
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file must be moved before this returns. A transfer of an earlier launch has no waiting call: its place
        // comes from the catalogue.
        let source = downloadTask.originalRequest?.url
        guard let target = peek(downloadTask.taskIdentifier)?.destination ?? source.flatMap(destination) else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: target)
        try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.moveItem(at: location, to: target)
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        if status != 200 { Self.setStatus(status, of: target) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        peek(downloadTask.taskIdentifier)?.progress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, let url = task.originalRequest?.url,
           let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            lock.lock()
            resumeData[url] = data
            lock.unlock()
        }
        guard let waiting = take(task.taskIdentifier) else { return }
        if let error { waiting.continuation.resume(throwing: error) } else { waiting.continuation.resume() }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let waiting = finishEvents
        finishEvents.removeAll()
        lock.unlock()
        for continuation in waiting { continuation.resume() }
    }

    // MARK: files

    /// A non-200 answer is kept beside the file it replaced, so the waiting call can report it.
    private static func statusURL(_ target: URL) -> URL { target.appendingPathExtension("status") }

    private static func setStatus(_ status: Int, of target: URL) {
        try? Data("\(status)".utf8).write(to: statusURL(target))
    }

    static func status(of target: URL) -> Int? {
        guard let data = try? Data(contentsOf: statusURL(target)) else { return nil }
        try? FileManager.default.removeItem(at: statusURL(target))
        return Int(String(decoding: data, as: UTF8.self))
    }

    /// A file's sha256 in lower-case hex, read 4 MB at a time.
    static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 4 << 20), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// The transfer of one fetch, for its cancel handler.
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func set(_ task: URLSessionTask) {
        lock.lock()
        self.task = task
        let cancel = cancelled
        lock.unlock()
        if cancel { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

extension FileCheck {
    /// The path of the file it is about.
    var path: String {
        switch self {
        case .download(let f, _), .verify(let f), .replace(let f): return f.path
        }
    }
}
