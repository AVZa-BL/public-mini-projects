// iOS only: TapConverter is in Audio/Recorder.swift, which tools/core_tests.sh does not build (on a Mac AVFoundation
// imports, yet the type is not there).
#if os(iOS) && canImport(AVFoundation)
import AVFoundation
import Foundation
import XCTest
import MTCoreKit
@testable import MeetingTranscriber

/// The tap's conversion with synthetic buffers, as the microphone delivers them: 48 kHz stereo in, 16 kHz mono in
/// audio.wav (AVFoundation, so on the simulator only).
final class RecorderConverterTests: XCTestCase {
    func testA48kStereoTapBecomes16kMonoInTheFile() throws {
        let url = try TestFiles.temporaryFolder().appendingPathComponent(MeetingFiles.audio)
        let sink = try CaptureSink(file: url)
        sink.start()
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2,
                                                 interleaved: false))
        let converter = try TapConverter(input: format, sink: sink)
        let frames = 4800                                    // 0.1 s per buffer, 2 s in all
        for b in 0..<20 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
            buffer.frameLength = AVAudioFrameCount(frames)
            let channels = try XCTUnwrap(buffer.floatChannelData)
            for i in 0..<frames {
                channels[0][i] = 0.5 * sin(2 * Float.pi * 440 * Float(b * frames + i) / 48000)   // the left only
                channels[1][i] = 0
            }
            converter.process(buffer)
        }
        let bytes = sink.finish()
        // About 2 s at 16 kHz: the rate converter may hold back a few samples of its filter.
        XCTAssertEqual(Double(bytes / 2) / 16000, 2, accuracy: 0.05)
        // Both channels averaged into one: the peak is half the left channel's.
        let samples = try WavFileAudio(url: url).samples(0..<(bytes / 2))
        XCTAssertEqual(samples.map { abs($0) }.max() ?? 0, 0.25, accuracy: 0.03)
    }
}
#endif
