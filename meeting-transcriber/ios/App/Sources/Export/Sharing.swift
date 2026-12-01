import Foundation
@preconcurrency import AVFoundation
import MTCoreKit

// What the Share menu hands over besides the export folder's files (FORMAT.md section 3): a smaller copy of the audio
// for messaging apps, and the zip for the Mac app.

enum Sharing {
    /// A copy of the audio as AAC in M4A, 64 kbit/s, mono (mt.py and the Mac app read it through ffmpeg). When the
    /// encoder does not take that bit rate it chooses its own.
    static func smallerCopy(of wav: URL, to target: URL) throws {
        let input = try AVAudioFile(forReading: wav)
        let format = input.processingFormat
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        var settings: [String: Any] = [AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: format.sampleRate,
                                       AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000]
        let output: AVAudioFile
        do {
            output = try AVAudioFile(forWriting: target, settings: settings, commonFormat: format.commonFormat,
                                     interleaved: format.isInterleaved)
        } catch {
            settings.removeValue(forKey: AVEncoderBitRateKey)
            output = try AVAudioFile(forWriting: target, settings: settings, commonFormat: format.commonFormat,
                                     interleaved: format.isInterleaved)
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000 * 10) else { throw RecorderError.format }
        while input.framePosition < input.length {
            try input.read(into: buffer)
            if buffer.frameLength == 0 { break }
            try output.write(from: buffer)
        }
    }

    /// The zip for the Mac app: <id>.zip holding the folder <id>/ with audio.wav and no transcript.json, so the Mac
    /// app lists it as a recording to transcribe once it is unzipped into its data folder. The system's own zip of a
    /// folder (NSFileCoordinator, forUploading) makes it.
    static func macZip(of meetingFolder: URL, in share: URL) throws -> URL {
        let id = meetingFolder.lastPathComponent
        let target = share.appendingPathComponent(MeetingFolder.zipName(folderName: id))
        try zip(meetingFolder, id: id, into: target, share: share, nested: false)
        // Apple documents the zip as "the zipped contents of the directory": if the folder itself is not its top
        // entry, the folder is put one level deeper and zipped again.
        if let names = ZipDirectory.entryNames(target), !names.isEmpty, !names.allSatisfy({ $0.hasPrefix(id + "/") }) {
            try zip(meetingFolder, id: id, into: target, share: share, nested: true)
        }
        return target
    }

    private static func zip(_ meetingFolder: URL, id: String, into target: URL, share: URL, nested: Bool) throws {
        let fm = FileManager.default
        let staging = share.appendingPathComponent("staging", isDirectory: true)
        let root = nested ? staging.appendingPathComponent(id, isDirectory: true) : staging
        let folder = root.appendingPathComponent(id, isDirectory: true)
        if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let audio = meetingFolder.appendingPathComponent(MeetingFiles.audio)
        let staged = folder.appendingPathComponent(MeetingFiles.audio)
        do {
            try fm.linkItem(at: audio, to: staged)                  // no second copy of the audio
        } catch {
            try fm.copyItem(at: audio, to: staged)
        }
        var coordinated: NSError?
        var failure: Error?
        let zipped = nested ? root : folder
        NSFileCoordinator().coordinate(readingItemAt: zipped, options: [.forUploading], error: &coordinated) { zip in
            do {
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.copyItem(at: zip, to: target)                 // the system deletes its zip when this returns
            } catch {
                failure = error
            }
        }
        if let coordinated { throw coordinated }
        if let failure { throw failure }
    }
}
