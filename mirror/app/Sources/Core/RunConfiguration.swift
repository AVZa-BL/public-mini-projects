import Foundation

/// What the user chose in the window, and how that becomes the environment
/// of mirror_external_drives.command. Names are the folder names under
/// /Volumes, exactly as the script expects them.
struct RunConfiguration: Equatable {
    /// A volume name that cannot exist, so the script reports TARGET2 as not
    /// mounted and skips it when only one target is wanted.
    static let noneSentinel = "(none)"
    static let defaultSubfolder = "34"
    static let defaultMaxDelete = "1000"

    /// Mirror: each target becomes an exact copy of the source folder (deletions included).
    /// Append: files and subfolders of any folder are added to each target only where it lacks them;
    /// nothing on a target is overwritten or deleted (the script's APPEND_FROM).
    enum Mode: String, Equatable, CaseIterable {
        case mirror
        case append
    }

    var sourceName: String
    var target1Name: String
    /// Empty when only one target is used.
    var target2Name: String
    var subfolder: String
    var dryRun: Bool
    var maxDelete: String
    var logDirectory: String
    var mode: Mode = .mirror
    /// The absolute folder appended from; used only in append mode.
    var appendFrom: String = ""

    var isAppend: Bool { mode == .append }

    var usesSecondTarget: Bool { !target2Name.isEmpty }

    /// The source folder, as the script builds it: /Volumes/<source>/<subfolder>, or the folder appended from,
    /// without trailing slashes. A rename of an unreadable file is allowed only strictly inside it.
    var sourceRoot: String {
        if isAppend {
            var folder = appendFrom
            while folder.count > 1 && folder.hasSuffix("/") { folder.removeLast() }
            return folder
        }
        var folder = subfolder
        while folder.hasSuffix("/") { folder.removeLast() }
        return "/Volumes/\(sourceName)/\(folder)"
    }

    var targetLabels: [String] { usesSecondTarget ? ["TARGET1", "TARGET2"] : ["TARGET1"] }

    func volumeName(forLabel label: String) -> String? {
        switch label {
        case "TARGET1": return target1Name
        case "TARGET2": return usesSecondTarget ? target2Name : nil
        default: return nil
        }
    }

    /// Empty when the configuration can be started.
    func validationProblems() -> [String] {
        var problems: [String] = []
        if isAppend {
            if let problem = RunConfiguration.appendFolderProblem(appendFrom) { problems.append(problem) }
        } else if sourceName.isEmpty {
            problems.append("Choose the source drive.")
        }
        if target1Name.isEmpty { problems.append("Choose at least one target drive.") }
        if !isAppend, !sourceName.isEmpty, sourceName == target1Name || (usesSecondTarget && sourceName == target2Name) {
            problems.append("The source cannot also be a target.")
        }
        if usesSecondTarget, target1Name == target2Name {
            problems.append("The two targets must be different drives.")
        }
        if let problem = RunConfiguration.subfolderProblem(subfolder) { problems.append(problem) }
        if !isAppend, maxDelete != "none" {
            if Int(maxDelete) == nil || maxDelete.hasPrefix("-") || maxDelete.hasPrefix("+") {
                problems.append("The deletion limit must be a whole number or \"none\".")
            }
        }
        return problems
    }

    /// The same rules as validate_subfolder in the script: a plain relative
    /// path of real names below the drive. "./" would mean the whole drive, "." and empty parts ("a/./b", "a//b")
    /// name another folder than the one written, ".." leaves the folder, and a control character (a line break, a
    /// tab) is never part of a name. Trailing slashes are harmless ("34/" is "34"). The script checks again.
    ///
    /// It looks at the UTF-8 bytes, as the script does, and not at Characters: a "/" followed by a combining
    /// mark is one Character that is not "/", which would let "./" + that mark through here. No byte of a
    /// multi-byte scalar is ever below 0x80, so the ASCII bytes tested here are always real "/", "." and controls.
    static func subfolderProblem(_ folder: String) -> String? {
        let slash = UInt8(ascii: "/")
        let dot = UInt8(ascii: ".")
        var bytes = Array(folder.utf8)
        if bytes.contains(where: { $0 < 32 || $0 == 127 }) {
            return "The folder must be a relative path below the drive, without control characters."
        }
        while bytes.last == slash {
            bytes.removeLast()
        }
        if bytes.isEmpty || bytes == [dot] || bytes == [dot, dot] {
            return "Enter the folder to mirror (for example 34)."
        }
        if bytes.first == slash {
            return "The folder must be a relative path below the drive, not an absolute one."
        }
        let parts = bytes.split(separator: slash, omittingEmptySubsequences: false)
        if parts.contains(where: { $0.isEmpty || $0.elementsEqual([dot]) || $0.elementsEqual([dot, dot]) }) {
            return "The folder must be a relative path below the drive, without \".\" or \"..\" parts."
        }
        return nil
    }

    /// The folder to append from must be an absolute path other than "/", as the script requires; the script
    /// also refuses a source and a target folder that contain each other.
    static func appendFolderProblem(_ folder: String) -> String? {
        if folder.isEmpty { return "Choose the folder to append from." }
        if !folder.hasPrefix("/") || folder.utf8.allSatisfy({ $0 == UInt8(ascii: "/") }) {
            return "The folder to append from must be a folder on this Mac, not \"\(folder)\"."
        }
        if folder.utf8.contains(where: { $0 < 32 || $0 == 127 }) {
            return "The folder to append from may not contain control characters."
        }
        return nil
    }

    /// Environment variables added to the script's process.
    func environment() -> [String: String] {
        return [
            // Set, even if empty, so that an APPEND_FROM inherited by the app never turns a mirror into an append.
            "APPEND_FROM": isAppend ? appendFrom : "",
            "SOURCE_VOLUME_NAME": sourceName,
            "SOURCE_SUBFOLDER": subfolder,
            "TARGET1_VOLUME_NAME": target1Name,
            "TARGET1_SUBFOLDER": subfolder,
            "TARGET2_VOLUME_NAME": usesSecondTarget ? target2Name : RunConfiguration.noneSentinel,
            "TARGET2_SUBFOLDER": subfolder,
            "DRYRUN": dryRun ? "1" : "0",
            "MAX_DELETE": isAppend ? "0" : maxDelete,
            "LOG_DIR": logDirectory,
            // The app is the interactive front end: no startup delay, no menu,
            // no "Press Return", and compact rsync output.
            "STARTUP_DELAY_SEC": "0",
            "PAUSE_AT_END": "0",
            "ASK_SOURCE": "0",
            "MIRROR_SELECTED": "1",
            "SHOW_PROGRESS": "0",
        ]
    }
}
