import Foundation
import AppKit
import Combine

struct VolumeInfo: Identifiable, Hashable {
    let name: String
    let path: String
    let isInternal: Bool
    var id: String { return path }
}

/// The volumes mounted under /Volumes, which is what the script addresses
/// by name. A stale folder left behind by an unplugged drive is not a mount
/// and therefore does not appear here.
enum VolumeList {
    static func mounted() -> [VolumeInfo] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsInternalKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        var volumes: [VolumeInfo] = []
        for url in urls {
            let path = url.path
            guard path.hasPrefix("/Volumes/") else { continue }
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isInternal = values?.volumeIsInternal ?? false
            volumes.append(VolumeInfo(name: url.lastPathComponent, path: path, isInternal: isInternal))
        }
        return volumes.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// The mounted volumes, kept current while drives are plugged in or ejected.
/// An ObservableObject rather than a SwiftUI state property so that the app
/// still builds with the Command Line Tools alone: from the macOS 27 SDK on,
/// the state wrapper is a macro whose plugin ships only inside Xcode.
final class VolumeStore: ObservableObject {
    @Published private(set) var volumes: [VolumeInfo] = VolumeList.mounted()
    private var observers: [NSObjectProtocol] = []

    init() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refresh()
            }
            observers.append(observer)
        }
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers { center.removeObserver(observer) }
    }

    func refresh() {
        volumes = VolumeList.mounted()
    }
}
