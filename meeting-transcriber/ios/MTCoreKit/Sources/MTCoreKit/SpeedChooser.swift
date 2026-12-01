import Foundation

// The speed check's rules (shared/speed_contract.json "rules", the same on the iPhone and on Android):
// choose(), the walk down the iPhone ladder and up the Android one, the running RTF over real jobs, the step-down
// offer, the live backlog text, when to measure again, and speed.json. Measuring itself is the app's.

/// shared/speed_contract.json.
public struct SpeedContract: Sendable, Equatable, Decodable {
    public struct Units: Sendable, Equatable, Decodable {
        public let mb: Double
        public let gb: Double
    }

    public let clipS: Double
    public let warmupPasses: Int
    public let timedPasses: Int
    public let afterMax: Double
    public let liveMax: Double
    public let predictMax: Double
    /// Model family -> rank: tiny 1, base 2, small 3, turbo 4.
    public let families: [String: Int]
    /// "<next family>/<family>" -> how much slower the next rung is predicted to be (Android).
    public let costRatio: [String: Double]
    public let memMarginMB: Double
    public let ramGateGB: [String: Double]
    public let spaceFactor: Double
    public let jobEmaAlpha: Double
    public let stepDownRtf: Double
    public let stepDownAfterAudioS: Double
    public let liveBacklogS: Double
    public let thermalStates: [String]
    public let hotStates: [String]
    public let androidThermal: [String: String]
    public let units: Units
    public let tolerance: Double

    enum CodingKeys: String, CodingKey {
        case schema
        case clipS = "clip_s", warmupPasses = "warmup_passes", timedPasses = "timed_passes", afterMax = "after_max"
        case liveMax = "live_max", predictMax = "predict_max", families, costRatio = "cost_ratio"
        case memMarginMB = "mem_margin_mb", ramGateGB = "ram_gate_gb", spaceFactor = "space_factor"
        case jobEmaAlpha = "job_ema_alpha", stepDownRtf = "step_down_rtf", stepDownAfterAudioS = "step_down_after_audio_s"
        case liveBacklogS = "live_backlog_s", thermalStates = "thermal_states", hotStates = "hot_states"
        case androidThermal = "android_thermal", units, tolerance
    }

    public enum Problem: Error, Equatable {
        case schema(Int)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try c.decode(Int.self, forKey: .schema)
        guard schema == 1 else { throw Problem.schema(schema) }
        clipS = try c.decode(Double.self, forKey: .clipS)
        warmupPasses = try c.decode(Int.self, forKey: .warmupPasses)
        timedPasses = try c.decode(Int.self, forKey: .timedPasses)
        afterMax = try c.decode(Double.self, forKey: .afterMax)
        liveMax = try c.decode(Double.self, forKey: .liveMax)
        predictMax = try c.decode(Double.self, forKey: .predictMax)
        families = try c.decode([String: Int].self, forKey: .families)
        costRatio = try c.decode([String: Double].self, forKey: .costRatio)
        memMarginMB = try c.decode(Double.self, forKey: .memMarginMB)
        ramGateGB = try c.decode([String: Double].self, forKey: .ramGateGB)
        spaceFactor = try c.decode(Double.self, forKey: .spaceFactor)
        jobEmaAlpha = try c.decode(Double.self, forKey: .jobEmaAlpha)
        stepDownRtf = try c.decode(Double.self, forKey: .stepDownRtf)
        stepDownAfterAudioS = try c.decode(Double.self, forKey: .stepDownAfterAudioS)
        liveBacklogS = try c.decode(Double.self, forKey: .liveBacklogS)
        thermalStates = try c.decode([String].self, forKey: .thermalStates)
        hotStates = try c.decode([String].self, forKey: .hotStates)
        androidThermal = try c.decode([String: String].self, forKey: .androidThermal)
        units = try c.decode(Units.self, forKey: .units)
        tolerance = try c.decode(Double.self, forKey: .tolerance)
    }

