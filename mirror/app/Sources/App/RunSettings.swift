import Foundation
import Combine

/// The choices made in the window, remembered between launches.
final class RunSettings: ObservableObject {
    @Published var sourceName: String
    @Published var targets: [String]
    @Published var parallel: Bool
    @Published var subfolder: String
    @Published var dryRun: Bool
    @Published var maxDelete: String
    @Published var mode: RunConfiguration.Mode
    @Published var appendFrom: String

    init() {
        let defaults = UserDefaults.standard
        sourceName = defaults.string(forKey: "sourceName") ?? ""
        targets = RunConfiguration.storedTargets(list: defaults.stringArray(forKey: "targets"),
                                                 first: defaults.string(forKey: "target1Name"),
                                                 second: defaults.string(forKey: "target2Name"))
        parallel = defaults.object(forKey: "parallel") as? Bool ?? true
        subfolder = defaults.string(forKey: "subfolder") ?? RunConfiguration.defaultSubfolder
        maxDelete = defaults.string(forKey: "maxDelete") ?? RunConfiguration.defaultMaxDelete
        mode = RunConfiguration.Mode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .mirror
        appendFrom = defaults.string(forKey: "appendFrom") ?? ""
        dryRun = false
    }

    func persist() {
        let defaults = UserDefaults.standard
        defaults.set(sourceName, forKey: "sourceName")
        defaults.set(targets, forKey: "targets")
        defaults.set(parallel, forKey: "parallel")
        defaults.set(subfolder, forKey: "subfolder")
        defaults.set(maxDelete, forKey: "maxDelete")
        defaults.set(mode.rawValue, forKey: "mode")
        defaults.set(appendFrom, forKey: "appendFrom")
    }

    func configuration() -> RunConfiguration {
        return RunConfiguration(
            sourceName: sourceName,
            targets: targets,
            subfolder: subfolder.trimmingCharacters(in: .whitespaces),
            dryRun: dryRun,
            maxDelete: maxDelete.trimmingCharacters(in: .whitespaces),
            logDirectory: MirrorRunner.logDirectory,
            mode: mode,
            appendFrom: appendFrom,
            parallel: parallel
        )
    }
}
