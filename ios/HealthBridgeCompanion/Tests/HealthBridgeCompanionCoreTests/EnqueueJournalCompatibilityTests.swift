import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

final class EnqueueJournalCompatibilityTests: XCTestCase {
    /// A journal written before quarantine and direct-acknowledgement fields existed must
    /// still load. Those fields decode as nil, so no quarantine or proof is inferred.
    func testJournalWithoutQuarantineFieldsDecodesAsNoQuarantine() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let id = "00000000000000000001-old"
        try Data("old-payload".utf8).write(
            to: directory.appendingPathComponent(id).appendingPathExtension("json")
        )
        try Data(
            #"{"entries":[{"id":"00000000000000000001-old","receiverIdentity":"receiver-a","sequence":1}],"nextSequence":2,"version":3}"#.utf8
        ).write(to: directory.appendingPathComponent(".fifo-sequence"))
        try Data(
            #"{"transactions":[{"cursorCheckpoint":{"cursorKind":"heart-anchor","cursorValue":"v1","receiverIdentity":"receiver-a","sourceKey":"synthetic-source"},"entries":[{"id":"00000000000000000001-old","receiverIdentity":"receiver-a","sequence":1}]}],"version":2}"#.utf8
        ).write(to: directory.appendingPathComponent(".enqueue-transaction"))

        let outbox = try FileOutbox(directory: directory)

        XCTAssertEqual(try outbox.pendingItems().map(\.id), [id])
        XCTAssertTrue(try outbox.quarantinedItems().isEmpty)
        XCTAssertEqual(try outbox.pendingCursorCheckpoint()?.cursorValue, "v1")
    }
}