    public init(data: Data) throws {
        self = try JSONDecoder().decode(SpeedContract.self, from: data)
    }

    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url))
    }

    // MARK: comparisons ("Numbers are compared with an allowance of 'tolerance'")

    /// a <= b, within the tolerance.
    public func atMost(_ a: Double, _ b: Double) -> Bool { a <= b + tolerance }

    /// a > b, beyond the tolerance.
    public func above(_ a: Double, _ b: Double) -> Bool { a > b + tolerance }

    // MARK: results

    /// A pass's rtf is its wall seconds / clip_s; the worse (larger) of the timed passes counts.
    public func rtf(wallSeconds: [Double]) -> (passes: [Double], rtf: Double?) {
        let passes = wallSeconds.map { $0 / clipS }
        return (passes, passes.max())
    }

    public func passesAfter(_ r: SpeedResult) -> Bool {
        guard r.error == nil, let rtf = r.rtf else { return false }
        return atMost(rtf, afterMax)
    }

    public func passesLive(_ r: SpeedResult) -> Bool {
        guard r.error == nil, let live = r.rtfLive else { return false }
        return atMost(live, liveMax)
    }

    /// Whether a thermal state name marks a result as measured while hot.
    public func isHot(_ state: String?) -> Bool { state.map(hotStates.contains) ?? false }

    /// Android: PowerManager.getCurrentThermalStatus() (0 to 6) as a state name.
    public func androidThermalState(_ status: Int) -> String? { androidThermal[String(status)] }

    /// choose(results, ladder) of the rules: the model for transcribing after the meeting (never none while a result
    /// has no error), the model for live transcription, and whether live is the default.
    public func choose(_ results: [SpeedResult], ladder: [LadderModel]) -> SpeedChoice {
        var rank: [String: Int] = [:]
        for m in ladder where rank[m.id] == nil { rank[m.id] = m.rank }
        let ok = results.filter { $0.error == nil && rank[$0.model] != nil }
        guard !ok.isEmpty else { return SpeedChoice() }
        func highest(_ items: [SpeedResult]) -> SpeedResult? {
            var best: SpeedResult?
            for r in items where best == nil || rank[r.model]! > rank[best!.model]! { best = r }
            return best
        }
        func lowest(_ items: [SpeedResult]) -> SpeedResult? {
            var best: SpeedResult?
            for r in items where best == nil || rank[r.model]! < rank[best!.model]! { best = r }
            return best
        }
        let good = highest(ok.filter(passesAfter))
        let after = good ?? lowest(ok)!
        let live = highest(ok.filter(passesLive))
        return SpeedChoice(afterModel: after.model, slow: good == nil, liveModel: live?.model,
                           liveDefault: live != nil && live!.model == after.model,
                           hot: ok.contains { isHot($0.thermalEnd) })
    }

    // MARK: gates

    /// Memory (iPhone): available bytes >= model bytes + mem_margin_mb.
    public func memoryAllows(_ model: LadderModel, availableBytes: Int64) -> Bool {
        Double(availableBytes) >= Double(model.bytes) + memMarginMB * units.mb
    }

    /// Space (both): free bytes >= model bytes * space_factor; a model on disk, or bundled, needs none.
    public func spaceAllows(_ model: LadderModel, freeBytes: Int64, onDisk: Set<String>) -> Bool {
        model.bundled || onDisk.contains(model.id) || atMost(Double(model.bytes) * spaceFactor, Double(freeBytes))
    }

    /// RAM (Android): a family named in ram_gate_gb needs that much total RAM.
    public func ramAllows(_ model: LadderModel, totalRamBytes: Int64) -> Bool {
        guard let gb = ramGateGB[model.family] else { return true }
        return Double(totalRamBytes) >= gb * units.gb
    }

    // MARK: real jobs

    /// The running RTF of a model over real jobs: the first job sets it, each later one moves it by job_ema_alpha; a
    /// job without audio changes nothing.
    public func runningRtf(_ current: Double?, audioS: Double, procS: Double) -> Double? {
        guard audioS > 0 else { return current }
        let rtf = procS / audioS
        guard let current else { return rtf }
        return jobEmaAlpha * rtf + (1 - jobEmaAlpha) * current
    }

    /// The record screen's text for a live backlog, or nil.
    public func liveBacklogText(_ backlogS: Double) -> String? {
        guard above(backlogS, liveBacklogS) else { return nil }
        return "Live is \(Int(backlogS.rounded(.down))) s behind: the rest is finished after Stop"
    }

    /// Why to measure again, in key order; empty: the stored measurement holds.
    public func remeasureReasons(stored: SpeedKey?, current: SpeedKey) -> [RemeasureReason] {
        guard let stored else { return [.noMeasurement] }
        var reasons: [RemeasureReason] = []
        if stored.device != current.device { reasons.append(.device) }
        if Self.majorMinor(stored.os) != Self.majorMinor(current.os) { reasons.append(.os) }
        if stored.engine != current.engine { reasons.append(.engine) }
        if stored.catalogue != current.catalogue { reasons.append(.catalogue) }
        if stored.compute != current.compute { reasons.append(.compute) }
        return reasons
    }

    /// The first two dot-separated parts of a version, a missing minor read as 0: "26.1.2" -> "26.1", "16" -> "16.0".
    static func majorMinor(_ version: String) -> String {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map(String.init) + ["0"]
        return parts.prefix(2).joined(separator: ".")
    }
}

