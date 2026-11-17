import Foundation
import MTCoreKit

/// mt.py's LiveTrack (mt.py:2374-2519) for the phone's one track: the recorder feeds samples in, and once a stretch of
/// speech is closed (a pause follows it, and the chunk is long enough) it is handed out as a chunk. Only the audio the
/// pending chunks and the next cut need is kept, about a minute. `feed` runs on the audio thread under a lock; every
/// other method is called by the one LiveWorker task.
final class LiveTrack: LiveFeed, @unchecked Sendable {
    let granularity: Granularity
    private let lock = NSLock()
    private var blocks: [[Float]] = []
    private var fedSamples = 0
    private var closed = false
    // The worker's own state.
    private var audio: [Float] = []
    private var base = 0
    private(set) var covered = 0
    private(set) var pending: [SampleSpan] = []
    /// The end of the last chunk decoded.
    private(set) var decodedEnd = 0

    static let rate = Chunking.rate

    init(granularity: Granularity) {
        self.granularity = granularity
    }

    func feed(_ samples: [Float]) {
        lock.lock()
        if !closed {
            blocks.append(samples)
            fedSamples += samples.count
        }
        lock.unlock()
    }

    /// Live transcription ended for this recording: the audio held is let go, and what is fed from now on is dropped
    /// (it is in audio.wav, which the job after Stop reads).
    func close() {
        lock.lock()
        closed = true
        blocks.removeAll()
        lock.unlock()
        audio = []
        pending = []
    }

    /// Samples fed in all.
    var fed: Int {
        lock.lock(); defer { lock.unlock() }
        return fedSamples
    }

    /// How far the live transcript is behind the recording, in seconds.
    var backlogS: Double { Double(max(0, fed - decodedEnd)) / Double(Self.rate) }

    /// _settle: the fed blocks joined onto the kept audio; what no chunk needs any more dropped, in steps of 30 s.
    private func settle() {
        lock.lock()
        let taken = blocks
        blocks.removeAll()
        lock.unlock()
        for b in taken { audio += b }
        let needed = min(covered, pending.first?.start ?? covered)
        if needed - base >= Self.rate * 30 {
            audio.removeFirst(needed - base)
            base = needed
        }
    }

    /// cut (mt.py:2427-2457): closes the chunks that can be closed, speech that ends a pause before the end of what was
    /// fed (everything, when final). Returns how many new chunks there are.
    @discardableResult
    func cut(final: Bool, detector: any VoiceDetector) throws -> Int {
        settle()
        let rate = Self.rate
        let end = base + audio.count
        if end - covered < (final ? rate / 2 : rate * 2) { return 0 }
        var new = try SpeechSpans.cutChunks(MemoryAudio(audio), from: covered - base, granularity: granularity,
                                            detector: detector)
            .map { SampleSpan(start: $0.start + base, end: $0.end + base) }
        if new.isEmpty {
            if !final && end - covered > rate * 60 { covered = end - rate * 2 }   // a minute without speech
            return 0
        }
        if !final {
            let keep = end - rate * granularity.pauseMs / 1000 - rate / 2
            var closed = new.filter { $0.end <= keep }
            // The last chunk may still grow when the next span comes, so a short one is held back while the silence
            // after it is short.
            if let last = closed.last, last == new.last, last.end - last.start < granularity.minS * rate,
               end - last.end < Chunking.liveCloseS * rate {
                closed.removeLast()
            }
            new = closed
        }
        guard let last = new.last else { return 0 }
        pending += new
        covered = last.end
        return new.count
    }

    /// The next chunk to decode and its samples, or nil.
    func next() -> (span: SampleSpan, samples: [Float])? {
        settle()
        guard let span = pending.first else { return nil }
        let a = max(0, span.start - base), b = min(audio.count, span.end - base)
        return (span, a < b ? Array(audio[a..<b]) : [])
    }

    /// The chunk `next` gave is decoded.
    func done(_ span: SampleSpan) {
        if pending.first == span { pending.removeFirst() }
        decodedEnd = max(decodedEnd, span.end)
    }
}

/// What the record screen shows of the live transcript.
struct LiveUpdate: Sendable {
    /// The lines decoded so far, without those Whisper made up.
    var lines: [TranscriptLine]
    var backlogS: Double
}

