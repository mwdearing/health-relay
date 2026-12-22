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

    /// A rejected window parks its generation retirement instead of applying it. The retirement is
    /// applied only when a later window on the same receiver finishes clean and covers that type.
    func testParkedRetirementIsAppliedOnlyByALaterCleanWindow() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let suite = "QuarantinedWindowProofTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let background = BackgroundSyncSettingsStore(userDefaults: defaults)
        let cursors = RecordingSyncCursorStore()
        let finalizer = OutboxDeliveryCursorFinalizer(
            outbox: outbox,
            cursorStore: cursors,
            proofStore: nil,
            pendingGenerationStore: background
        )

        let rejected = try outbox.enqueueSequence(
            [Data("synthetic-rejected".utf8)],
            receiverIdentity: receiver,
            cursorCheckpoint: makeCheckpoint(),
            pendingGenerationRetirements: ["heart_rate": 1]
        )
        let outcome = try XCTUnwrap(outbox.quarantineItemReturningCheckpoint(
            id: rejected[0].id,
            reason: .invalidPayload,
            statusCode: 422
        ))
        try finalizer.completeAfterQuarantine(outcome, receiverBindingID: receiver)
        XCTAssertEqual(
            try outbox.deferredRetirements(receiverIdentity: receiver),
            ["heart_rate": 1],
            "a rejected window parks its retirement rather than applying it"
        )

        let clean = try outbox.enqueueSequence(
            [Data("synthetic-clean".utf8)],
            receiverIdentity: receiver,
            cursorCheckpoint: FileOutboxCursorCheckpoint(
                receiverIdentity: receiver,
                sourceKey: source,
                cursorKind: kind,
                cursorValue: "synthetic-anchor-2",
                coreLaneUploadProof: .steps
            ),
            pendingGenerationRetirements: ["heart_rate": 1]
        )
        try finalizer.recordDirectReceiverAcceptance(
            itemID: clean[0].id,
            receiverBindingID: receiver
        )

        XCTAssertEqual(
            try outbox.deferredRetirements(receiverIdentity: receiver),
            [:],
            "the later clean window applies the parked retirement and clears it"
        )
    }
}
