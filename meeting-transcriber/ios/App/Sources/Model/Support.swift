import Foundation
import Observation
import os
import WhisperKit
import MTCoreKit

/// The files the app is built with: the shared files of meeting-transcriber/shared (made_up.json, languages.json,
/// speed_contract.json, the speed-check clip) and the model catalogue.
struct Resources: Sendable {
    let languages: LanguageTable
    let rules: MadeUpRules
    let contract: SpeedContract
    let models: ModelFiles
    let clip: URL

    enum Problem: LocalizedError {
        case missing(String)

        var errorDescription: String? {
            switch self {
            case .missing(let name): return "The app was built without \(name)."
            }
        }
    }

    static func load(bundle: Bundle = .main, paths: AppPaths) throws -> Resources {
        func url(_ name: String, _ ext: String) throws -> URL {
            guard let u = bundle.url(forResource: name, withExtension: ext) else { throw Problem.missing("\(name).\(ext)") }
            return u
        }
        return Resources(languages: try LanguageTable(contentsOf: url("languages", "json")),
                         rules: try MadeUpRules(contentsOf: url("made_up", "json")),
                         contract: try SpeedContract(contentsOf: url("speed_contract", "json")),
                         models: try ModelFiles(catalogueData: Data(contentsOf: url("model_catalogue", "json")),
                                                root: paths.models),
                         clip: try url("clip", "wav"))
    }
}

/// The phone, as the speed check's key and the notes name it.
enum DeviceInfo {
    /// "iPhone17,2" (WhisperKit.deviceName: uname's machine on a phone).
    static var identifier: String { WhisperKit.deviceName() }

    /// "26.1": major.minor.patch without a zero patch.
    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)" : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    /// The memory the app may still use (os_proc_available_memory); the simulator reports none, so it gets the Mac's.
    static var availableMemory: Int64 {
        #if targetEnvironment(simulator)
        return Int64(ProcessInfo.processInfo.physicalMemory)
        #else
        return Int64(os_proc_available_memory())
        #endif
    }

    /// Free space for files the person wants kept.
    static func freeBytes(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    /// ProcessInfo.ThermalState by the names of speed_contract.json.
    static var thermal: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "nominal"
        }
    }

    static func speedKey(catalogue: String) -> SpeedKey {
        SpeedKey(device: identifier, os: osVersion, engine: EngineCompute.name, catalogue: catalogue,
                 compute: EngineCompute.key)
    }
}

/// What the person set, kept in UserDefaults. Each property reads and writes the defaults and tells SwiftUI
/// (Observation's access and withMutation, as for any computed property of an observable class).
@MainActor
@Observable
final class Settings {
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var firstRunDone: Bool {
        get { access(keyPath: \.firstRunDone); return defaults.bool(forKey: "firstRunDone") }
        set { withMutation(keyPath: \.firstRunDone) { defaults.set(newValue, forKey: "firstRunDone") } }
    }

    /// Models are downloaded on Wi-Fi only.
    var wifiOnly: Bool {
        get { access(keyPath: \.wifiOnly); return defaults.object(forKey: "wifiOnly") as? Bool ?? true }
        set { withMutation(keyPath: \.wifiOnly) { defaults.set(newValue, forKey: "wifiOnly") } }
    }

    /// The default languages spoken (codes); empty: any, recognised per chunk.
    var spoken: [String] {
        get { access(keyPath: \.spoken); return defaults.stringArray(forKey: "spoken") ?? [] }
        set { withMutation(keyPath: \.spoken) { defaults.set(newValue, forKey: "spoken") } }
    }

    /// The default recording limit, in hours (1 to 8; 4 as in mt.py).
    var limitHours: Int {
        get {
            access(keyPath: \.limitHours)
            let hours = defaults.integer(forKey: "limitHours")
            return (1...8).contains(hours) ? hours : 4
        }
        set { withMutation(keyPath: \.limitHours) { defaults.set(max(1, min(8, newValue)), forKey: "limitHours") } }
    }

    /// The default translation targets (English names).
    var translateTo: [String] {
        get { access(keyPath: \.translateTo); return defaults.stringArray(forKey: "translateTo") ?? [] }
        set { withMutation(keyPath: \.translateTo) { defaults.set(newValue, forKey: "translateTo") } }
    }

    /// The models loaded once already (Core ML's first load specialises a model for the chip).
    var loadedModels: [String] {
        get { access(keyPath: \.loadedModels); return defaults.stringArray(forKey: "loadedModels") ?? [] }
        set { withMutation(keyPath: \.loadedModels) { defaults.set(newValue, forKey: "loadedModels") } }
    }
}

/// A meeting in the list.
struct MeetingSummary: Identifiable, Equatable, Sendable {
    let folder: URL
    let name: String
    let date: Date?
    let lengthS: Double
    /// The languages of its lines, most lines first (codes).
    let languages: [String]
    let state: MeetingState
    let phone: PhoneState?

    var id: String { folder.lastPathComponent }

    var title: String { name.isEmpty ? "Recording" : name }

    static func read(_ folder: URL, store: MeetingStore) -> MeetingSummary {
        let parsed = MeetingFolder.parse(folder.lastPathComponent)
        let phone = try? store.readPhone(folder)
        var languages: [String] = []
        var state = phone?.state ?? (store.hasTranscript(folder) ? .done : .unfinished)
        if store.hasTranscript(folder), let doc = try? store.readTranscript(folder) {
            var counts: [String: Int] = [:]
            for line in doc.lines where line.isSpeech { counts[line.lang ?? "", default: 0] += 1 }
            languages = counts.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }.map(\.key)
            if state != .transcribing { state = .done }
        }
        var length = phone?.recordedS ?? 0
        if length == 0, let audio = try? WavFileAudio(url: folder.appendingPathComponent(MeetingFiles.audio)) {
            length = Double(audio.sampleCount) / Double(WavHeader.sampleRate)
        }
        return MeetingSummary(folder: folder, name: parsed?.name ?? "", date: parsed.flatMap { stampDate($0.stamp) },
                              lengthS: length, languages: languages, state: state, phone: phone)
    }

    static func stampDate(_ stamp: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.date(from: stamp)
    }
}

/// Durations as the screens write them: "1:02:03" or "2:03".
func durationText(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

/// Bytes as "627 MB".
func megabytes(_ bytes: Int64) -> String { "\(Int((Double(bytes) / 1_000_000).rounded())) MB" }