/// Decodes the closed chunks of the live track while the recording goes on, and writes each to the meeting's
/// checkpoint, so after Stop only the tail is left for the job (as mt.py's record --live). An outro that comes again
/// and again is withdrawn from what was shown (mark_repeated_outros). In the background a failed or very slow chunk
/// (over 3 times its audio) ends live transcription for this recording, and so does a checkpoint that cannot be
/// written: the loop stops, the track lets go of its audio (`ended` tells the session), and no later chunk is
/// accepted, so the checkpoints written are a contiguous run from the first chunk. The job after Stop keeps them and
/// decodes everything after the last of them.
final class LiveWorker: @unchecked Sendable {
    let track: LiveTrack
    let decoder: ChunkDecoder
    let model: String
    let store: MeetingStore
    let folder: URL
    private let publish: @Sendable (LiveUpdate) -> Void
    private let ended: @Sendable (String) -> Void
    private let lock = NSLock()
    private var background = false
    private var task: Task<Void, Never>?
    // The loop's own state.
    private var outros: OutroTrack
    private var spans: [SampleSpan] = []
    private var over = false

    /// `ended` is called once, with the reason, when live transcription ends before Stop.
    init(track: LiveTrack, decoder: ChunkDecoder, model: String, store: MeetingStore, folder: URL,
         publish: @escaping @Sendable (LiveUpdate) -> Void, ended: @escaping @Sendable (String) -> Void) {
        self.track = track
        self.decoder = decoder
        self.model = model
        self.store = store
        self.folder = folder
        self.publish = publish
        self.ended = ended
        outros = OutroTrack(rules: decoder.rules)
    }

    func start() {
        let task = Task.detached(priority: .userInitiated) { [self] in await loop() }
        lock.lock()
        self.task = task
        lock.unlock()
    }

    /// Ends the loop once the chunk being decoded is done.
    func stop() async {
        let task = currentTask()
        task?.cancel()
        await task?.value
    }

    private func currentTask() -> Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        return task
    }

    /// The app went to the background or came back.
    func setBackground(_ value: Bool) {
        lock.lock()
        background = value
        lock.unlock()
    }

    private var inBackground: Bool {
        lock.lock(); defer { lock.unlock() }
        return background
    }

    private func loop() async {
        while !Task.isCancelled && !over {
            _ = try? track.cut(final: false, detector: decoder.detector)
            guard let next = track.next() else {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            let (span, samples) = (next.span, next.samples)
            let started = Date()
            do {
                let lines = try await decoder.decode(samples, at: span.start)
                guard accept(span, lines) else { return }
                let audioS = Double(span.end - span.start) / Double(LiveTrack.rate)
                if Date().timeIntervalSince(started) > 3 * audioS && inBackground {
                    end("the phone decodes too slowly in the background")
                }
            } catch is CancellationError {
                return
            } catch {
                // In the background the chunk is left to the job after Stop; in the foreground it gets mt.py's note,
                // and the job decodes it again (Pipeline.isFailure).
                if inBackground {
                    end("a chunk could not be decoded in the background (\(error.localizedDescription))")
                } else {
                    guard accept(span, [ChunkDecoder.failedNote(error, at: span.start)]) else { return }
                }
            }
        }
    }

    /// Live transcription ends for this recording: no more chunks, the track's audio let go.
    private func end(_ reason: String) {
        over = true
        track.close()
        ended(reason)
    }

    /// Writes the chunk's checkpoint (and those of the chunks whose outro was withdrawn) and shows it. False when a
    /// checkpoint could not be written: live transcription has then ended.
    private func accept(_ span: SampleSpan, _ lines: [TranscriptLine]) -> Bool {
        track.done(span)
        let index = spans.count
        spans.append(span)
        let withdrawn = outros.add(lines)
        for j in [index] + withdrawn {
            let s = spans[j]
            do {
                try store.writeCheckpoint(ChunkCheckpoint(a: s.start, b: s.end, model: model, lines: outros.chunks[j]),
                                          in: folder)
            } catch {
                end("the live transcript could not be saved (\(error.localizedDescription))")
                return false
            }
        }
        // The signs that a line may be made up, worked out again over the whole track: a later copy can mark an
        // earlier line.
        publish(LiveUpdate(lines: Doubt.mark(MadeUpRules.withoutMadeUp(outros.lines), rules: decoder.rules),
                           backlogS: track.backlogS))
        return true
    }
}
