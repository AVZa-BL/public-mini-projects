import Foundation
import MTCoreKit

// Chunk -> language decision -> decoding -> made-up screen -> checkpoint: mt.py's decode_chunk (mt.py:4054-4087) and
// transcribe_lines (mt.py:2167-2310) for one track, the phone's own recording. Foundation only, so the tests run it
// with a fake engine on Linux and on the simulator.

/// How one meeting is transcribed.
struct TranscribeSettings: Sendable, Equatable {
    /// The languages spoken (codes); empty: any, recognised per chunk.
    var allowed: [String]
    var granularity: Granularity
    /// The phone's audio is its own recording (mt.py:4121-4128).
    var context: ScreenContext = .recording

    /// One language spoken: it is forced, nothing is detected.
    var forced: String? { allowed.count == 1 ? allowed[0] : nil }

    /// The settings of a meeting's phone.json.
    init(spoken: [String], granularity: String?) {
        allowed = spoken
        self.granularity = (try? Chunking.resolveGranularity(granularity, languages: spoken))
            ?? (spoken.count > 1 ? .finest : spoken.isEmpty ? .adaptive : .normal)
    }

    init(allowed: [String], granularity: Granularity, context: ScreenContext = .recording) {
        self.allowed = allowed
        self.granularity = granularity
        self.context = context
    }
}

/// decode_chunk: the lines of one chunk that starts at sample `a`.
struct ChunkDecoder: Sendable {
    let engine: any SpeechEngine
    let detector: any VoiceDetector
    let rules: MadeUpRules
    let settings: TranscribeSettings

    static let rate = Double(Chunking.rate)

    func decode(_ samples: [Float], at a: Int) async throws -> [TranscriptLine] {
        let forced = settings.forced
        let probs: LanguageProbabilities = forced == nil ? try await engine.languages(samples) : []
        if Chunking.shouldRecut(settings.granularity, forced: forced, probs: probs) {
            // A chunk that sounds mixed is cut again at the finest settings; with two pieces or more, each gets its own
            // language decision.
            let spans = SpeechSpans.find(samples, detector: detector, options: Chunking.voiceDetection(.finest))
            let pieces = Self.tile(Chunking.groupSpans(spans, minS: Granularity.finest.minS), count: samples.count)
            if pieces.count >= 2 {
                var out: [TranscriptLine] = []
                for p in pieces {
                    let piece = Array(samples[p.start..<p.end])
                    let pieceProbs = try await engine.languages(piece)
                    var lines = try await unit(piece, at: a + p.start, probs: pieceProbs)
                    lines = rules.screen(lines, audioEnd: Double(a + p.end) / Self.rate, context: settings.context)
                    if lines.isEmpty {
                        lines = [.note(Transcript.notRecognisedNote(seconds: Double(p.end - p.start) / Self.rate),
                                       at: Transcript.lineTime(Double(a + p.start) / Self.rate))]
                    }
                    out += lines
                }
                return out
            }
        }
        var lines = try await unit(samples, at: a, probs: probs)
        lines = rules.screen(lines, audioEnd: Double(a + samples.count) / Self.rate, context: settings.context)
        if lines.isEmpty {
            lines = [.note(Transcript.notRecognisedNote(seconds: Double(samples.count) / Self.rate),
                           at: Transcript.lineTime(Double(a) / Self.rate))]
        }
        return lines
    }

    /// The re-cut's pieces made to cover the whole chunk: the first from its start, each to the next one's start, the
    /// last to its end. The re-cut only chooses where to split. mt.py's re-cut (Silero, decode_chunk) decodes only its
    /// pieces, and Silero does not depend on the level. The energy detector's threshold here comes from this chunk
    /// alone, so in a chunk with little silence it can be above a quiet voice that the outer pass kept as speech; that
    /// voice would then be left out without a note. Covering the chunk decodes the same audio as a chunk that is not
    /// re-cut.
    static func tile(_ pieces: [SampleSpan], count: Int) -> [SampleSpan] {
        guard pieces.count >= 2 else { return pieces }
        return pieces.indices.map { i in
            SampleSpan(start: i == 0 ? 0 : min(pieces[i].start, count),
                       end: i + 1 < pieces.count ? min(pieces[i + 1].start, count) : count)
        }
    }

    /// decode_unit, then segment_lines.
    func unit(_ samples: [Float], at a: Int, probs: LanguageProbabilities) async throws -> [TranscriptLine] {
        let engine = self.engine
        let (segments, choice) = try await LanguageRule.decodeUnit(probs, allowed: settings.allowed,
                                                                   forced: settings.forced) { language in
            try await engine.decode(samples, language: language)
        }
        return Transcript.segmentLines(segments, a: a, lang: choice.lang, conf: choice.conf, guess: choice.guess)
    }

    /// The note of a chunk whose decoding failed (mt.py:2253): "<type>: <message>".
    static func failedNote(_ error: Error, at a: Int) -> TranscriptLine {
        let name = String(describing: type(of: error))
        return .note(Transcript.chunkFailedNote(error: "\(name): \(error.localizedDescription)"),
                     at: Transcript.lineTime(Double(a) / rate))
    }
}

/// How far a transcription is.
struct PipelineProgress: Sendable, Equatable {
    var chunksDone: Int
    var chunks: Int
    /// The end of the last chunk done, and of the audio, in seconds.
    var audioDoneS: Double
    var audioS: Double
    /// Seconds spent decoding in this run (reused chunks cost nothing).
    var procS: Double
    /// Audio seconds decoded in this run.
    var decodedS: Double

    var fraction: Double { chunks > 0 ? Double(chunksDone) / Double(chunks) : 0 }
}

enum PipelineError: LocalizedError, Equatable {
    case everyChunkFailed

