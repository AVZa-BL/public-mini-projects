import Foundation

// The 44-byte header of the phone's audio.wav: 16 kHz, mono, 16-bit PCM, the format mt.py reads and Whisper wants.
// A port of the Mac app's WavWriter.header (app/Sources/Core/WavWriter.swift:83-92). The recorder writes the header
// with size 0, then patches the sizes every 5 s; at start-up a recording that was cut short gets its sizes repaired
// from the file's length (FORMAT.md section 2).

/// What a 44-byte header says.
public struct WavInfo: Sendable, Equatable {
    public let format: Int
    public let channels: Int
    public let sampleRate: Int
    public let byteRate: Int
    public let blockAlign: Int
    public let bitsPerSample: Int
    /// The RIFF chunk's size: 36 + dataBytes.
    public let riffSize: Int
    public let dataBytes: Int
}

public enum WavHeader {
    public static let size = 44
    public static let sampleRate = 16000
    public static let channels = 1
    public static let bitsPerSample = 16
    /// 32,000: 115.2 MB an hour.
    public static let bytesPerSecond = sampleRate * channels * bitsPerSample / 8

    /// WavWriter.header(dataBytes:): RIFF, WAVE, a 16-byte fmt chunk (PCM 1, mono, 16 kHz, 32,000 B/s, block 2,
    /// 16 bits), then the data chunk's header.
    public static func make(dataBytes: Int) -> Data {
        func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }
        func le16(_ v: Int) -> [UInt8] { (0..<2).map { UInt8((v >> (8 * $0)) & 0xFF) } }
        var bytes: [UInt8] = []
        bytes += Array("RIFF".utf8) + le32(36 + dataBytes) + Array("WAVE".utf8)
        bytes += Array("fmt ".utf8) + le32(16) + le16(1) + le16(channels) + le32(sampleRate) + le32(bytesPerSecond)
            + le16(channels * bitsPerSample / 8) + le16(bitsPerSample)
        bytes += Array("data".utf8) + le32(dataBytes)
        return Data(bytes)
    }

    /// Reads a header in exactly this layout (RIFF/WAVE, fmt of 16 bytes, then data); nil for anything else.
    public static func parse(_ data: Data) -> WavInfo? {
        let b = [UInt8](data.prefix(size))
        guard b.count == size else { return nil }
        func u32(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24 }
        func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func tag(_ i: Int) -> String { String(decoding: b[i..<(i + 4)], as: UTF8.self) }
        guard tag(0) == "RIFF", tag(8) == "WAVE", tag(12) == "fmt ", u32(16) == 16, tag(36) == "data" else { return nil }
        return WavInfo(format: u16(20), channels: u16(22), sampleRate: u32(24), byteRate: u32(28), blockAlign: u16(32),
                       bitsPerSample: u16(34), riffSize: u32(4), dataBytes: u32(40))
    }

    /// The data size a file of `fileSize` bytes holds: everything after the header, rounded down to whole samples.
    public static func dataBytes(fileSize: Int) -> Int {
        let after = max(0, fileSize - size)
        let sample = channels * bitsPerSample / 8
        return after - after % sample
    }

    public static func seconds(dataBytes: Int) -> Double { Double(dataBytes) / Double(bytesPerSecond) }

    /// Writes the sizes into the header of an open file and leaves the position at its end (the recorder's patch).
    public static func patch(_ handle: FileHandle, dataBytes: Int) throws {
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: make(dataBytes: dataBytes))
        try handle.seekToEnd()
    }

    /// Repairs the audio.wav of a recording that was cut short: the sizes from the file's length, a partial sample at
    /// the end cut off, a missing or short header written. Returns the data bytes the file now holds.
    @discardableResult
    public static func repair(fileAt url: URL) throws -> Int {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let length = Int(try handle.seekToEnd())
        let data = dataBytes(fileSize: length)
        if length > size + data { try handle.truncate(atOffset: UInt64(size + data)) }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: make(dataBytes: data))
        try handle.synchronize()
        return data
    }
}
