import Foundation

enum AppInfo {
    static let releasesURL = "https://github.com/AVZa-BL/public-mini-projects/releases"
    static let projectURL = "https://github.com/AVZa-BL/public-mini-projects/tree/main/mirror"

    /// "1.2.0 (14) · 3fa9c2d" from the bundle's Info.plist values.
    static func versionString(info: [String: Any]?) -> String {
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
        let build = (info?["CFBundleVersion"] as? String) ?? ""
        let commit = (info?["DriveMirrorGitCommit"] as? String) ?? ""
        var text = version
        if !build.isEmpty && build != version { text += " (\(build))" }
        if !commit.isEmpty && commit != "unknown" { text += " · \(commit)" }
        return text
    }
}