    var errorDescription: String? {
        switch self {
        case .everyChunkFailed: return "Every chunk failed to decode."
        }
    }
}

/// transcribe_lines for one recording.
struct Pipeline: Sendable {
    let decoder: ChunkDecoder
    let model: String

    /// The lines of the audio. `resume`: finished chunks of an earlier run with this model (a run cut short, or the
    /// live transcript); they are kept and the audio after the last of them is cut and decoded. A kept chunk whose
    /// decoding failed (`isFailure`) stays in the chunk list and is decoded again, as mt.py's Checkpoint.resume drops
    /// such a record (mt.py:1882-1883). `checkpoint` is called with every chunk decoded. Cancelling the task stops at
    /// the next chunk (CancellationError).
    func run(_ source: any AudioSource, resume: [ChunkCheckpoint] = [],
             checkpoint: (@Sendable (ChunkCheckpoint) throws -> Void)? = nil,
             progress: (@Sendable (PipelineProgress) -> Void)? = nil) async throws -> [TranscriptLine] {
        let rate = ChunkDecoder.rate
        let total = source.sampleCount
        let kept = resume.sorted { $0.a < $1.a }.filter { $0.b <= total }
        let covered = kept.last?.b ?? 0
        let tail = try SpeechSpans.cutChunks(source, from: covered, granularity: decoder.settings.granularity,
                                             detector: decoder.detector)
        let done = Dictionary(kept.map { ($0.a, $0) }, uniquingKeysWith: { first, _ in first })
        let chunks = kept.map { SampleSpan(start: $0.a, end: $0.b) } + tail
        var state = PipelineProgress(chunksDone: 0, chunks: chunks.count, audioDoneS: 0, audioS: Double(total) / rate,
                                     procS: 0, decodedS: 0)
        var perChunk: [[TranscriptLine]] = []
        var speech = 0.0
        var unrecognised = 0
        var failed = 0
        progress?(state)
        for chunk in chunks {
            speech += Double(chunk.end - chunk.start) / rate
            var lines: [TranscriptLine]
            if let reused = done[chunk.start], reused.b == chunk.end, !Self.isFailure(reused.lines) {
                lines = reused.lines
            } else {
                try Task.checkCancellation()
                let started = Date()
                do {
                    let samples = try source.samples(chunk.start..<chunk.end)
                    lines = try await decoder.decode(samples, at: chunk.start)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    failed += 1                       // one bad chunk must not cost the hours already done
                    lines = [ChunkDecoder.failedNote(error, at: chunk.start)]
                }
                try Task.checkCancellation()          // a chunk ended by the cancel is not recorded
                state.procS += Date().timeIntervalSince(started)
                state.decodedS += Double(chunk.end - chunk.start) / rate
                try checkpoint?(ChunkCheckpoint(a: chunk.start, b: chunk.end, model: model, lines: lines))
            }
            for line in lines {
                if let note = line.note, let seconds = Self.unrecognisedSeconds(note) { unrecognised += seconds }
            }
            perChunk.append(lines)
            state.chunksDone += 1
            state.audioDoneS = Double(chunk.end) / rate
            progress?(state)
        }
        if failed > 0 && failed == chunks.count {
            throw PipelineError.everyChunkFailed
        }
        let finished = decoder.rules.finish(perChunk, context: decoder.settings.context)
        // The signs that a kept line may be made up all the same (mark_doubt): it is greyed and marked, never left out.
        var lines = Doubt.mark(finished.lines, rules: decoder.rules)
        let end = Transcript.lineTime(Double(total) / rate)
        if finished.madeUp > 0 { lines.append(.note(Transcript.madeUpNote(count: finished.madeUp), at: end)) }
        let doubtful = lines.filter(\.doubtful).count
        if doubtful > 0 { lines.append(.note(Transcript.doubtNote(count: doubtful), at: end)) }
        if unrecognised > 0 {
            lines.append(.note(Transcript.coverageNote(speechS: speech, unrecognisedS: Double(unrecognised)), at: end))
        }
        if !lines.contains(where: \.isSpeech) {
            lines.append(.note("No speech was found in \(MeetingFiles.audio)", at: end))   // no_speech_text, mt.py:2316
        }
        return lines
    }

    /// Checkpoint.is_failure (mt.py:1893-1896): the lines a chunk got when the engine failed, one note starting with
    /// "chunk failed".
    static func isFailure(_ lines: [TranscriptLine]) -> Bool {
        lines.count == 1 && (lines[0].note ?? "").hasPrefix("chunk failed")
    }

    /// The seconds of a "speech not recognised for N s" note (transcribe_lines reads them back the same way).
    static func unrecognisedSeconds(_ note: String) -> Int? {
        let prefix = "speech not recognised for "
        guard note.hasPrefix(prefix), note.hasSuffix(" s") else { return nil }
        return Int(note.dropFirst(prefix.count).dropLast(2))
    }

    /// The whole transcript of a meeting: the engine note first, the recording's notes at their times, then the lines,
    /// in time order (transcribe, mt.py:4136).
    static func document(lines: [TranscriptLine], phone: PhoneState, device: String, model: String, engine: String)
        -> TranscriptDocument {
        var notes = phone.pauses.map { pause in
            Transcript.pauseNote(recordedS: pause.atS, pausedS: pause.lengthS,
                                 reason: pause.reason.flatMap { PauseReason(rawValue: $0) })
        }
        notes += phone.notes
        let all = [TranscriptLine.note(Transcript.engineNote(device: device, model: model, engine: engine), at: nil)]
            + Transcript.headerNotes(notes) + lines
        return TranscriptDocument(source: TranscriptDocument.phoneSource(device: device), whisper: model,
                                  lines: Transcript.inTimeOrder(all))
    }
}