public enum RemeasureReason: String, Sendable, Codable {
    case noMeasurement = "no_measurement"
    case device, os, engine, catalogue, compute
}

/// One rung of a ladder.
public struct LadderModel: Sendable, Equatable, Codable {
    public let id: String
    /// Grows with size: tiny 1, base 2, small 3, large/turbo 4.
    public let rank: Int
    public let family: String
    public let bytes: Int64
    /// Shipped inside the app (Android's tiny): needs no download and no space.
    public let bundled: Bool

    public init(id: String, rank: Int, family: String, bytes: Int64, bundled: Bool = false) {
        self.id = id
        self.rank = rank
        self.family = family
        self.bytes = bytes
        self.bundled = bundled
    }
}

/// One model's measurement (a `results` entry of speed.json). The choice uses model, rtf, rtfLive, thermalEnd and
/// error; the rest is reported.
public struct SpeedResult: Sendable, Equatable, Codable {
    public var model: String
    public var loadS: Double?
    public var firstLoad: Bool?
    public var rtfPasses: [Double]?
    public var rtf: Double?
    /// nil when live was not measured.
    public var rtfLive: Double?
    public var tokensPerS: Double?
    public var thermalStart: String?
    public var thermalEnd: String?
    public var lowPower: Bool?
    public var peakMemMB: Double?
    /// nil: measured; else why not (a failed download, a model that did not load).
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case model, loadS = "load_s", firstLoad = "first_load", rtfPasses = "rtf_passes", rtf, rtfLive = "rtf_live"
        case tokensPerS = "tokens_per_s", thermalStart = "thermal_start", thermalEnd = "thermal_end"
        case lowPower = "low_power", peakMemMB = "peak_mem_mb", error
    }

    public init(model: String, rtf: Double? = nil, rtfLive: Double? = nil, thermalEnd: String? = nil, error: String? = nil) {
        self.model = model
        self.rtf = rtf
        self.rtfLive = rtfLive
        self.thermalEnd = thermalEnd
        self.error = error
    }
}

/// What the speed check chose (speed.json "choice").
public struct SpeedChoice: Sendable, Equatable, Codable {
    /// The model for transcribing after the meeting; nil only when no model could be measured.
    public var afterModel: String?
    /// No model passed after_max: the smallest measured one, which is slow on this phone.
    public var slow: Bool
    public var liveModel: String?
    /// Live transcription is offered by default: the live model is the after model.
    public var liveDefault: Bool
    /// A result was measured while the phone was hot.
    public var hot: Bool
    /// The user chose the model in Settings.
    public var manual: Bool

    enum CodingKeys: String, CodingKey {
        case afterModel = "after_model", slow, liveModel = "live_model", liveDefault = "live_default", hot, manual
    }

    public init(afterModel: String? = nil, slow: Bool = false, liveModel: String? = nil, liveDefault: Bool = false,
                hot: Bool = false, manual: Bool = false) {
        self.afterModel = afterModel
        self.slow = slow
        self.liveModel = liveModel
        self.liveDefault = liveDefault
        self.hot = hot
        self.manual = manual
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        afterModel = try c.decodeIfPresent(String.self, forKey: .afterModel)
        slow = try c.decodeIfPresent(Bool.self, forKey: .slow) ?? false
        liveModel = try c.decodeIfPresent(String.self, forKey: .liveModel)
        liveDefault = try c.decodeIfPresent(Bool.self, forKey: .liveDefault) ?? false
        hot = try c.decodeIfPresent(Bool.self, forKey: .hot) ?? false
        manual = try c.decodeIfPresent(Bool.self, forKey: .manual) ?? false
    }
}

/// What a measurement was made on; another key means measuring again.
public struct SpeedKey: Sendable, Equatable, Codable {
    public var device: String
    public var os: String
    public var engine: String
    public var catalogue: String
    public var compute: String

    public init(device: String, os: String, engine: String, catalogue: String, compute: String) {
        self.device = device
        self.os = os
        self.engine = engine
        self.catalogue = catalogue
        self.compute = compute
    }
}

