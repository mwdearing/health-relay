import XCTest
@testable import HealthBridgeCompanionCore

final class DeferredRetirementTests: XCTestCase {
    func testRejectedLastEntryParksItsRetirementsInsteadOfDroppingThem() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let items = try outbox.enqueueSequence(
            [Data("synthetic-chunk".utf8)],
            receiverIdentity: "receiver-a",
            pendingGenerationRetirements: ["steps": 2]
        )

        _ = try XCTUnwrap(outbox.quarantineItemReturningCheckpoint(
            id: items[0].id,
            reason: .invalidPayload,
            statusCode: 422
        ))

        // The retirement is kept for a later clean window. It is not applied here.
        XCTAssertEqual(try outbox.deferredRetirements(receiverIdentity: "receiver-a"), ["steps": 2])
    }

    func testParkedRetirementsSurviveRelaunch() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        try outbox.deferRetirements(["heart_rate": 1], receiverIdentity: "receiver-a")

        let relaunched = try FileOutbox(directory: directory)

        XCTAssertEqual(
            try relaunched.deferredRetirements(receiverIdentity: "receiver-a"),
            ["heart_rate": 1]
        )
    }

    func testParkingKeepsTheLargerCountSoARepeatedSaveIsIdempotent() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)

        try outbox.deferRetirements(["steps": 2], receiverIdentity: "receiver-a")
        try outbox.deferRetirements(["steps": 2], receiverIdentity: "receiver-a")
        try outbox.deferRetirements(["steps": 1], receiverIdentity: "receiver-a")

        XCTAssertEqual(try outbox.deferredRetirements(receiverIdentity: "receiver-a"), ["steps": 2])
    }

    func testAbsentStoreLoadsAsEmpty() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)

        XCTAssertEqual(try outbox.deferredRetirements(receiverIdentity: "receiver-a"), [:])
    }

    func testLaneResetDropsParkedRetirements() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        try outbox.deferRetirements(["steps": 3], receiverIdentity: "receiver-a")

        // The full lane reset lives on the sleep manifest store and removes the parked file
        // directly; this checks the per-receiver clear that the outbox exposes.
        try outbox.clearDeferredRetirements(receiverIdentity: "receiver-a")

        XCTAssertEqual(try outbox.deferredRetirements(receiverIdentity: "receiver-a"), [:])
    }

    func testParkingIsKeyedByReceiver() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        try outbox.deferRetirements(["steps": 1], receiverIdentity: "receiver-a")

        XCTAssertEqual(try outbox.deferredRetirements(receiverIdentity: "receiver-b"), [:])
    }

    func testParkedStoreIsNotAdoptedAsAnOutboxPayload() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let rejected = try outbox.enqueueSequence(
            [Data("synthetic-rejected".utf8)],
            receiverIdentity: "receiver-a",
            pendingGenerationRetirements: ["steps": 1]
        )
        let later = try outbox.enqueueSequence(
            [Data("synthetic-later".utf8)],
            receiverIdentity: "receiver-a"
        )

        _ = try XCTUnwrap(outbox.quarantineItemReturningCheckpoint(
            id: rejected[0].id,
            reason: .invalidPayload,
            statusCode: 422
        ))

        // The parked store must never count as a pending payload, or it would block the queue.
        XCTAssertEqual(try outbox.pendingItems().map(\.id), later.map(\.id))
    }
}

private func temporaryDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}
