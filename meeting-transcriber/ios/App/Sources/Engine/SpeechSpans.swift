import Foundation
import MTCoreKit

// Where the speech is: mt.py's speech_spans (mt.py:2335-2363) and cut_chunks (mt.py:2366-2370), with the voice
// detector's frames in place of Silero's. A run of speech frames is a span; a pause shorter than the granularity's is
// bridged, speech shorter than 250 ms is dropped, a span longer than 30 s is split, and each span is padded as
// faster-whisper's get_speech_timestamps pads (speech_pad_ms 400, half the gap when two spans are closer than that).

enum SpeechSpans {
    /// faster-whisper's VadOptions.speech_pad_ms, which mt.py keeps at its default.
    static let padMs = 400

    /// The speech spans of samples held in memory, in samples from their start.
    static func find(_ samples: [Float], detector: any VoiceDetector, options: VoiceDetection,
                     rate: Int = Chunking.rate) -> [SampleSpan] {
        let frame = max(1, detector.frameSamples)
        let active = detector.activity(samples)
        return spans(active, frame: frame, total: samples.count, options: options, rate: rate)
    }

    /// Frames to spans; the rules of the file comment.
    static func spans(_ active: [Bool], frame: Int, total: Int, options: VoiceDetection, rate: Int = Chunking.rate)
        -> [SampleSpan] {
        // Runs of speech frames.
        var raw: [SampleSpan] = []
        var start: Int?
        for (i, a) in active.enumerated() {
            if a, start == nil { start = i * frame }
            if !a, let s = start {
                raw.append(SampleSpan(start: s, end: min(i * frame, total)))
                start = nil
            }
        }
        if let s = start, s < total { raw.append(SampleSpan(start: s, end: total)) }
        // Pauses shorter than min_silence are bridged; each span keeps its runs, to split it at a pause later.
        let minSilence = options.minSilenceMs * rate / 1000
        var groups: [[SampleSpan]] = []
        for r in raw where r.end > r.start {
            if let last = groups.last?.last, r.start - last.end < minSilence {
                groups[groups.count - 1].append(r)
            } else {
                groups.append([r])
            }
        }
        // Speech shorter than min_speech is dropped; a span longer than max_speech (less the padding) is split at its
        // last pause that fits, or cut at the limit when it has none.
        let minSpeech = options.minSpeechMs * rate / 1000
        let pad = padMs * rate / 1000
        let maxLength = max(rate, options.maxSpeechS * rate - 2 * pad - frame)
        var found: [SampleSpan] = []
        for runs in groups {
            var pieceStart = runs[0].start
            let end = runs[runs.count - 1].end
            while end - pieceStart > maxLength {
                let limit = pieceStart + maxLength
                var pause: (start: Int, end: Int)?     // the last pause between two runs that begins inside the limit
                for k in runs.indices.dropFirst() where runs[k - 1].end > pieceStart && runs[k - 1].end <= limit {
                    pause = (runs[k - 1].end, runs[k].start)
                }
                if let pause {
                    found.append(SampleSpan(start: pieceStart, end: pause.start))
                    pieceStart = pause.end
                } else {
                    found.append(SampleSpan(start: pieceStart, end: limit))
                    pieceStart = limit
                }
            }
            found.append(SampleSpan(start: pieceStart, end: end))
        }
        found = found.filter { $0.end - $0.start >= minSpeech }
        // Padding, as get_speech_timestamps does it.
        for i in found.indices {
            if i == 0 { found[i].start = max(0, found[i].start - pad) }
            if i + 1 < found.count {
                let gap = found[i + 1].start - found[i].end
                if gap < 2 * pad {
                    found[i].end += gap / 2
                    found[i + 1].start -= gap - gap / 2
                } else {
                    found[i].end = min(total, found[i].end + pad)
                    found[i + 1].start = max(0, found[i + 1].start - pad)
                }
            } else {
                found[i].end = min(total, found[i].end + pad)
            }
        }
        return found
    }

