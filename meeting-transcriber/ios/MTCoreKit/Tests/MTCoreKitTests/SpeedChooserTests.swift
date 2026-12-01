import Foundation
import XCTest
@testable import MTCoreKit

/// The speed check's rules against every case of speed_vectors.json; numbers within the contract's tolerance.
final class SpeedChooserTests: XCTestCase {
    let k = Fixtures.contract
    let vectors = Fixtures.speedVectors

    func ladder(_ name: String) -> [LadderModel] {
        vectors["ladders"][name].array.map {
            LadderModel(id: $0["id"].string!, rank: $0["rank"].int!, family: $0["family"].string!, bytes: $0["bytes"].int64!,
                        bundled: $0["bundled"].bool!)
        }
    }

    func result(_ model: String, _ v: JSONValue) -> SpeedResult {
        SpeedResult(model: model, rtf: v["rtf"].double, rtfLive: v["rtf_live"].double, thermalEnd: v["thermal_end"].string,
                    error: v["error"].string)
    }

    func json(_ c: SpeedChoice) -> JSONValue {
        .object(["after_model": .optional(c.afterModel), "slow": .bool(c.slow), "live_model": .optional(c.liveModel),
                 "live_default": .bool(c.liveDefault), "hot": .bool(c.hot)])
    }

    func json(_ step: WalkStep) -> JSONValue {
        switch step {
        case let .measure(m, predicted):
            return .object(predicted.map { ["measure": .string(m), "predicted": .number($0)] } ?? ["measure": .string(m)])
        case let .skip(m, reason): return .object(["skip": .string(m), "reason": .string(reason.rawValue)])
        case let .askLive(m): return .object(["ask_live": .string(m)])
        case let .stop(stop):
            switch stop {
            case .passed: return .object(["stop": "passed"])
            case .declined: return .object(["stop": "declined"])
            case .ladderEnd: return .object(["stop": "ladder_end"])
            case let .error(m): return .object(["stop": "error", "model": .string(m)])
            case let .slow(m): return .object(["stop": "slow", "model": .string(m)])
            case let .ram(m): return .object(["stop": "ram", "model": .string(m)])
            case let .space(m): return .object(["stop": "space", "model": .string(m)])
            case let .predicted(m, p): return .object(["stop": "predicted", "model": .string(m), "predicted": .number(p)])
            }
        }
    }

    func testTheContractLoads() {
        XCTAssertEqual(k.clipS, 30)
        XCTAssertEqual(k.afterMax, 0.8)
        XCTAssertEqual(k.liveMax, 0.5)
        XCTAssertEqual(k.families, ["tiny": 1, "base": 2, "small": 3, "turbo": 4])
        XCTAssertEqual(k.tolerance, 1e-9)
        for m in ladder("ios") + ladder("android") { XCTAssertEqual(k.families[m.family], m.rank, m.id) }
    }

    func testRtfOfThePasses() {
        for v in vectors["rtf"].array {
            XCTAssertEqual(v["clip_s"].double, k.clipS)
            let (passes, rtf) = k.rtf(wallSeconds: v["wall_s"].array.map { $0.double! })
            XCTAssertTrue(JSONValue.array(passes.map(JSONValue.number)).same(v["rtf_passes"], tolerance: k.tolerance), "\(v)")
            XCTAssertTrue(JSONValue.optional(rtf).same(v["rtf"], tolerance: k.tolerance), "\(v)")
        }
    }

    func testChoose() {
        let cases = vectors["choose"].array
        XCTAssertEqual(cases.count, 16)
        for v in cases {
            let results = v["results"].array.map { result($0["model"].string!, $0) }
            let got = k.choose(results, ladder: ladder(v["ladder"].string!))
            XCTAssertEqual(json(got), v["choice"], v["name"].string!)
        }
    }

    func testIPhoneWalk() {
        let cases = vectors["ios_walk"].array
        XCTAssertEqual(cases.count, 16)
        for v in cases {
            var walk = IPhoneWalk(ladder: ladder("ios"), supported: v["supported"].strings,
                                  availableBytes: v["available_bytes"].int64!, freeBytes: v["free_bytes"].int64!,
                                  onDisk: Set(v["on_disk"].strings), contract: k)
            var answers = v["answers"].array.map { $0.bool! }
            var steps: [JSONValue] = []
            walking: for _ in 0..<50 {
                let step = walk.next()
                steps.append(json(step))
                switch step {
                case let .measure(m, _): walk.record(result(m, v["measure"][m]))
                case .askLive: walk.answer(answers.removeFirst())
                case .skip: continue
                case .stop: break walking
                }
            }
            XCTAssertTrue(JSONValue.array(steps).same(v["steps"], tolerance: k.tolerance),
                          "\(v["name"].string!): \(steps) != \(v["steps"])")
            XCTAssertEqual(json(walk.choice), v["choice"], v["name"].string!)
            XCTAssertTrue(answers.isEmpty, v["name"].string!)
            XCTAssertEqual(json(walk.next()), steps.last, "a stopped walk stays stopped: \(v["name"].string!)")
        }
    }

