import Foundation
import XCTest
@testable import MTCoreKit

/// The files the tests read, found from this file's own path, so they are the same on Linux and in the simulator:
/// meeting-transcriber/shared/*.json and meeting-transcriber/ios/App/Resources/model_catalogue.json.
enum Fixtures {
    static let testsFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()      // Tests/MTCoreKitTests
    static let iosFolder = testsFolder.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let shared = iosFolder.deletingLastPathComponent().appendingPathComponent("shared", isDirectory: true)
    static let catalogueURL = iosFolder.appendingPathComponent("App/Resources/model_catalogue.json")

    static func url(_ name: String) -> URL { shared.appendingPathComponent(name) }

    static func load(_ name: String) -> JSONValue {
        do {
            return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url(name)))
        } catch {
            fatalError("cannot read \(url(name).path): \(error)")
        }
    }

    static let core = load("core_vectors.json")
    static let madeUpVectors = load("made_up_vectors.json")
    static let speedVectors = load("speed_vectors.json")
    static let languages = load("languages.json")

    static let rules: MadeUpRules = {
        do { return try MadeUpRules(contentsOf: url("made_up.json")) } catch { fatalError("made_up.json: \(error)") }
    }()

    static let contract: SpeedContract = {
        do { return try SpeedContract(contentsOf: url("speed_contract.json")) } catch { fatalError("speed_contract.json: \(error)") }
    }()
}

/// Any JSON value. Strings compare code point for code point (Python's ==), not by Swift's canonical equivalence.
enum JSONValue: Decodable, Equatable, Sendable, CustomStringConvertible {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? c.decode(Double.self) {
            self = .number(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    static func == (a: JSONValue, b: JSONValue) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case let (.bool(x), .bool(y)): return x == y
        case let (.number(x), .number(y)): return x == y
        case let (.string(x), .string(y)): return x.unicodeScalars.elementsEqual(y.unicodeScalars)
        case let (.array(x), .array(y)): return x.count == y.count && zip(x, y).allSatisfy { $0 == $1 }
        case let (.object(x), .object(y)):
            return x.count == y.count && x.allSatisfy { key, value in y[key].map { $0 == value } ?? false }
        default: return false
        }
    }

    subscript(key: String) -> JSONValue {
        if case .object(let o) = self { return o[key] ?? .null }
        return .null
    }

    subscript(index: Int) -> JSONValue {
        if case .array(let a) = self, a.indices.contains(index) { return a[index] }
        return .null
    }

    var isNull: Bool { self == .null }
    var string: String? { if case .string(let s) = self { return s }; return nil }
    var double: Double? { if case .number(let n) = self { return n }; return nil }
    var int: Int? { double.map { Int($0) } }
    var int64: Int64? { double.map { Int64($0) } }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var array: [JSONValue] { if case .array(let a) = self { return a }; return [] }
    var object: [String: JSONValue] { if case .object(let o) = self { return o }; return [:] }
    var strings: [String] { array.compactMap(\.string) }

    var description: String {
        switch self {
        case .null: return "null"
        case .bool(let b): return "\(b)"
        case .number(let n): return "\(n)"
        case .string(let s): return "\"\(s.unicodeScalars.map { $0.isASCII ? String($0) : "\\u{\(String($0.value, radix: 16))}" }.joined())\""
        case .array(let a): return "[" + a.map(\.description).joined(separator: ", ") + "]"
        case .object(let o): return "{" + o.keys.sorted().map { "\"\($0)\": \(o[$0]!.description)" }.joined(separator: ", ") + "}"
        }
    }

    /// Equal, numbers within `tolerance` (the speed check's comparison).
    func same(_ other: JSONValue, tolerance: Double) -> Bool {
        switch (self, other) {
        case let (.number(x), .number(y)): return Swift.abs(x - y) <= tolerance
        case let (.array(x), .array(y)): return x.count == y.count && zip(x, y).allSatisfy { $0.same($1, tolerance: tolerance) }
        case let (.object(x), .object(y)):
            return x.count == y.count && x.allSatisfy { key, value in y[key].map { value.same($0, tolerance: tolerance) } ?? false }
        default: return self == other
        }
    }
}

extension JSONValue {
    static func optional(_ s: String?) -> JSONValue { s.map(JSONValue.string) ?? .null }
    static func optional(_ d: Double?) -> JSONValue { d.map(JSONValue.number) ?? .null }
}

/// The dict mt.py has for a line: the keys it sets, the engine's values as _lp, _temp, _cr.
func pyDict(_ line: TranscriptLine) -> JSONValue {
    if let note = line.note { return .object(["t": .optional(line.t), "note": .string(note)]) }
    var d: [String: JSONValue] = ["t": .optional(line.t), "lang": .optional(line.lang), "conf": .number(line.conf),
                                  "text": .optional(line.text)]
    if let end = line.end { d["end"] = .number(end) }
    if line.guess { d["guess"] = .bool(true) }
    if let speaker = line.speaker { d["speaker"] = .string(speaker) }
    if let madeUp = line.madeUp { d["made_up"] = .string(madeUp) }
    if let x = line.logprob { d["_lp"] = .number(x) }
    if let x = line.temperature { d["_temp"] = .number(x) }
    if let x = line.compression { d["_cr"] = .number(x) }
    if !line.doubt.isEmpty { d["doubt"] = .array(line.doubt.map(JSONValue.string)) }
    if line.doubtful { d["doubtful"] = .bool(true) }
    return .object(d)
}

/// A line from a vector's dict (the keys of mt.py's lines).
func line(from v: JSONValue) -> TranscriptLine {
    if let note = v["note"].string { return .note(note, at: v["t"].double) }
    var l = TranscriptLine(t: v["t"].double, end: v["end"].double, lang: v["lang"].string, conf: v["conf"].double ?? 1.0,
                           text: v["text"].string ?? "", guess: v["guess"].bool ?? false, speaker: v["speaker"].string,
                           madeUp: v["made_up"].string)
    l.logprob = v["_lp"].double
    l.temperature = v["_temp"].double
    l.compression = v["_cr"].double
    l.doubt = v["doubt"].strings
    l.doubtful = v["doubtful"].bool ?? false
    return l
}

func probabilities(_ v: JSONValue) -> LanguageProbabilities {
    v.array.map { (code: $0[0].string!, p: $0[1].double!) }
}

/// Code point equality, with both texts shown on failure.
func assertSameText(_ got: String?, _ want: String?, _ message: @autoclosure () -> String = "",
                    file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(JSONValue.optional(got), JSONValue.optional(want), message(), file: file, line: line)
}
