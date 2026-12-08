import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// mt.py's live.lock, held shared by the app while its recording slot is held (Runner.holdRecording … releaseRecording).
/// A processing job of mt.py pauses at its next chunk, line or batch while another process holds that lock
/// (pause_for_recording, 1.15.1). `mt.py record` and a live follower hold it themselves, but a call the app records
/// itself (CallRecorder) runs no mt.py at all when live transcription is off, and a recording's own mt.py takes the lock
/// only once it has started; the app's hold covers both, so a job already running pauses for every recording.
///
/// The descriptor is opened close-on-exec: a process the app starts must not inherit the hold (flock belongs to the open
/// file description, so an inherited copy would keep the lock held after the app lets go, and that mt.py would wait for
/// a recording that has ended). Process exit lets it go in every case.
final class RecordingMarker {
    /// The folder mt.py's lock_dir() uses on macOS, ~/Library/Caches/meeting-transcriber, from HOME as Python's
    /// Path.home() reads it (the user's home when HOME is not set).
    static func defaultFolder(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        return (home as NSString).appendingPathComponent("Library/Caches/meeting-transcriber")
    }

    private var fd: Int32 = -1
    var held: Bool { return fd >= 0 }

    init() {}

    /// Takes the shared hold. A job's look at the lock (an exclusive try, let go at once) can hold it for an instant, so a
    /// refused try is tried again for up to about 0.2 s; it never blocks the main thread for longer. A folder or file
    /// that cannot be made leaves it unheld: a running job then goes on beside the recording, as in 1.15.0.
    @discardableResult
    func take(folder: String = RecordingMarker.defaultFolder()) -> Bool {
        if fd >= 0 { return true }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let path = (folder as NSString).appendingPathComponent("live.lock")
        let f = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard f >= 0 else { return false }
        for _ in 0..<100 {
            if flock(f, LOCK_SH | LOCK_NB) == 0 {
                fd = f
                return true
            }
            usleep(2_000)
        }
        close(f)
        return false
    }

    /// Lets it go (closing the one descriptor that holds it).
    func free() {
        guard fd >= 0 else { return }
        close(fd)
        fd = -1
    }

    /// Whether the descriptor is close-on-exec (for the tests).
    var closesOnExec: Bool {
        guard fd >= 0 else { return false }
        return fcntl(fd, F_GETFD) & FD_CLOEXEC != 0
    }

    deinit { free() }
}
