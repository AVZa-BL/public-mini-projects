import Foundation
@preconcurrency import BackgroundTasks

/// Lets the transcription after Stop go on when the person leaves the app: a continued-processing task (iOS 26),
/// submitted from the Stop button, as Apple requires (a person's action). The system shows its progress in a Live
/// Activity with a Cancel button; a cancel or an expiry stops the job at the next chunk, and the meeting is left
/// unfinished, to be continued when the app is opened again.
///
/// One static identifier, <bundle id>.finish (WWDC25 session 227: static identifiers and the new ".*" wildcard are both
/// allowed). Its handler is registered once, when it is first needed (a second registration of an identifier ends the
/// app, BGTaskScheduler.register's documentation); one task covers the jobs queued while it runs. The GPU is not
/// asked for: the engine uses the CPU and the Neural Engine only.
@MainActor
final class ContinuedProcessing {
    let identifier: String
    private var registered = false
    private var task: BGContinuedProcessingTask?
    private var title = ""
    private var finished = false
    /// Called when the system or the person ends the task before the job is done.
    var onExpire: (() -> Void)?

    init(bundleIdentifier: String) {
        identifier = bundleIdentifier + ".finish"
    }

    /// From the Stop button (or Transcribe): asks for the task. When one is running already, it gets the new title.
    func begin(title: String, subtitle: String) {
        self.title = title
        finished = false
        if let task {
            task.updateTitle(title, subtitle: subtitle)
            return
        }
        if !registered {
            registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil,
                                                         launchHandler: Self.launchHandler(self))
        }
        guard registered else { return }                // the identifier is not in BGTaskSchedulerPermittedIdentifiers
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
        request.strategy = .queue
        try? BGTaskScheduler.shared.submit(request)      // refused: the job still runs while the app is open
    }

    /// Made outside the main actor: the system calls it on a queue of its own.
    nonisolated private static func launchHandler(_ owner: ContinuedProcessing) -> (BGTask) -> Void {
        { task in
            let box = Unchecked(task)
            task.expirationHandler = {
                Task { @MainActor in owner.expired() }
            }
            Task { @MainActor in owner.attach(box.value) }
        }
    }

    private func attach(_ task: BGTask) {
        guard let task = task as? BGContinuedProcessingTask else {
            task.setTaskCompleted(success: false)
            return
        }
        if finished {                                    // the job ended before the system started the task
            task.setTaskCompleted(success: true)
            return
        }
        self.task = task
        task.progress.totalUnitCount = 1000
    }

    func update(fraction: Double, subtitle: String) {
        guard let task else { return }
        task.progress.completedUnitCount = Int64((max(0, min(1, fraction)) * 1000).rounded())
        task.updateTitle(title, subtitle: subtitle)
    }

    /// The queued work is done (or failed).
    func end(success: Bool) {
        finished = true
        task?.setTaskCompleted(success: success)
        task = nil
    }

    /// "Not calling setTaskCompleted(success:) before the time for the task expires may result in the system killing
    /// your app" (BGTask.setTaskCompleted(success:)): the task is completed here, end() can no longer reach it.
    private func expired() {
        task?.setTaskCompleted(success: false)
        task = nil
        onExpire?()
    }
}

/// Hands a value that is not Sendable to another isolation domain whose code alone uses it from then on.
final class Unchecked<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}