    /// speech_spans (mt.py:2335-2363): the spans of source[start...] in samples of the whole source, found window by
    /// window. A span that reaches a window's end is left to the next window, which starts where that span starts, so
    /// no stretch of speech is cut in two.
    static func find(in source: any AudioSource, from start: Int, options: VoiceDetection, detector: any VoiceDetector,
                     windowS: Int = Chunking.vadWindowS, rate: Int = Chunking.rate) throws -> [SampleSpan] {
        var spans: [SampleSpan] = []
        var pos = start
        let size = windowS * rate
        let total = source.sampleCount
        while pos < total {
            try Task.checkCancellation()
            let end = min(total, pos + size)
            var found = find(try source.samples(pos..<end), detector: detector, options: options, rate: rate)
            var next = end
            if end < total {
                let margin = rate * options.minSilenceMs / 1000
                let whole = found.filter { $0.end + margin < end - pos }
                let partial = found.filter { $0.end + margin >= end - pos }
                if let first = partial.first, first.start > 0 {
                    found = whole
                    next = pos + first.start
                } else if !partial.isEmpty {
                    next = end                     // speech from the window's start to its end: kept as it is
                } else {
                    next = whole.last.map { pos + $0.end } ?? end
                }
                if next <= pos { next = end }
            }
            spans += found.map { SampleSpan(start: $0.start + pos, end: $0.end + pos) }
            pos = next
        }
        return spans
    }

    /// cut_chunks (mt.py:2366-2370): the chunks of source[start...], speech spans grouped by the granularity.
    static func cutChunks(_ source: any AudioSource, from start: Int, granularity: Granularity,
                          detector: any VoiceDetector) throws -> [SampleSpan] {
        guard start < source.sampleCount else { return [] }
        let spans = try find(in: source, from: start, options: Chunking.voiceDetection(granularity), detector: detector)
        return Chunking.groupSpans(spans, minS: granularity.minS)
    }
}

/// The energy threshold of one window the voice detector is given (the job's 600 s windows, a live track's audio after
/// its last chunk, a chunk cut again). The recorder's measurement mode applies no gain, so a fixed threshold misses
/// quiet or distant talkers: the threshold is the window's noise floor times a margin, kept between `lowest` and
/// WhisperKit's default, so it is never less sensitive than that default, only more. The noise floor is a low percentile
/// of the frame RMS levels, the frames cut as WhisperKit's EnergyVAD cuts them (EnergyVAD.swift:16-55,
/// AudioProcessor.calculateVoiceActivityInChunks, AudioProcessor.swift:707-735 in v1.1.1): `frame` samples each, no
/// overlap, the last frame shorter, RMS = sqrt(mean of the squares), as vDSP_rmsqv computes it. Percentile and margin
/// are a choice, not a measurement: a phone recording at 1 m and 2 m decides them.
enum EnergyThreshold {
    /// EnergyVAD's frame: 0.1 s at 16 kHz.
    static let frameSamples = 1600
    /// The share of frames at or below the noise floor.
    static let floorPercentile = 0.10
    /// Speech is louder than the floor by more than this factor (about 9.5 dB).
    static let margin: Float = 3
    /// The most sensitive threshold (about -50 dBFS), so a window of digital silence finds nothing in a faint hiss.
    static let lowest: Float = 0.003
    /// EnergyVAD's default energyThreshold (EnergyVAD.swift:20), the least sensitive threshold.
    static let highest: Float = 0.02

    /// The RMS level of each frame.
    static func frameRMS(_ samples: [Float], frame: Int = frameSamples) -> [Float] {
        let size = max(1, frame)
        return stride(from: 0, to: samples.count, by: size).map { start in
            let end = min(samples.count, start + size)
            var sum = 0.0
            for i in start..<end { sum += Double(samples[i]) * Double(samples[i]) }
            return Float((sum / Double(end - start)).squareRoot())
        }
    }

    /// The threshold for this window: its noise floor times `margin`, clamped to lowest...highest.
    static func adaptive(_ samples: [Float], frame: Int = frameSamples) -> Float {
        let levels = frameRMS(samples, frame: frame).sorted()
        guard !levels.isEmpty else { return highest }
        let floor = levels[Int(Double(levels.count - 1) * floorPercentile)]
        return min(highest, max(lowest, floor * margin))
    }

    /// The frames EnergyVAD marks as speech with the adaptive threshold (a frame is speech when its level is above it).
    static func activity(_ samples: [Float], frame: Int = frameSamples) -> [Bool] {
        let threshold = adaptive(samples, frame: frame)
        return frameRMS(samples, frame: frame).map { $0 > threshold }
    }
}

/// A plain energy detector: a frame is speech when its RMS level reaches `threshold`. The tests use it; on the phone
/// WhisperKit's EnergyVAD decides, with EnergyThreshold's threshold (Transcriber.swift).
struct RMSVoiceDetector: VoiceDetector {
    var frameSamples = 1600
    var threshold: Float = 0.02

    func activity(_ samples: [Float]) -> [Bool] {
        stride(from: 0, to: samples.count, by: frameSamples).map { start in
            let end = min(samples.count, start + frameSamples)
            var sum: Float = 0
            for i in start..<end { sum += samples[i] * samples[i] }
            return (sum / Float(end - start)).squareRoot() >= threshold
        }
    }
}
