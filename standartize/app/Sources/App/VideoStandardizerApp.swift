import SwiftUI
import AppKit

@main
struct VideoStandardizerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var runner = Runner.shared

    init() {
        // Command-line entry points for the build's smoke test.
        let arguments = CommandLine.arguments
        if arguments.contains("--version") {
            print(AppInfo.versionString(info: Bundle.main.infoDictionary))
            exit(0)
        }
        if arguments.contains("--self-test") {
            let ok = Runner.bundledScriptURL != nil
            print(ok ? "Self-test passed: the standardizer script is bundled." : "FAIL: script missing from bundle")
            exit(ok ? 0 : 1)
        }
    }

    var body: some Scene {
        WindowGroup("Video Standardizer") {
            ContentView()
                .environmentObject(runner)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("Project Page…") {
                    if let url = URL(string: AppInfo.projectURL) { NSWorkspace.shared.open(url) }
                }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard Runner.shared.isRunning else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Videos are still being converted."
        alert.informativeText = "Quitting stops the current file. Its original is kept and the half-written copy is deleted; starting again later continues where it stopped."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Keep Converting")
        alert.addButton(withTitle: "Stop and Quit")
        if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        Runner.shared.stop()
        // give the script a moment to clean up its temp file
        Thread.sleep(forTimeInterval: 2)
        return .terminateNow
    }
}

enum AppInfo {
    static let projectURL = "https://github.com/AVZa-BL/public-mini-projects/tree/main/standartize"

    static func versionString(info: [String: Any]?) -> String {
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
        let build = (info?["CFBundleVersion"] as? String) ?? ""
        let commit = (info?["VideoStandardizerGitCommit"] as? String) ?? ""
        var text = version
        if !build.isEmpty && build != version { text += " (\(build))" }
        if !commit.isEmpty && commit != "unknown" { text += " · \(commit)" }
        return text
    }
}
