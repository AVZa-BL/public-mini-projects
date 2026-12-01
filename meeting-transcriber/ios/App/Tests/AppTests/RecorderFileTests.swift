import Foundation
import XCTest
import MTCoreKit
@testable import MeetingTranscriber

/// The recorder's file writing, fed with synthetic samples as the audio tap would feed it (no microphone).
final class RecorderFileTests: XCTestCase {
    func testTheSinkWritesSixteenBitPcmThatReadsBack() throws {
        let url = try TestFiles.temporaryFolder().appendingPathComponent(MeetingFiles.audio)
        let sink = try CaptureSink(file: url)
        sink.start()
        let samples = Synth.tone(7, amplitude: 0.5)
        for start in stride(from: 0, to: samples.count, by: 4096) {          // tap-sized blocks
            sink.consume(Array(samples[start..<min(samples.count, start + 4096)]))
        }
        XCTAssertEqual(sink.recordedSeconds, 7, accuracy: 1e-9)
        XCTAssertEqual(sink.takePeak(), 0.5, accuracy: 0.001)
        XCTAssertEqual(sink.finish(), samples.count * 2)
        XCTAssertNil(sink.writeFailure)

        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.count, WavHeader.size + samples.count * 2)
        let info = try XCTUnwrap(WavHeader.parse(data))
        XCTAssertEqual(info, WavHeader.parse(WavHeader.make(dataBytes: samples.count * 2)))
        XCTAssertEqual(info.sampleRate, 16000)
        XCTAssertEqual(info.channels, 1)
        XCTAssertEqual(info.bitsPerSample, 16)
        let audio = try WavFileAudio(url: url)
        XCTAssertEqual(audio.sampleCount, samples.count)
        let back = try audio.samples(0..<samples.count)
        for i in stride(from: 0, to: samples.count, by: 997) {
            XCTAssertEqual(back[i], Float(Int16(samples[i] * 32767)) / 32768, accuracy: 1e-6)
        }
        XCTAssertEqual(try audio.samples(samples.count - 10..<samples.count + 50).count, 10)
    }

    func testSamplesAreClippedAndConvertedAsTheMacAppConvertsThem() throws {
        let url = try TestFiles.temporaryFolder().appendingPathComponent(MeetingFiles.audio)
        let sink = try CaptureSink(file: url)
        sink.start()
        sink.consume([1.5, -1.5, 0.25, -0.25, 0])
        sink.finish()
        let data = try Data(contentsOf: url).dropFirst(WavHeader.size)
        let values = stride(from: data.startIndex, to: data.endIndex, by: 2).map {
            Int16(bitPattern: UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8)
        }
        XCTAssertEqual(values, [32767, -32767, 8191, -8191, 0])
    }

    func testNothingIsKeptWhilePaused() throws {
        let url = try TestFiles.temporaryFolder().appendingPathComponent(MeetingFiles.audio)
        let sink = try CaptureSink(file: url)
        sink.start()
        sink.consume(Synth.tone(1, amplitude: 0.2))
        sink.setPaused(true)
        XCTAssertTrue(sink.isPaused)
        sink.consume(Synth.tone(2, amplitude: 0.2))
        sink.setPaused(false)
        sink.consume(Synth.tone(1, amplitude: 0.2))
        XCTAssertEqual(sink.recordedSeconds, 2, accuracy: 1e-9)
        XCTAssertEqual(sink.finish(), 2 * 32000)
    }

    func testTheLiveTrackGetsWhatIsRecorded() throws {
        let sink = try CaptureSink(file: nil)                               // the speed check's discard sink
        let track = LiveTrack(granularity: .normal)
        sink.setLive(track)
        sink.start()
        sink.consume(Synth.tone(3, amplitude: 0.3))
        XCTAssertEqual(track.fed, 48000)
        XCTAssertEqual(sink.finish(), 0)
    }

    func testTheHeaderIsPatchedEveryFiveSecondsSoACutRecordingKeepsItsAudio() throws {
        let url = try TestFiles.temporaryFolder().appendingPathComponent(MeetingFiles.audio)
        let writer = try WavFileWriter(url: url)
        let block = [Int16](repeating: 1000, count: 16000)
        for _ in 0..<6 { writer.append(block) }                            // 6 s, never closed: the app was killed
        let header = try XCTUnwrap(WavHeader.parse(try Data(contentsOf: url)))
        XCTAssertEqual(header.dataBytes, 5 * 32000)                         // the last patch, at 5 s
        // Start-up: the header gets the sizes from the file's length, and the half sample at the end comes off.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x7F]))
        try handle.close()
        XCTAssertEqual(try WavHeader.repair(fileAt: url), 6 * 32000)
        XCTAssertEqual(try WavFileAudio(url: url).sampleCount, 6 * 16000)
        XCTAssertEqual(WavHeader.parse(try Data(contentsOf: url))?.dataBytes, 6 * 32000)
        writer.close()
    }
}