/// speed.json, in the app's storage: what was measured, on what, and what was chosen.
public struct SpeedFile: Sendable, Equatable, Codable {
    public var schema: Int
    public var key: SpeedKey
    public var measuredAt: String
    /// "bundled" or "own-voice".
    public var clip: String
    public var clipS: Double
    public var results: [SpeedResult]
    public var choice: SpeedChoice
    /// Model -> the running RTF of its real jobs.
    public var rtfJobs: [String: Double]

    enum CodingKeys: String, CodingKey {
        case schema, key, measuredAt = "measured_at", clip, clipS = "clip_s", results, choice, rtfJobs = "rtf_jobs"
    }

    public init(key: SpeedKey, measuredAt: String, clip: String, clipS: Double, results: [SpeedResult],
                choice: SpeedChoice, rtfJobs: [String: Double] = [:]) {
        schema = 1
        self.key = key
        self.measuredAt = measuredAt
        self.clip = clip
        self.clipS = clipS
        self.results = results
        self.choice = choice
        self.rtfJobs = rtfJobs
    }
}

// MARK: - walking the ladder

public enum SkipReason: String, Sendable, Codable {
    case memory, space
}

public enum WalkStop: Sendable, Equatable {
    /// iPhone: a model passed after and live.
    case passed
    /// iPhone: the user did not want a smaller model measured for live.
    case declined
    case ladderEnd
    /// Android: the model's measurement failed.
    case error(String)
    /// Android: the model did not pass after.
    case slow(String)
    /// Android: the next model's predicted RTF is above predict_max.
    case predicted(String, Double)
    case ram(String)
    case space(String)
}

/// One step of a walk.
public enum WalkStep: Sendable, Equatable {
    /// Download (if needed) and measure the model, then call `record`. Android gives the predicted RTF.
    case measure(String, predicted: Double?)
    /// iPhone: a candidate left out by a gate.
    case skip(String, SkipReason)
    /// iPhone: ask "Live transcription needs a smaller model (download N MB). Measure it?", then call `answer`.
    case askLive(String)
    case stop(WalkStop)
}

/// The iPhone's walk, top-down: the ladder's models WhisperKit lists as supported, largest first, each through the
/// memory and space gates; it stops at the first model that passes after and live. Call `next()`; after `.measure`
/// call `record(_:)`, after `.askLive` call `answer(_:)`. `availableBytes` and `freeBytes` can be updated before each
/// `next()`.
public struct IPhoneWalk: Sendable {
    public let contract: SpeedContract
    public let ladder: [LadderModel]
    public let candidates: [LadderModel]
    public var availableBytes: Int64
    public var freeBytes: Int64
    public var onDisk: Set<String>
    public private(set) var results: [SpeedResult] = []

    private enum Pending: Sendable { case measure(LadderModel), ask(LadderModel) }
    private var index = 0
    private var pending: Pending?
    private var stopped: WalkStop?

    public init(ladder: [LadderModel], supported: [String], availableBytes: Int64, freeBytes: Int64,
                onDisk: Set<String>, contract: SpeedContract) {
        self.contract = contract
        self.ladder = ladder
        candidates = ladder.filter { supported.contains($0.id) }.enumerated()
            .sorted { $0.element.rank > $1.element.rank || ($0.element.rank == $1.element.rank && $0.offset < $1.offset) }
            .map(\.element)
        self.availableBytes = availableBytes
        self.freeBytes = freeBytes
        self.onDisk = onDisk
    }

    public mutating func next() -> WalkStep {
        if let stopped { return .stop(stopped) }
        switch pending {
        case .measure(let m)?: return .measure(m.id, predicted: nil)
        case .ask(let m)?: return .askLive(m.id)
        case nil: break
        }
        guard index < candidates.count else {
            stopped = .ladderEnd
            return .stop(.ladderEnd)
        }
        let m = candidates[index]
        if !contract.memoryAllows(m, availableBytes: availableBytes) {
            index += 1
            return .skip(m.id, .memory)
        }
        if !contract.spaceAllows(m, freeBytes: freeBytes, onDisk: onDisk) {
            index += 1
            return .skip(m.id, .space)
        }
        if results.contains(where: contract.passesAfter) {     // only a live model is still wanted
            pending = .ask(m)
            return .askLive(m.id)
        }
        pending = .measure(m)
        return .measure(m.id, predicted: nil)
    }

