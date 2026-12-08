import Foundation

/// The processing jobs (transcriptions, translations, the engine setup) in the order they were asked for. One runs at a
/// time; a recording is not a job here (it has its own slot in the window), so a new interview can be recorded while
/// the last one is still being transcribed. A job waiting when a recording starts, or queued during it, starts only
/// when the recording ends (startNext).
struct QueuedJob: Equatable, Identifiable {
    let id: UUID
    let label: String
    let kind: RunState.Kind
    var folder: String? = nil        // the data folder the job works in (so the window does not offer it a second time)
}

struct JobQueue: Equatable {
    private(set) var pending: [QueuedJob] = []
    private(set) var current: QueuedJob? = nil

    var isIdle: Bool { return current == nil && pending.isEmpty }
    var count: Int { return pending.count + (current == nil ? 0 : 1) }
    /// The data folders of the running and waiting jobs.
    var folders: Set<String> {
        var set = Set(pending.compactMap { $0.folder })
        if let f = current?.folder { set.insert(f) }
        return set
    }

    mutating func add(_ job: QueuedJob) {
        pending.append(job)
    }

    /// Moves the first waiting job into the running slot (when that is free) and returns it. While a recording is in
    /// progress (`recording`) nothing starts: a job beside it would take the CPU and GPU its capture and its live
    /// transcription need. The waiting jobs keep their order and start, one at a time as before, once the recording has
    /// ended (Runner.releaseRecording); a job already running is not touched here.
    mutating func startNext(recording: Bool = false) -> QueuedJob? {
        guard !recording, current == nil, !pending.isEmpty else { return nil }
        current = pending.removeFirst()
        return current
    }

    /// Whether waiting jobs are held by the recording in progress (the window says they start when it ends).
    func held(recording: Bool) -> Bool {
        return recording && !pending.isEmpty
    }

    /// What the window says of the waiting jobs while the recording holds them (nil when it does not): `waiting` after
    /// the count in the job's strip, `header` beside the queue's heading, `row` on each waiting job, `help` as the
    /// tooltip. A job already running goes first: it pauses while the recording runs (mt.py; an online translation goes
    /// on) and finishes after it, so the waiting jobs wait for both.
    struct HeldText: Equatable {
        let waiting: String
        let header: String
        let row: String
        let help: String
    }

    func heldText(recording: Bool) -> HeldText? {
        guard held(recording: recording) else { return nil }
        if current != nil {
            return HeldText(waiting: " for the recording and the running job",
                            header: "start after the recording and the running job",
                            row: "Starts after the recording and the running job",
                            help: "No job starts while a recording runs. The running job pauses until the recording has ended "
                                + "(an online translation goes on) and then finishes; the waiting jobs start after it, in this order.")
        }
        return HeldText(waiting: " for the recording to end", header: "start when the recording ends",
                        row: "Starts when the recording ends",
                        help: "No job starts while a recording runs: the waiting jobs start, in this order, once the recording has ended.")
    }

    /// Whether the panel of the recording that ended last (on `panelFolder`), kept while its transcription waited, gives
    /// way to a job that starts now (Runner.pump): to that recording's own transcription (a job seeded with its live
    /// lines, on its folder), not to an older recording's, which was held until this one ended and so runs first.
    /// A panel with no folder (the recording never named one) gives way to any seeded job, as before 1.15.1.
    static func panelGivesWay(seeded: Bool, jobFolder: String?, panelFolder: String?) -> Bool {
        return seeded && (panelFolder == nil || jobFolder == panelFolder)
    }

    mutating func finishCurrent() {
        current = nil
    }

    /// Removes a waiting job; the running one is not touched (it is cancelled, not removed).
    @discardableResult
    mutating func remove(id: UUID) -> Bool {
        let before = pending.count
        pending.removeAll { $0.id == id }
        return pending.count != before
    }

    mutating func removeAll() {
        pending.removeAll()
    }

    /// Moves a waiting job one place up (earlier) or down.
    mutating func move(id: UUID, up: Bool) {
        guard let i = pending.firstIndex(where: { $0.id == id }) else { return }
        let j = up ? i - 1 : i + 1
        guard pending.indices.contains(j) else { return }
        pending.swapAt(i, j)
    }
}
