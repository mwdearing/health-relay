import XCTest
@testable import HealthBridgeCompanionCore

private func quarantineCursorSaveDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("HealthBridgeQuarantineCursorSaveTests")
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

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
        let directory = try quarantineCursorSaveDirectory()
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
        let quarantined: FileOutboxQuarantineOutcome? = try outbox.quarantineItemReturningCheckpoint(
            id: items[0].id,
            reason: PermanentUploadRejection.invalidPayload,
            statusCode: 422
        )
        let outcome = try XCTUnwrap(quarantined)
        let store = FailingSyncCursorStore()
        let finalizer = OutboxDeliveryCursorFinalizer(outbox: outbox, cursorStore: store)

        XCTAssertThrowsError(try finalizer.completeAfterQuarantine(
            outcome,
            receiverBindingID: "receiver-a"
        ))

        XCTAssertEqual(store.saveAttempts, 1)
        // The window is quarantined and off the queue; the failed save does not put it back.
        let quarantinedIDs = try outbox.quarantinedItems().map { $0.itemID }
        XCTAssertEqual(quarantinedIDs, [items[0].id])
        let pendingItems = try outbox.pendingItems()
        XCTAssertTrue(pendingItems.isEmpty)
    }
}
