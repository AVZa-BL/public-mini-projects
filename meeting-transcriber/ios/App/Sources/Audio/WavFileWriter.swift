import Foundation
import MTCoreKit

/// audio.wav as it is recorded: 16 kHz, mono, 16-bit PCM (the format of the Mac app's WavWriter, which mt.py reads and
/// Whisper wants). The sizes in the header are patched and the file is flushed to disk every 5 s of audio, so a
/// recording cut short loses at most that much, and the start-up repair (WavHeader.repair) finds a valid file.
/// Not thread-safe: one queue writes (CaptureSink's).
final class WavFileWriter {
    /// How much audio may be written between two patches of the header.
    static let syncEverySamples = 5 * WavHeader.sampleRate

    private let handle: FileHandle
    private(set) var samples = 0
    private var sinceSync = 0
    private(set) var failure: Error?

    init(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: WavHeader.make(dataBytes: 0))
        try handle.synchronize()
    }

    var dataBytes: Int { samples * 2 }

    /// Appends samples; after the first failure (disk full) nothing more is written, and `failure` says why.
    func append(_ chunk: [Int16]) {
        guard !chunk.isEmpty, failure == nil else { return }
        var little = chunk.map { $0.littleEndian }
        let data = little.withUnsafeMutableBytes { Data($0) }
        do {
            try handle.write(contentsOf: data)
            samples += chunk.count
            sinceSync += chunk.count
            if sinceSync >= Self.syncEverySamples { try sync() }
        } catch {
            failure = error
        }
    }

    /// Writes the sizes into the header and flushes the file.
    func sync() throws {
        sinceSync = 0
        try WavHeader.patch(handle, dataBytes: dataBytes)
        try handle.synchronize()
    }

    func close() {
        try? sync()
        try? handle.close()
    }
}
