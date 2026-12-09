import SwiftUI
import AppKit

@main
struct DriveMirrorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var runner = MirrorRunner.shared

    init() {
        // Command-line entry points used by the build's smoke test; the window
        // never opens for them.
        let arguments = CommandLine.arguments
        if arguments.contains("--version") {
            print(AppInfo.versionString(info: Bundle.main.infoDictionary))
            exit(0)
        }
        if arguments.contains("--self-test") {
            let problems = SampleRun.verify()
            if problems.isEmpty {
                print("Self-test passed: the bundled sample run parses as expected.")
                exit(0)
            }
            for problem in problems { print("FAIL: \(problem)") }
            exit(1)
        }
    }

    var body: some Scene {
        WindowGroup("Drive Mirror") {
            ContentView()
                .environmentObject(runner)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("Releases on GitHub…") { DriveMirrorApp.open(AppInfo.releasesURL) }
                Button("Project Page…") { DriveMirrorApp.open(AppInfo.projectURL) }
            }
        }
    }

    static func open(_ address: String) {
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard MirrorRunner.shared.isRunning else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "A mirror is still running."
        alert.informativeText = "Quitting stops rsync now. Files are only ever replaced after they have been copied completely, so the drives stay usable, but the mirror has to be run again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Keep Running")
        alert.addButton(withTitle: "Stop and Quit")
        if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        MirrorRunner.shared.stop()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        MirrorRunner.shared.stop()
    }
}
