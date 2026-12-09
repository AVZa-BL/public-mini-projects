import Foundation
import Combine

/// The choices made in the window, remembered between launches.
final class RunSettings: ObservableObject {
    @Published var sourceName: String
    @Published var target1Name: String
    @Published var target2Name: String
    @Published var subfolder: String
    @Published var dryRun: Bool
    @Published var maxDelete: String

    init() {
        let defaults = UserDefaults.standard
        sourceName = defaults.string(forKey: "sourceName") ?? ""
        target1Name = defaults.string(forKey: "target1Name") ?? ""
        target2Name = defaults.string(forKey: "target2Name") ?? ""
        subfolder = defaults.string(forKey: "subfolder") ?? RunConfiguration.defaultSubfolder
        maxDelete = defaults.string(forKey: "maxDelete") ?? RunConfiguration.defaultMaxDelete
        dryRun = false
    }

    func persist() {
        let defaults = UserDefaults.standard
        defaults.set(sourceName, forKey: "sourceName")
        defaults.set(target1Name, forKey: "target1Name")
        defaults.set(target2Name, forKey: "target2Name")
        defaults.set(subfolder, forKey: "subfolder")
        defaults.set(maxDelete, forKey: "maxDelete")
    }

    func configuration() -> RunConfiguration {
        return RunConfiguration(
            sourceName: sourceName,
            target1Name: target1Name,
            target2Name: target2Name,
            subfolder: subfolder.trimmingCharacters(in: .whitespaces),
            dryRun: dryRun,
            maxDelete: maxDelete.trimmingCharacters(in: .whitespaces),
            logDirectory: MirrorRunner.logDirectory
        )
    }
}
