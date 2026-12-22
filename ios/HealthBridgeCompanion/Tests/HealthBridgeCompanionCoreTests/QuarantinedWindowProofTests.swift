import XCTest
@testable import HealthBridgeCompanionCore

private final class RecordingSyncCursorStore: SyncCursorStoring {
    private(set) var values: [String: String] = [:]

    func cursorValue(receiverBindingID: String, sourceKey: String, cursorKind: String) throws -> String? {
        values[key(receiverBindingID, sourceKey, cursorKind)]
    }

    func saveCursorValue(
        _ value: String,
        receiverBindingID: String,
        sourceKey: String,
        cursorKind: String
    ) throws {
        values[key(receiverBindingID, sourceKey, cursorKind)] = value
    }

    private func key(_ receiver: String, _ source: String, _ kind: String) -> String {
        "\(receiver)|\(source)|\(kind)"
    }
}

final class QuarantinedWindowProofTests: XCTestCase {
    private let receiver = "receiver-a"
    private let source = "apple_health.phone"
    private let kind = "anchored_step_sync"

    private func makeCheckpoint() -> FileOutboxCursorCheckpoint {
        FileOutboxCursorCheckpoint(
            receiverIdentity: receiver,
            sourceKey: source,
            cursorKind: kind,
            cursorValue: "synthetic-anchor",
            coreLaneUploadProof: .steps
        )
    }

    private func makeProofStore() -> (CoreLaneUploadProofStore, String) {
        let suite = "QuarantinedWindowProofTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (CoreLaneUploadProofStore(userDefaults: defaults), suite)
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Order 1: one sibling is quarantined first, then the other is accepted.
    func testQuarantineBeforeSiblingAcceptanceRecordsNoProofAndMovesTheCursor() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let items = try outbox.enqueueSequence(
            [Data("synthetic-rejected".utf8), Data("synthetic-accepted".utf8)],
            receiverIdentity: receiver,
            cursorCheckpoint: makeCheckpoint()
        )
        let (proofs, suite) = makeProofStore()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let cursors = RecordingSyncCursorStore()
        let finalizer = OutboxDeliveryCursorFinalizer(
            outbox: outbox,
            cursorStore: cursors,
            proofStore: proofs
        )

        let outcome = try XCTUnwrap(outbox.quarantineItemReturningCheckpoint(
            id: items[0].id,
            reason: .invalidPayload,
            statusCode: 422
        ))
        try finalizer.completeAfterQuarantine(outcome, receiverBindingID: receiver)
        XCTAssertFalse(proofs.hasUploadedRecords(lane: .steps, receiverBindingID: receiver))

        try finalizer.recordDirectReceiverAcceptance(
            itemID: items[1].id,
            receiverBindingID: receiver
        )

        XCTAssertFalse(
            proofs.hasUploadedRecords(lane: .steps, receiverBindingID: receiver),
            "a window with a quarantined sibling must not record an upload proof"
        )
        XCTAssertEqual(
            try cursors.cursorValue(receiverBindingID: receiver, sourceKey: source, cursorKind: kind),
            "synthetic-anchor"
        )
    }

    /// Order 2: the sibling is accepted first, then the other one is quarantined.
    func testSiblingAcceptanceBeforeQuarantineRecordsNoProofAndMovesTheCursor() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let items = try outbox.enqueueSequence(
            [Data("synthetic-rejected".utf8), Data("synthetic-accepted".utf8)],
            receiverIdentity: receiver,
            cursorCheckpoint: makeCheckpoint()
        )
        let (proofs, suite) = makeProofStore()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let cursors = RecordingSyncCursorStore()
        let finalizer = OutboxDeliveryCursorFinalizer(
            outbox: outbox,
            cursorStore: cursors,
            proofStore: proofs
        )

        try finalizer.recordDirectReceiverAcceptance(
            itemID: items[1].id,
            receiverBindingID: receiver
        )
        XCTAssertFalse(proofs.hasUploadedRecords(lane: .steps, receiverBindingID: receiver))

        let outcome = try XCTUnwrap(outbox.quarantineItemReturningCheckpoint(
            id: items[0].id,
            reason: .invalidPayload,
            statusCode: 422
        ))
        try finalizer.completeAfterQuarantine(outcome, receiverBindingID: receiver)

        XCTAssertFalse(
            proofs.hasUploadedRecords(lane: .steps, receiverBindingID: receiver),
            "a window with a quarantined sibling must not record an upload proof"
        )
        XCTAssertEqual(
            try cursors.cursorValue(receiverBindingID: receiver, sourceKey: source, cursorKind: kind),
            "synthetic-anchor"
        )
    }
}
