import Foundation
import XCTest
@testable import MTCoreKit

/// The 44-byte header against the Mac app's WavWriter layout, its round trip, and the repair of a file cut short.
final class WavHeaderTests: XCTestCase {
    func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mtcorekit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testTheEmptyHeaderIsTheMacAppsBytes() {
        // WavWriter.header(dataBytes: 0): RIFF 36 WAVE, fmt 16 PCM mono 16000 32000 2 16, data 0.
        let want: [UInt8] = [0x52, 0x49, 0x46, 0x46, 0x24, 0, 0, 0, 0x57, 0x41, 0x56, 0x45,
                             0x66, 0x6D, 0x74, 0x20, 0x10, 0, 0, 0, 0x01, 0, 0x01, 0, 0x80, 0x3E, 0, 0, 0x00, 0x7D, 0, 0, 0x02, 0, 0x10, 0,
                             0x64, 0x61, 0x74, 0x61, 0, 0, 0, 0]
        XCTAssertEqual([UInt8](WavHeader.make(dataBytes: 0)), want)
        XCTAssertEqual(WavHeader.bytesPerSecond, 32000)
    }

    func testRoundTrip() throws {
        for bytes in [0, 2, 32000, 115_200_000, 921_600_000] {
            let info = try XCTUnwrap(WavHeader.parse(WavHeader.make(dataBytes: bytes)))
            XCTAssertEqual(info, WavInfo(format: 1, channels: 1, sampleRate: 16000, byteRate: 32000, blockAlign: 2,
                                         bitsPerSample: 16, riffSize: 36 + bytes, dataBytes: bytes))
        }
        XCTAssertNil(WavHeader.parse(Data(count: 44)))
        XCTAssertNil(WavHeader.parse(WavHeader.make(dataBytes: 0).prefix(43)))
        XCTAssertEqual(WavHeader.seconds(dataBytes: 115_200_000), 3600)
    }

    func testDataBytesAreWholeSamples() {
        XCTAssertEqual(WavHeader.dataBytes(fileSize: 0), 0)
        XCTAssertEqual(WavHeader.dataBytes(fileSize: 44), 0)
        XCTAssertEqual(WavHeader.dataBytes(fileSize: 45), 0)
        XCTAssertEqual(WavHeader.dataBytes(fileSize: 46), 2)
        XCTAssertEqual(WavHeader.dataBytes(fileSize: 44 + 32001), 32000)
    }

    func testPatchWritesTheSizesAndKeepsWriting() throws {
        let url = try temporaryFolder().appendingPathComponent("audio.wav")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: WavHeader.make(dataBytes: 0)))
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 1, count: 6400))
        try WavHeader.patch(handle, dataBytes: 6400)
        try handle.write(contentsOf: Data(repeating: 2, count: 100))      // still at the end
        try handle.close()
        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.count, 44 + 6500)
        XCTAssertEqual(WavHeader.parse(data)?.dataBytes, 6400)
    }

    func testRepairOfARecordingCutShort() throws {
        let folder = try temporaryFolder()
        // A crash before the first patch: the header says 0, the samples are there, the last one half written.
        let cut = folder.appendingPathComponent("cut.wav")
        XCTAssertTrue(FileManager.default.createFile(atPath: cut.path, contents: WavHeader.make(dataBytes: 0) + Data(repeating: 7, count: 32001)))
        XCTAssertEqual(try WavHeader.repair(fileAt: cut), 32000)
        let data = try Data(contentsOf: cut)
        XCTAssertEqual(data.count, 44 + 32000)
        XCTAssertEqual(WavHeader.parse(data)?.dataBytes, 32000)
        XCTAssertEqual(WavHeader.parse(data)?.riffSize, 36 + 32000)
        XCTAssertEqual(data.suffix(32000), Data(repeating: 7, count: 32000))
        // A header written only in part.
        let short = folder.appendingPathComponent("short.wav")
        XCTAssertTrue(FileManager.default.createFile(atPath: short.path, contents: WavHeader.make(dataBytes: 0).prefix(10)))
        XCTAssertEqual(try WavHeader.repair(fileAt: short), 0)
        XCTAssertEqual(try Data(contentsOf: short), WavHeader.make(dataBytes: 0))
    }

    func testTheSpeedCheckClipHasThisHeader() throws {
        let data = try Data(contentsOf: Fixtures.url("speedcheck/clip.wav"))
        let info = try XCTUnwrap(WavHeader.parse(data))
        XCTAssertEqual(info.sampleRate, 16000)
        XCTAssertEqual(info.channels, 1)
        XCTAssertEqual(info.bitsPerSample, 16)
        XCTAssertEqual(info.dataBytes, data.count - 44)
        XCTAssertEqual(WavHeader.seconds(dataBytes: info.dataBytes), Fixtures.contract.clipS)
    }
}
