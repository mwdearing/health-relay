import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

final class ProjectionIndexJournalCompatibilityTests: XCTestCase {
    // A journal written before projectionIndexUpdate existed has no such key. It must decode
    // with the field as nil, so an app update recovers the journal normally.
    func testJournalWithoutProjectionIndexKeyDecodesAsNil() throws {
        let transaction = FileOutbox.EnqueueTransaction(
            version: FileOutbox.EnqueueTransaction.currentVersion,
            entries: [],
            cursorCheckpoint: nil
        )
        let encoded = try JSONEncoder().encode(transaction)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "projectionIndexUpdate")
        let oldFormat = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(FileOutbox.EnqueueTransaction.self, from: oldFormat)
        XCTAssertNil(decoded.projectionIndexUpdate)
    }
}
