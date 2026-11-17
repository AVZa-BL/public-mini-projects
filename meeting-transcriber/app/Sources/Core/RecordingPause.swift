import Foundation

/// mt.py's stage while a processing job waits for a recording another process makes (pause_for_recording, 1.15.1), and
/// since 1.18.0 who makes it: "Paused while a recording is in progress: mt.py record (process 4242, since 10:02)". A
/// recording nobody stops (an `mt.py record` left running in Terminal) held such a job for good, and quitting the app did
/// not help; the window now offers "Go on anyway" (Runner.goOnBesideRecording, SIGUSR1 to the job) while no recording of
/// its own runs. mt.py never puts "live" in the names, so ContentView.pausedForLive does not take this pause for a wait
/// for the live translation; it also leaves this pause out by name.
enum RecordingPause {
    static let text = "Paused while a recording is in progress"

    /// Whether `stage` is that pause, with or without names.
    static func matches(_ stage: String) -> Bool {
        return stage == text || stage.hasPrefix(text + ": ")
    }

    /// Who records, as mt.py named them ("mt.py record (process 4242, since 10:02)", several joined by "; "), or nil
    /// when it could name nobody (no lsof, or only this app holds the lock while it records).
    static func holders(_ stage: String) -> String? {
        guard stage.hasPrefix(text + ": ") else { return nil }
        let rest = stage.dropFirst(text.count + 2).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    /// The stage as the window shows it: without the names while the app's own recording runs (that recording is the
    /// reason, and mt.py names the app or its own `mt.py record`, which is no news there).
    static func shown(_ stage: String, ownRecording: Bool) -> String {
        return ownRecording && matches(stage) ? text : stage
    }

    /// The question "Go on anyway" asks before it lets the job go on.
    static func goOnMessage(_ stage: String) -> String {
        let who = holders(stage).map { "The recording is made by \($0). " }
            ?? "Which process records could not be told. "
        return who + "A job beside a recording can make the microphone input overflow: the recording loses audio there "
            + "and Whisper can make up text in its place, which is why the job waits. Go on only if that recording is not "
            + "wanted or was left running by mistake; to end it instead, stop it where it runs (Ctrl+C in its Terminal "
            + "window) or quit its process in Activity Monitor. The job waits again for a recording another process starts."
    }
}
