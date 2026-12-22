import XCTest
@testable import HealthBridgeCompanionCore

private final class FailingSyncCursorStore: SyncCursorStoring {
    struct SaveFailed: Error {}
    private(set) var saveAttempts = 0

    func cursorValue(receiverBindingID _: String, sourceKey _: String, cursorKind _: String) throws -> String? {
        nil
    }

    func saveCursorValue(
        _: String,
        receiverBindingID _: String,
        sourceKey _: String,
        cursorKind _: String
    ) throws {
        saveAttempts += 1
        throw SaveFailed()
    }
}

final class QuarantineCursorSaveTests: XCTestCase {
    func testFailedCursorSaveAfterQuarantineSurfacesAndKeepsTheDroppedWindowQuarantined() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let checkpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: "receiver-a",
            sourceKey: "apple_health.phone",
            cursorKind: "anchored_step_sync",
            cursorValue: "synthetic-anchor"
        )
        let items = try outbox.enqueueSequence(
            [Data("synthetic-rejected".utf8)],
            receiverIdentity: "receiver-a",
            cursorCheckpoint: checkpoint
        )
        let outcome = try XCTUnwrap(outbox.quarantineItemReturningCheckpoint(
            id: items[0].id,
            reason: .invalidPayload,
            statusCode: 422
        ))
        let store = FailingSyncCursorStore()
        let finalizer = OutboxDeliveryCursorFinalizer(outbox: outbox, cursorStore: store)

        XCTAssertThrowsError(try finalizer.completeAfterQuarantine(
            outcome,
            receiverBindingID: "receiver-a"
        ))

        XCTAssertEqual(store.saveAttempts, 1)
        // The window is quarantined and off the queue; the failed save does not put it back.
        XCTAssertEqual(try outbox.quarantinedItems().map(\.itemID), [items[0].id])
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
    }
}