    /// The user's answer to `.askLive`.
    public mutating func answer(_ yes: Bool) {
        guard case .ask(let m)? = pending else { return }
        if yes {
            pending = .measure(m)
        } else {
            pending = nil
            stopped = .declined
        }
    }

    /// The measurement asked for by `.measure`.
    public mutating func record(_ result: SpeedResult) {
        guard case .measure(let m)? = pending else { return }
        var result = result
        result.model = m.id
        results.append(result)
        pending = nil
        index += 1
        onDisk.insert(m.id)
        if contract.passesAfter(result) && contract.passesLive(result) { stopped = .passed }
    }

    public var choice: SpeedChoice { contract.choose(results, ladder: ladder) }
}

/// Android's walk, bottom-up (the tiny model is bundled): measure, then climb while each measured model passes after
/// and the next one's predicted RTF, RAM and space allow it. Kept here because the rules are shared and the vectors
/// cover both.
public struct AndroidWalk: Sendable {
    public let contract: SpeedContract
    public let ladder: [LadderModel]
    public let rungs: [LadderModel]
    public var totalRamBytes: Int64
    public var freeBytes: Int64
    public var onDisk: Set<String>
    public private(set) var results: [SpeedResult] = []

    private var pending: (model: LadderModel, predicted: Double?)?
    private var position = 0
    private var stopped: WalkStop?

    public init(ladder: [LadderModel], totalRamBytes: Int64, freeBytes: Int64, onDisk: Set<String>,
                contract: SpeedContract) {
        self.contract = contract
        self.ladder = ladder
        rungs = ladder.enumerated()
            .sorted { $0.element.rank < $1.element.rank || ($0.element.rank == $1.element.rank && $0.offset < $1.offset) }
            .map(\.element)
        self.totalRamBytes = totalRamBytes
        self.freeBytes = freeBytes
        self.onDisk = onDisk
        if let first = rungs.first {
            pending = (first, nil)
        } else {
            stopped = .ladderEnd
        }
    }

    public mutating func next() -> WalkStep {
        if let stopped { return .stop(stopped) }
        if let pending { return .measure(pending.model.id, predicted: pending.predicted) }
        return .stop(.ladderEnd)
    }

    public mutating func record(_ result: SpeedResult) {
        guard let current = pending else { return }
        var result = result
        result.model = current.model.id
        results.append(result)
        pending = nil
        onDisk.insert(current.model.id)
        let last = current.model
        if result.error != nil {
            stopped = .error(last.id)
            return
        }
        if !contract.passesAfter(result) {
            stopped = .slow(last.id)
            return
        }
        position += 1
        guard position < rungs.count else {
            stopped = .ladderEnd
            return
        }
        let next = rungs[position]
        guard let ratio = contract.costRatio["\(next.family)/\(last.family)"], let rtf = result.rtf else {
            stopped = .ladderEnd                         // no prediction for this pair: the climb ends
            return
        }
        let predicted = rtf * ratio
        if contract.above(predicted, contract.predictMax) {
            stopped = .predicted(next.id, predicted)
        } else if !contract.ramAllows(next, totalRamBytes: totalRamBytes) {
            stopped = .ram(next.id)
        } else if !contract.spaceAllows(next, freeBytes: freeBytes, onDisk: onDisk) {
            stopped = .space(next.id)
        } else {
            pending = (next, predicted)
        }
    }

    public var choice: SpeedChoice { contract.choose(results, ladder: ladder) }
}

/// The step-down offer within one job: when the running RTF stays above step_down_rtf for step_down_after_audio_s of
/// audio, offer the next smaller model (once; it applies from the next job).
public struct StepDownWatch: Sendable {
    public let contract: SpeedContract
    public let smallerExists: Bool
    public private(set) var offered = false
    private var streakStart: Double?
    private var previousAudioS = 0.0

    public init(contract: SpeedContract, smallerExists: Bool) {
        self.contract = contract
        self.smallerExists = smallerExists
    }

    /// One cumulative update of the job (audio seconds done, processing seconds spent). True: offer it now.
    public mutating func update(audioS: Double, procS: Double) -> Bool {
        defer { previousAudioS = audioS }
        guard audioS > 0, contract.above(procS / audioS, contract.stepDownRtf) else {
            streakStart = nil
            return false
        }
        if streakStart == nil { streakStart = previousAudioS }
        guard !offered, smallerExists, contract.atMost(contract.stepDownAfterAudioS, audioS - streakStart!) else {
            return false
        }
        offered = true
        return true
    }
}
