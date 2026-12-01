import Foundation
@preconcurrency import AVFoundation
@preconcurrency import CallKit
import MTCoreKit

// The iPhone's microphone with as little processing as iOS allows (spec section 2.4): category playAndRecord, mode
// measurement ("minimize the amount of system-supplied signal processing"), no Bluetooth (a headset gives a narrow,
// voice-processed microphone), the built-in speaker. The tap's buffers are mixed to one channel and converted to
// 16 kHz Float32, then handed to the CaptureSink, which writes audio.wav. Recording goes on with the screen locked
// (UIBackgroundModes audio). A call or another app interrupts it; it starts again when the interruption ends.

enum RecorderError: LocalizedError {
    case microphoneDenied
    case noMicrophone
    case format

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Microphone access is off. Allow it under Settings > Privacy & Security > Microphone > Meeting Transcriber."
        case .noMicrophone: return "No microphone is available."
        case .format: return "The microphone's audio format could not be converted."
        }
    }
}

/// What happened to the recording.
enum RecorderEvent: Sendable, Equatable {
    /// A call or another app took the microphone: nothing is recorded until it ends.
    case interrupted(PauseReason)
    /// The interruption ended and the recording went on by itself.
    case resumed
    /// The interruption ended, but the recording could not start again: the person is asked.
    case needsResume
    /// Another microphone is in use now (its name).
    case routeChanged(String)
}

/// Converts the tap's buffers. Made and called outside any actor: the tap block runs on the audio engine's own thread,
/// and a block made on the main actor would be checked for it there.
final class TapConverter: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let mono: AVAudioFormat
    private let target: AVAudioFormat
    private let sink: CaptureSink

    init(input: AVAudioFormat, sink: CaptureSink) throws {
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: input.sampleRate, channels: 1,
                                       interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(WavHeader.sampleRate),
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: mono, to: target) else { throw RecorderError.format }
        self.mono = mono
        self.target = target
        self.converter = converter
        self.sink = sink
    }

    func tapBlock() -> AVAudioNodeTapBlock {
        { [self] buffer, _ in process(buffer) }
    }

    /// Every channel averaged into one at the buffer's own rate, then the rate converted (as the Mac app's
    /// CallRecorder does it).
    func process(_ buffer: AVAudioPCMBuffer) {
        guard let input = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard let one = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(frames)),
              let out = one.floatChannelData?[0] else { return }
        one.frameLength = AVAudioFrameCount(frames)
        if channels <= 1 {
            out.update(from: input[0], count: frames)
        } else {
            for i in 0..<frames {
                var sum: Float = 0
                for c in 0..<channels { sum += input[c][i] }
                out[i] = sum / Float(channels)
            }
        }
        let capacity = AVAudioFrameCount(Double(frames) * target.sampleRate / mono.sampleRate) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return one
        }
        guard status != .error, converted.frameLength > 0, let samples = converted.floatChannelData?[0] else { return }
        sink.consume(UnsafeBufferPointer(start: samples, count: Int(converted.frameLength)))
    }
}

@MainActor
final class Recorder {
    let sink: CaptureSink
    private let engine = AVAudioEngine()
    private var converter: TapConverter?
    private var observers: [NSObjectProtocol] = []
    private let calls = CXCallObserver()
    private var interrupted = false
    private(set) var running = false
    /// How the microphone was set up, for phone.json and Settings > About > Diagnostics.
    private(set) var mic: PhoneState.Mic?
    var onEvent: ((RecorderEvent) -> Void)?

    init(sink: CaptureSink) {
        self.sink = sink
    }

    static var permission: AVAudioApplication.recordPermission { AVAudioApplication.shared.recordPermission }

    /// Asks for the microphone the first time; true when it may be used.
    static func requestPermission() async -> Bool {
        switch permission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)      // a ringing call is a banner, not a stop
        try session.setActive(true)
        try startEngine()
        observe()
        sink.start()
    }

    private func startEngine() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noMicrophone }
        let converter = try TapConverter(input: format, sink: sink)
        self.converter = converter
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format, block: converter.tapBlock())
        engine.prepare()
        try engine.start()
        running = true
        let session = AVAudioSession.sharedInstance()
        mic = PhoneState.Mic(source: session.mode == .measurement ? "measurement" : session.mode.rawValue,
                             voiceProcessing: input.isVoiceProcessingEnabled,
                             route: session.currentRoute.inputs.first?.portName)
    }

    /// Starts again after an interruption that did not end by itself ("Resume?").
    func resumeAfterInterruption() throws {
        try AVAudioSession.sharedInstance().setActive(true)
        try startEngine()
        interrupted = false
        sink.setPaused(false)
    }

    func stop() {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            MainActor.assumeIsolated { self?.interruption(type: type, options: options) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.routeChanged() }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.configurationChanged() }
        })
    }

    private func interruption(type: UInt, options: UInt) {
        switch AVAudioSession.InterruptionType(rawValue: type) {
        case .began?:
            guard !interrupted else { return }
            interrupted = true
            running = false
            sink.setPaused(true)
            let call = calls.calls.contains { !$0.hasEnded }
            onEvent?(.interrupted(call ? .phoneCall : .otherApp))
        case .ended?:
            guard interrupted else { return }
            do {
                try resumeAfterInterruption()
                onEvent?(.resumed)
            } catch {
                onEvent?(.needsResume)
            }
        default:
            break
        }
    }

    private func routeChanged() {
        let name = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? "none"
        if let old = mic?.route, old != name {
            mic?.route = name
            onEvent?(.routeChanged(name))
        }
    }

    /// The engine stopped itself (another microphone, a new sample rate): the tap is set up again.
    private func configurationChanged() {
        guard !interrupted else { return }
        do {
            try startEngine()
        } catch {
            running = false
            interrupted = true
            sink.setPaused(true)
            onEvent?(.needsResume)
        }
    }
}
