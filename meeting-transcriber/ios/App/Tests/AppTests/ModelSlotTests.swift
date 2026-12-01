import Foundation
import XCTest
@testable import MeetingTranscriber

/// ModelSlot (EngineHost's one model in memory): callers that come while a model loads wait for that load.
final class ModelSlotTests: XCTestCase {
    final class FakeModel: Sendable {
        let name: String
        let serial: Int
        init(name: String, serial: Int) {
            self.name = name
            self.serial = serial
        }
    }

    struct LoadFailed: Error {}

    /// Counts the loads and how many run at the same time; each load takes 50 ms.
    actor Loads {
        private(set) var started = 0
        private(set) var running = 0
        private(set) var mostAtOnce = 0
        var failNext = false

        func setFailNext() { failNext = true }

        func load(_ name: String) async throws -> FakeModel {
            started += 1
            running += 1
            mostAtOnce = max(mostAtOnce, running)
            let serial = started
            let fail = failNext
            failNext = false
            try? await Task.sleep(nanoseconds: 50_000_000)
            running -= 1
            if fail { throw LoadFailed() }
            return FakeModel(name: name, serial: serial)
        }
    }

    func testCallersOfTheSameModelShareOneLoad() async throws {
        let slot = ModelSlot<FakeModel>()
        let loads = Loads()
        async let first = slot.get("large") { try await loads.load("large") }
        async let second = slot.get("large") { try await loads.load("large") }
        let (a, b) = try await (first, second)
        let started = await loads.started
        XCTAssertEqual(started, 1)
        XCTAssertTrue(a.model === b.model)
        XCTAssertEqual([a.fresh, b.fresh].filter { $0 }.count, 1)
        let held = try await slot.get("large") { try await loads.load("large") }
        XCTAssertFalse(held.fresh)
        let startedAfter = await loads.started
        XCTAssertEqual(startedAfter, 1)
    }

    func testTwoModelsNeverLoadAtTheSameTime() async throws {
        let slot = ModelSlot<FakeModel>()
        let loads = Loads()
        try await withThrowingTaskGroup(of: FakeModel.self) { group in
            for name in ["large", "small", "large", "small"] {
                group.addTask { try await slot.get(name) { try await loads.load(name) }.model }
            }
            for try await model in group { XCTAssertTrue(["large", "small"].contains(model.name)) }
        }
        let most = await loads.mostAtOnce
        XCTAssertEqual(most, 1)
    }

    func testAFailedLoadIsTriedAgainByTheNextCaller() async throws {
        let slot = ModelSlot<FakeModel>()
        let loads = Loads()
        await loads.setFailNext()
        do {
            _ = try await slot.get("large") { try await loads.load("large") }
            XCTFail("the first load fails")
        } catch is LoadFailed {}
        let name = await slot.name
        XCTAssertNil(name)
        let again = try await slot.get("large") { try await loads.load("large") }
        XCTAssertTrue(again.fresh)
        XCTAssertEqual(again.model.serial, 2)
    }
}
