import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Renames a source entry that the file system lists but cannot open (the
/// exFAT "ghost" files the script reports as unreadable) to a safe name, so
/// the next mirror can copy it. Works on the byte-exact name readdir returns,
/// not on the path text from the log, and refuses whenever anything is
/// unclear: outside the source folder, not found, more than one match, the
/// entry opens after all, or the safe name is taken.
enum GhostRename {
    struct Plan: Equatable {
        let directory: String
        let oldName: [UInt8]
        let newName: [UInt8]
        var oldDisplay: String { String(decoding: oldName, as: UTF8.self) }
        var newDisplay: String { String(decoding: newName, as: UTF8.self) }
    }

    enum Problem: Error, Equatable, CustomStringConvertible {
        case outsideSource
        case cannotList(String)
        case notFound
        case ambiguous(Int)
        case notAGhost
        case noSaferName
        case nameTaken(String)
        case renameFailed(String)

        var description: String {
            switch self {
            case .outsideSource: return "The file is not inside the mirrored source folder; nothing was changed."
            case .cannotList(let why): return "Its folder cannot be listed (\(why)); nothing was changed."
            case .notFound: return "The file is no longer in its folder; nothing was changed."
            case .ambiguous(let n): return "\(n) entries in the folder match this name; renaming one of them could pick the wrong file, so nothing was changed."
            case .notAGhost: return "The file can be opened now, so it needs no rename; nothing was changed."
            case .noSaferName: return "No safer spelling of this name exists; nothing was changed. Use Disk Utility First Aid or the Linux/Windows helper."
            case .nameTaken(let name): return "\"\(name)\" already exists in that folder; nothing was changed."
            case .renameFailed(let why): return "The file system refused the rename (\(why)); nothing was changed."
            }
        }
    }

    // MARK: names (pure, tested)

    /// The safe spelling of a name: Unicode NFC (composed accents), invalid
    /// bytes replaced by "_". If that is byte-identical to the old name, the
    /// accents are dropped instead ("é" → "e"). nil when neither changes it.
    static func safeName(for name: [UInt8]) -> [UInt8]? {
        var text = String(decoding: name, as: UTF8.self)
        text = String(String.UnicodeScalarView(text.unicodeScalars.map { $0 == "\u{FFFD}" ? "_" : $0 }))
        let composed = Array(text.precomposedStringWithCanonicalMapping.utf8)
        if composed != name { return composed }
        let stripped = String(String.UnicodeScalarView(text.decomposedStringWithCanonicalMapping.unicodeScalars.filter {
            $0.properties.generalCategory != .nonspacingMark
        }))
        let plain = Array(stripped.utf8)
        return plain != name && !plain.isEmpty ? plain : nil
    }

    /// Two names are the same file name for this purpose when their NFC forms match.
    static func sameName(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        let x = String(decoding: a, as: UTF8.self).precomposedStringWithCanonicalMapping
        let y = String(decoding: b, as: UTF8.self).precomposedStringWithCanonicalMapping
        return x.unicodeScalars.elementsEqual(y.unicodeScalars)
    }

    /// The path below `root`, or nil when `path` is not strictly inside it.
    static func relativePath(_ path: String, root: String) -> String? {
        var base = root
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty, path.hasPrefix(base + "/") else { return nil }
        let rest = String(path.dropFirst(base.count + 1))
        let parts = rest.split(separator: "/", omittingEmptySubsequences: false)
        if parts.isEmpty || parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) { return nil }
        return rest
    }

    // MARK: file system

    /// Byte-exact entry names of a folder (no "." and "..").
    static func listNames(_ directory: String) throws -> [[UInt8]] {
        guard let dir = opendir(directory) else { throw Problem.cannotList(String(cString: strerror(errno))) }
        defer { closedir(dir) }
        var names: [[UInt8]] = []
        while let entry = readdir(dir) {
            let name: [UInt8] = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                Array(raw.prefix(while: { $0 != 0 }))
            }
            if name == [46] || name == [46, 46] { continue }
            names.append(name)
        }
        return names
    }

    static func path(_ directory: String, _ name: [UInt8]) -> [CChar] {
        let bytes = Array(directory.utf8) + [47] + name
        return bytes.map { CChar(bitPattern: $0) } + [0]
    }

    static func opens(_ cPath: [CChar]) -> Bool {
        let fd = open(cPath, O_RDONLY)
        if fd < 0 { return false }
        close(fd)
        return true
    }

    /// Works out the rename for one unreadable path from the script's log,
    /// without changing anything.
    static func plan(path: String, sourceRoot: String) -> Result<Plan, Problem> {
        guard relativePath(path, root: sourceRoot) != nil else { return .failure(.outsideSource) }
        let directory = (path as NSString).deletingLastPathComponent
        let wanted = Array((path as NSString).lastPathComponent.utf8)
        let names: [[UInt8]]
        do { names = try listNames(directory) } catch let p as Problem { return .failure(p) } catch { return .failure(.cannotList("\(error)")) }
        let matches = names.filter { sameName($0, wanted) }
        if matches.isEmpty { return .failure(.notFound) }
        if matches.count > 1 { return .failure(.ambiguous(matches.count)) }
        let old = matches[0]
        if opens(self.path(directory, old)) { return .failure(.notAGhost) }
        guard let new = safeName(for: old) else { return .failure(.noSaferName) }
        if names.contains(where: { $0 != old && sameName($0, new) }) || opens(self.path(directory, new)) {
            return .failure(.nameTaken(String(decoding: new, as: UTF8.self)))
        }
        return .success(Plan(directory: directory, oldName: old, newName: new))
    }

    /// Carries out a plan. Checks again right before renaming, and reports
    /// whether the renamed file opens.
    static func perform(_ plan: Plan) -> Result<Bool, Problem> {
        guard let names = try? listNames(plan.directory) else { return .failure(.cannotList("listing failed")) }
        guard names.contains(plan.oldName) else { return .failure(.notFound) }
        if names.contains(where: { $0 != plan.oldName && sameName($0, plan.newName) }) {
            return .failure(.nameTaken(plan.newDisplay))
        }
        let from = path(plan.directory, plan.oldName)
        let to = path(plan.directory, plan.newName)
        if rename(from, to) != 0 { return .failure(.renameFailed(String(cString: strerror(errno)))) }
        return .success(opens(to))
    }
}
