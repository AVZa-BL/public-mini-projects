import Foundation

/// Output resolutions offered in the window (all 16:9; other shapes get bars).
enum Resolution: String, CaseIterable, Identifiable {
    case p480 = "480p", p720 = "720p", p1080 = "1080p", p1440 = "1440p", p2160 = "4K"
    var id: String { return rawValue }

    var width: Int {
        switch self {
        case .p480: return 854
        case .p720: return 1280
        case .p1080: return 1920
        case .p1440: return 2560
        case .p2160: return 3840
        }
    }
    var height: Int {
        switch self {
        case .p480: return 480
        case .p720: return 720
        case .p1080: return 1080
        case .p1440: return 1440
        case .p2160: return 2160
        }
    }

    /// Sensible H.264 bitrate range in kb/s at 30 fps (the hardware encoder
    /// follows the source bitrate inside this range).
    var bitrateRange: (min: Int, max: Int) {
        switch self {
        case .p480: return (800, 2500)
        case .p720: return (1500, 5000)     // the script's own default
        case .p1080: return (2500, 8000)
        case .p1440: return (5000, 14000)
        case .p2160: return (10000, 30000)
        }
    }
}

enum Encoder: String, CaseIterable, Identifiable {
    case hardware = "vt", software = "x264"
    var id: String { return rawValue }
    var label: String { return self == .hardware ? "Hardware (fast)" : "Software x264 (slow, smaller)" }
}

enum OriginalsPolicy: String, CaseIterable, Identifiable {
    case delete, keep
    var id: String { return rawValue }
}

/// Everything the user chooses before a run, and how it maps onto the
/// script's arguments and STD_* environment variables.
struct JobSettings: Equatable {
    var source = ""
    var logDir = ""
    var resolution: Resolution = .p720
    var fps = 30
    var encoder: Encoder = .hardware
    var bitrateFactorPct = 125
    var minBitrateK = 1500
    var maxBitrateK = 5000
    var crf = 20
    var audioBitrateK = 160
    var originals: OriginalsPolicy = .delete
    /// STD_NO_GROW: never a video bitrate above the source's.
    var noGrow = false
    /// STD_JOBS: videos converted at the same time.
    var parallelJobs = 2

    static let fpsChoices = [24, 25, 30, 50, 60]
    static let audioChoices = [96, 128, 160, 192, 256]
    static let parallelChoices = [1, 2, 3, 4, 6, 8]
    static let factorChoices = [100, 125, 150]

    /// Default bitrate range for a resolution and frame rate (+50 % above 30 fps).
    static func defaultRange(_ resolution: Resolution, fps: Int) -> (min: Int, max: Int) {
        let base = resolution.bitrateRange
        if fps > 30 { return (base.min * 3 / 2, base.max * 3 / 2) }
        return base
    }

    mutating func resetBitrates() {
        let r = JobSettings.defaultRange(resolution, fps: fps)
        minBitrateK = r.min
        maxBitrateK = r.max
    }

    /// e.g. "720p30" — the suffix the script uses for kept-original outputs.
    var tag: String { return "\(resolution.height)p\(fps)" }

    var summary: String {
        return "MP4 · H.264 \(resolution.width)×\(resolution.height) · \(fps) fps · AAC \(audioBitrateK) kb/s"
    }

    func validationProblems(fileExists: (String) -> Bool = { path in
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }) -> [String] {
        var problems: [String] = []
        if source.isEmpty { problems.append("Choose the folder with your videos.") }
        else if !fileExists(source) { problems.append("The video folder does not exist (is the drive connected?).") }
        else if source == "/" || source == NSHomeDirectory() {
            problems.append("Choose a specific video folder, not the whole disk or home folder.")
        }
        if logDir.isEmpty { problems.append("Choose a folder for the logs.") }
        if minBitrateK < 100 || maxBitrateK < minBitrateK {
            problems.append("The bitrate range is invalid (minimum must be ≥ 100 and ≤ maximum).")
        }
        return problems
    }

    /// `onlyList`: a file of source-relative paths; only those videos are processed.
    func arguments(scriptPath: String, dryRun: Bool, onlyList: String? = nil) -> [String] {
        var args = [scriptPath, "--yes", "--encoder", encoder.rawValue]
        if dryRun { args.append("--dry-run") }
        if let list = onlyList { args += ["--only-list", list] }
        if originals == .keep { args.append("--keep-originals") }
        args.append(source)
        args.append(logDir)
        return args
    }

    func environment() -> [String: String] {
        return [
            "STD_EVENTS": "1",
            "STD_WIDTH": String(resolution.width),
            "STD_HEIGHT": String(resolution.height),
            "STD_FPS": String(fps),
            "STD_AUDIO_BITRATE": "\(audioBitrateK)k",
            "STD_VBR_FACTOR_PCT": String(bitrateFactorPct),
            "STD_VBR_MIN_K": String(minBitrateK),
            "STD_VBR_MAX_K": String(maxBitrateK),
            "STD_X264_CRF": String(crf),
            "STD_NO_GROW": noGrow ? "1" : "0",
            "STD_JOBS": String(parallelJobs),
        ]
    }
}
