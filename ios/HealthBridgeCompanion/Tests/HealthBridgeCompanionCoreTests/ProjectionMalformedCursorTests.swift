import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

// A malformed daily-projection cursor must not reach the outbox.
final class ProjectionMalformedCursorTests: XCTestCase {
    func testEnqueueRejectsMalformedProjectionCursor() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let dayStart = Date(timeIntervalSince1970: 0)
        let dayEnd = Date(timeIntervalSince1970: 86_400)
        let aggregate = HealthKitDailyActivityAggregate(
            typeCode: "steps", dayStart: dayStart, dayEnd: dayEnd, value: 1, isComplete: true,
            timeZoneIdentifier: "UTC"
        )
        let base = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: [aggregate], typeCodes: ["steps"], windowStart: dayStart,
            windowEnd: dayEnd, generatedAt: dayEnd
        ))
        let malformed = HealthBridgeBatchV1(
            generatedAt: base.generatedAt, exportWindow: base.exportWindow,
            sources: [HealthBridgeAppleHealthSource.phone], healthTypes: base.healthTypes,
            samples: [], workouts: [], sleepSessions: [], deletedRecords: [],
            sync: HealthBridgeSyncContext(
                syncWindow: base.sync.syncWindow,
                cursors: [HealthBridgeSyncCursor(
                    sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                    cursorKind: DailyProjectionObservation.cursorPrefix + "steps",
                    cursorValue: "{not json"
                )]
            )
        )
        let payload = try JSONEncoder().encode(malformed)
        XCTAssertThrowsError(try outbox.enqueueSequence([payload], receiverIdentity: "synthetic-local-binding"))
        XCTAssertEqual(try outbox.pendingItems().count, 0)
    }
}
