import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

// A stored daily-projection payload whose cursor is malformed must still retire on
// acknowledgement, so it cannot stick in the outbox.
final class ProjectionMalformedAcknowledgementTests: XCTestCase {
    func testAcknowledgementRetiresPayloadWithMalformedProjectionCursor() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let receiver = "synthetic-receiver"
        let source = HealthBridgeAppleHealthSource.phone
        let type = "steps"
        let dayStart = Date(timeIntervalSince1970: 0)
        let dayEnd = Date(timeIntervalSince1970: 86_400)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let aggregate = HealthKitDailyActivityAggregate(
            typeCode: type, dayStart: dayStart, dayEnd: dayEnd, value: 1, isComplete: true,
            timeZoneIdentifier: "UTC"
        )
        let base = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: [aggregate], typeCodes: [type], windowStart: dayStart,
            windowEnd: dayEnd, generatedAt: dayEnd
        ))

        // Enqueue a valid observation, then overwrite its stored payload with a copy whose
        // daily-projection cursor is malformed, as a payload written before the enqueue check
        // could contain.
        let order = try outbox.reserveDailyProjectionObservation()
        try outbox.noteProjectionStatisticsWindow(
            batch: base, order: order, receiverBindingID: receiver,
            typeCodes: [type], start: dayStart, end: dayEnd, calendar: utc
        )
        let observed = try DailyProjectionObservation(
            order: order, typeCode: type, statisticsWindow: base.exportWindow
        ).appending(to: base)
        let item = try XCTUnwrap(outbox.enqueueSequence(
            [try JSONEncoder().encode(observed)], receiverIdentity: receiver, pendingGenerationRetirements: [:]
        ).first)

        let malformed = HealthBridgeBatchV1(
            generatedAt: base.generatedAt, exportWindow: base.exportWindow,
            sources: [source], healthTypes: base.healthTypes,
            samples: [], workouts: [], sleepSessions: [], deletedRecords: [],
            sync: HealthBridgeSyncContext(
                syncWindow: base.sync.syncWindow,
                cursors: [HealthBridgeSyncCursor(
                    sourceKey: source.sourceKey,
                    cursorKind: DailyProjectionObservation.cursorPrefix + type,
                    cursorValue: "{not json"
                )]
            )
        )
        try JSONEncoder().encode(malformed).write(to: outbox.finalPayloadURL(for: item.id), options: .atomic)

        if let record = try outbox.recordDirectUploadAccepted(itemID: item.id, receiverIdentity: receiver) {
            try outbox.acknowledgeFinalizationRecord(record)
        }
        XCTAssertEqual(try outbox.pendingItems().count, 0)
    }
}
