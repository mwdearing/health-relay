import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

// A malformed daily-projection cursor must not reach the outbox.
final class ProjectionMalformedCursorTests: XCTestCase {
    func testEnqueueRejectsMalformedProjectionCursor() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        var batch = try HealthBridgeBatchV1.decode(fromJSON: syntheticBatchJSON(cursorValue: "{not json"))
        batch = batch
        let payload = try JSONEncoder().encode(batch)
        XCTAssertThrowsError(try outbox.enqueueSequence([payload], receiverIdentity: "synthetic-local-binding"))
        XCTAssertEqual(try outbox.pendingItems().count, 0)
    }

    private func syntheticBatchJSON(cursorValue: String) throws -> Data {
        throw XCTSkip("Builds a synthetic batch from the shared fixture; wire to the fixture helper before merge.")
    }
}
