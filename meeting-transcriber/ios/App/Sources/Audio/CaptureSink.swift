import Foundation
import MTCoreKit

/// Gets the recording's live samples (LiveTrack).
protocol LiveFeed: AnyObject, Sendable {
    func feed(_ samples: [Float])
}

/// Where the recorder's samples go: 16 kHz mono Float32 in, 16-bit PCM into audio.wav, a copy to the live track, and the
/// level for the meter. `consume` runs on the audio tap's thread: it only converts and copies under a short lock; the
/// file is written on a queue of its own every half second. Without a file the samples are counted and dropped (the
/// speed check's live measurement runs the recorder into such a sink).
final class CaptureSink: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Int16] = []
    private var taken = 0
    private var peak: Float = 0
    private var paused = false
    private var live: (any LiveFeed)?
    private var failure: Error?
    private let writer: WavFileWriter?
    private let queue = DispatchQueue(label: "meeting-transcriber.capture")
    private var timer: DispatchSourceTimer?

    init(file: URL?) throws {
        writer = try file.map { try WavFileWriter(url: $0) }
    }

    /// Starts writing what comes in, every half second.
    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.drain() }
        timer.resume()
        lock.lock()
        self.timer = timer
        lock.unlock()
    }

    /// The audio thread's part: samples in -1...1 are clipped, converted as the Mac app converts them (CallRecorder),
    /// and queued. Nothing is kept while paused.
    func consume(_ samples: UnsafeBufferPointer<Float>) {
        guard !samples.isEmpty else { return }
        lock.lock()
        if paused {
            lock.unlock()
            return
        }
        var loudest = peak
        pending.reserveCapacity(pending.count + samples.count)
        for s in samples {
            let c = max(-1, min(1, s))
            loudest = max(loudest, abs(c))
            pending.append(Int16(c * 32767))
        }
        peak = loudest
        taken += samples.count
        let feed = live
        lock.unlock()
        feed?.feed(Array(samples))
    }

    func consume(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { consume($0) }
    }

    var isPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return paused
    }

    func setPaused(_ value: Bool) {
        lock.lock()
        paused = value
        lock.unlock()
    }

    func setLive(_ feed: (any LiveFeed)?) {
        lock.lock()
        live = feed
        lock.unlock()
    }

    /// Seconds of audio taken in (pauses not counted): the recording's length.
    var recordedSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(taken) / Double(WavHeader.sampleRate)
    }

    /// The loudest sample since the last call (0...1), for the level meter.
    func takePeak() -> Float {
        lock.lock(); defer { lock.unlock() }
        let p = peak
        peak = 0
        return p
    }

    /// Why audio.wav could not be written (the disk is full), or nil.
    var writeFailure: Error? {
        lock.lock(); defer { lock.unlock() }
        return failure
    }

    /// Writes what is queued; on the queue.
    private func drain() {
        lock.lock()
        let chunk = pending
        pending.removeAll(keepingCapacity: true)
        lock.unlock()
        guard let writer else { return }
        writer.append(chunk)
        if let problem = writer.failure {
            lock.lock()
            if failure == nil { failure = problem }
            lock.unlock()
        }
    }

    /// Stops the timer, writes the rest, patches the header and closes the file. Returns the data bytes written.
    @discardableResult
    func finish() -> Int {
        lock.lock()
        let timer = self.timer
        self.timer = nil
        live = nil
        lock.unlock()
        timer?.cancel()
        return queue.sync {
            drain()
            writer?.close()
            return writer?.dataBytes ?? 0
        }
    }
}