    func testAndroidWalk() {
        let cases = vectors["android_walk"].array
        XCTAssertEqual(cases.count, 12)
        for v in cases {
            var walk = AndroidWalk(ladder: ladder("android"), totalRamBytes: v["total_ram_bytes"].int64!,
                                   freeBytes: v["free_bytes"].int64!, onDisk: Set(v["on_disk"].strings), contract: k)
            var steps: [JSONValue] = []
            walking: for _ in 0..<50 {
                let step = walk.next()
                steps.append(json(step))
                switch step {
                case let .measure(m, _): walk.record(result(m, v["measure"][m]))
                case .stop: break walking
                default: XCTFail("Android walks neither skip nor ask")
                }
            }
            XCTAssertTrue(JSONValue.array(steps).same(v["steps"], tolerance: k.tolerance),
                          "\(v["name"].string!): \(steps) != \(v["steps"])")
            XCTAssertEqual(json(walk.choice), v["choice"], v["name"].string!)
        }
    }

    func testRunningRtfOverJobs() {
        for v in vectors["ema"].array {
            var value = v["start"].double
            var values: [JSONValue] = []
            for job in v["jobs"].array {
                value = k.runningRtf(value, audioS: job["audio_s"].double!, procS: job["proc_s"].double!)
                values.append(.optional(value))
            }
            XCTAssertTrue(JSONValue.array(values).same(v["values"], tolerance: k.tolerance), "\(v["name"].string!): \(values)")
        }
    }

    func testStepDownOffer() {
        for v in vectors["step_down"].array {
            var watch = StepDownWatch(contract: k, smallerExists: v["smaller_exists"].bool!)
            var offers: [Int] = []
            for (i, u) in v["updates"].array.enumerated() where watch.update(audioS: u[0].double!, procS: u[1].double!) {
                offers.append(i)
            }
            XCTAssertEqual(offers.first, v["offer_at"].int, v["name"].string!)
            XCTAssertLessThanOrEqual(offers.count, 1, "at most once per job: \(v["name"].string!)")
        }
    }

    func testLiveBacklogText() {
        for v in vectors["live_backlog"].array {
            XCTAssertEqual(k.liveBacklogText(v["backlog_s"].double!), v["text"].string, "\(v)")
        }
    }

    func testMeasureAgain() {
        func key(_ v: JSONValue) -> SpeedKey? {
            v.isNull ? nil : SpeedKey(device: v["device"].string!, os: v["os"].string!, engine: v["engine"].string!,
                                       catalogue: v["catalogue"].string!, compute: v["compute"].string!)
        }
        let cases = vectors["remeasure"].array
        XCTAssertEqual(cases.count, 11)
        for v in cases {
            let reasons = k.remeasureReasons(stored: key(v["stored"]), current: key(v["current"])!)
            XCTAssertEqual(reasons.map(\.rawValue), v["reasons"].strings, v["name"].string!)
            XCTAssertEqual(!reasons.isEmpty, v["remeasure"].bool, v["name"].string!)
        }
    }

    func testThermalStates() {
        for v in vectors["thermal"].array {
            let state = v["platform"].string == "android" ? k.androidThermalState(v["status"].int!) : v["state"].string
            XCTAssertEqual(state, v["state"].string, "\(v)")
            XCTAssertEqual(k.isHot(state), v["hot"].bool, "\(v)")
        }
    }

    func testTheIPhoneLadderIsTheCatalogue() throws {
        let catalogue = try ModelCatalogue(contentsOf: Fixtures.catalogueURL)
        XCTAssertEqual(catalogue.ladder, ladder("ios"))
    }

    func testSpeedFileRoundTrip() throws {
        let file = SpeedFile(
            key: SpeedKey(device: "iPhone17,2", os: "26.1", engine: "WhisperKit 1.1.1",
                          catalogue: "0f63a7800b00dd0226abd051b906c246e1907482", compute: "cpuAndNeuralEngine"),
            measuredAt: "2026-11-29T15:00:00+01:00", clip: "bundled", clipS: 30,
            results: [SpeedResult(model: "openai_whisper-base", rtf: 0.2, rtfLive: 0.3, thermalEnd: "fair")],
            choice: SpeedChoice(afterModel: "openai_whisper-base", liveModel: "openai_whisper-base", liveDefault: true),
            rtfJobs: ["openai_whisper-base": 0.21])
        let data = try JSONEncoder().encode(file)
        XCTAssertEqual(try JSONDecoder().decode(SpeedFile.self, from: data), file)
        let raw = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(raw["choice"]["after_model"], "openai_whisper-base")
        XCTAssertEqual(raw["rtf_jobs"]["openai_whisper-base"], .number(0.21))
        XCTAssertEqual(raw["results"][0]["rtf_live"], .number(0.3))
    }
}

extension JSONValue: ExpressibleByStringLiteral {
    init(stringLiteral value: String) { self = .string(value) }
}
