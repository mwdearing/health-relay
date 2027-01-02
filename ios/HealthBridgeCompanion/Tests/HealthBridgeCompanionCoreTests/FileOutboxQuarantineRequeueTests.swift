import XCTest
@testable import HealthBridgeCompanionCore

final class FileOutboxQuarantineRequeueTests: XCTestCase {
    private func makeOutbox() throws -> (FileOutbox, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("requeue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (try FileOutbox(directory: directory), directory)
    }

    private func quarantineOnly(_ outbox: FileOutbox, _ payload: Data) throws {
        let item = try outbox.enqueue(payload, receiverIdentity: "receiver-a")
        _ = try outbox.quarantineItem(id: item.id, reason: .invalidPayload, statusCode: 422)
    }

    func testRequeueRunsOncePerVersion() throws {
        let (outbox, directory) = try makeOutbox()
        defer { try? FileManager.default.removeItem(at: directory) }
        let payload = Data("window-one".utf8)
        try quarantineOnly(outbox, payload)
        XCTAssertEqual(try outbox.pendingItems().count, 0)
        XCTAssertEqual(try outbox.quarantinedItems().count, 1)

        XCTAssertEqual(try outbox.requeueQuarantinedOnce(appVersion: "1.0"), 1)
        let pending = try outbox.pendingItems()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(try Data(contentsOf: pending[0].fileURL), payload)
        XCTAssertEqual(pending[0].receiverIdentity, "receiver-a")
        XCTAssertEqual(try outbox.quarantinedItems().count, 0)

        // Same version: nothing moves, even when a window is quarantined again.
        try quarantineOnly(outbox, Data("window-two".utf8))
        XCTAssertEqual(try outbox.requeueQuarantinedOnce(appVersion: "1.0"), 0)
        XCTAssertEqual(try outbox.quarantinedItems().count, 1)

        // A new version requeues it.
        XCTAssertEqual(try outbox.requeueQuarantinedOnce(appVersion: "1.1"), 1)
        XCTAssertEqual(try outbox.pendingItems().count, 2)
    }

    func testSuccessfulUploadClearsRequeuedWindow() throws {
        let (outbox, directory) = try makeOutbox()
        defer { try? FileManager.default.removeItem(at: directory) }
        try quarantineOnly(outbox, Data("window".utf8))
        XCTAssertEqual(try outbox.requeueQuarantinedOnce(appVersion: "2.0"), 1)

        let item = try XCTUnwrap(try outbox.pendingItems().first)
        try outbox.markUploaded(item)
        XCTAssertEqual(try outbox.pendingItems().count, 0)
        XCTAssertEqual(try outbox.quarantinedItems().count, 0)
    }

    func testRejectedAgainInSameVersionStaysQuarantined() throws {
        let (outbox, directory) = try makeOutbox()
        defer { try? FileManager.default.removeItem(at: directory) }
        try quarantineOnly(outbox, Data("window".utf8))
        XCTAssertEqual(try outbox.requeueQuarantinedOnce(appVersion: "3.0"), 1)

        let item = try XCTUnwrap(try outbox.pendingItems().first)
        _ = try outbox.quarantineItem(id: item.id, reason: .invalidPayload, statusCode: 422)
        XCTAssertEqual(try outbox.requeueQuarantinedOnce(appVersion: "3.0"), 0)
        XCTAssertEqual(try outbox.quarantinedItems().count, 1)
        XCTAssertEqual(try outbox.pendingItems().count, 0)
    }

    func testDiscardStillRemovesQuarantinedWindow() throws {
        let (outbox, directory) = try makeOutbox()
        defer { try? FileManager.default.removeItem(at: directory) }
        try quarantineOnly(outbox, Data("window".utf8))
        XCTAssertEqual(try outbox.discardQuarantinedUploads(), 1)
        XCTAssertEqual(try outbox.requeueQuarantinedOnce(appVersion: "4.0"), 0)
        XCTAssertEqual(try outbox.pendingItems().count, 0)
    }

    func testRecordWithoutReceiverIdentityStillDecodes() throws {
        let legacy = Data("""
        {"itemID":"x","reason":"invalid_payload","statusCode":422,\
        "quarantinedAt":0,"byteCount":3}
        """.utf8)
        // The outbox writes and reads records with default JSON coders; match them.
        let record = try JSONDecoder().decode(FileOutboxQuarantineRecord.self, from: legacy)
        XCTAssertNil(record.receiverIdentity)
        XCTAssertEqual(record.itemID, "x")
    }
}
