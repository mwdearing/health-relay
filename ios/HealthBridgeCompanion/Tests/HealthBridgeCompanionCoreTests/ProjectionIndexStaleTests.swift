import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

// A prepared index update must not overwrite an index that changed after it was prepared.
// Prepare and enqueue run under separate lock sections, so another cycle can commit in between.
final class ProjectionIndexStaleTests: XCTestCase {
    private func makeBatch(dayStart: Date, dayEnd: Date, value: Double, type: String) throws -> HealthBridgeBatchV1 {
        let aggregate = HealthKitDailyActivityAggregate(
            typeCode: type, dayStart: dayStart, dayEnd: dayEnd, value: value, isComplete: true,
            timeZoneIdentifier: "UTC"
        )
        let built = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: [aggregate], typeCodes: [type], windowStart: dayStart, windowEnd: dayEnd,
            generatedAt: dayEnd
        ))
        return HealthBridgeBatchV1(
            generatedAt: built.generatedAt, exportWindow: built.exportWindow,
            sources: [HealthBridgeAppleHealthSource.phone],
            healthTypes: built.healthTypes, samples: built.samples, workouts: [], sleepSessions: [],
            deletedRecords: [], sync: built.sync
        )
    }

    func testEnqueueRejectsPreparedIndexThatChangedAfterPrepare() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let receiver = "synthetic-receiver"
        let type = "basal_energy"
        let dayA = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 15)))
        let dayAEnd = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: dayA))
        let dayB = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: dayAEnd))
        let dayBEnd = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: dayB))

        // Prepare A, then let another prepare and enqueue cycle commit its index for B.
        let batchA = try makeBatch(dayStart: dayA, dayEnd: dayAEnd, value: 1, type: type)
        let orderA = try outbox.reserveDailyProjectionObservation()
        let preparedA = try outbox.prepareProjectionRawBatches(
            [batchA], order: orderA, receiverBindingID: receiver, typeCode: type,
            fallbackStart: dayA, end: dayAEnd, calendar: calendar
        )
        let batchB = try makeBatch(dayStart: dayB, dayEnd: dayBEnd, value: 2, type: type)
        let orderB = try outbox.reserveDailyProjectionObservation()
        let preparedB = try outbox.prepareProjectionRawBatches(
            [batchB], order: orderB, receiverBindingID: receiver, typeCode: type,
            fallbackStart: dayB, end: dayBEnd, calendar: calendar
        )
        let payloadsB = try preparedB.batches.map { try JSONEncoder().encode($0) }
        _ = try outbox.enqueueSequence(
            payloadsB, receiverIdentity: receiver, projectionIndexUpdate: preparedB.indexUpdate
        )
        let pendingBefore = try outbox.pendingItems().count

        // Committing the stale A update must fail and leave nothing behind.
        let payloadsA = try preparedA.batches.map { try JSONEncoder().encode($0) }
        XCTAssertThrowsError(try outbox.enqueueSequence(
            payloadsA, receiverIdentity: receiver, projectionIndexUpdate: preparedA.indexUpdate
        )) { error in
            XCTAssertEqual(error as? FileOutbox.ProjectionIndexError, .staleIndex)
        }
        XCTAssertEqual(try outbox.pendingItems().count, pendingBefore)
    }
    // An observation reserved before the outbox's sequence state was reset must not enqueue afterwards.
    // The reset is simulated by removing the sequence manifest and reopening, which leaves no namespace.
    // The control runs the same steps without the reset and must enqueue.
    private func observationFixture(
        directory: URL
    ) throws -> (outbox: FileOutbox, payloads: [Data], receiver: String) {
        let outbox = try FileOutbox(directory: directory)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let receiver = "synthetic-receiver"
        let type = "basal_energy"
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 15)))
        let dayEnd = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: day))
        let batch = try makeBatch(dayStart: day, dayEnd: dayEnd, value: 1, type: type)
        let order = try outbox.reserveDailyProjectionObservation()
        let prepared = try outbox.prepareProjectionRawBatches(
            [batch], order: order, receiverBindingID: receiver, typeCode: type,
            fallbackStart: day, end: dayEnd, calendar: calendar
        )
        let payloads = try prepared.batches.map { try JSONEncoder().encode($0) }
        return (outbox, payloads, receiver)
    }

    func testEnqueueRefusesObservationReservedBeforeOutboxReset() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try observationFixture(directory: directory)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(".fifo-sequence"))
        let reopened = try FileOutbox(directory: directory)

        XCTAssertThrowsError(try reopened.enqueueSequence(
            fixture.payloads, receiverIdentity: fixture.receiver
        )) { error in
            XCTAssertEqual(error as? DailyProjectionObservationGenerationError, .stale)
        }
        XCTAssertEqual(try reopened.pendingItems().count, 0)
    }

    func testEnqueueAcceptsObservationReservedInSameOutbox() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try observationFixture(directory: directory)

        _ = try fixture.outbox.enqueueSequence(fixture.payloads, receiverIdentity: fixture.receiver)
        XCTAssertEqual(try fixture.outbox.pendingItems().count, fixture.payloads.count)
    }
    // A statistics window noted for an order whose enqueue then fails must still need repair.
    // The note writes repair intervals only; it never marks coverage, so a failed enqueue must not leave the window covered.
    func testFailedEnqueueKeepsStatisticsWindowForRepair() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let receiver = "synthetic-receiver"
        let type = "basal_energy"
        let sourceKey = HealthBridgeAppleHealthSource.phone.sourceKey
        let dayA = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 15)))
        let dayAEnd = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: dayA))
        let dayB = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: dayAEnd))
        let dayBEnd = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: dayB))

        // Prepare a payload for order A. Then note an empty statistics window for a later order.
        // The note changes the index, so the enqueue for A is stale.
        let batchA = try makeBatch(dayStart: dayA, dayEnd: dayAEnd, value: 1, type: type)
        let orderA = try outbox.reserveDailyProjectionObservation()
        let preparedA = try outbox.prepareProjectionRawBatches(
            [batchA], order: orderA, receiverBindingID: receiver, typeCode: type,
            fallbackStart: dayA, end: dayAEnd, calendar: calendar
        )
        let payloadsA = try preparedA.batches.map { try JSONEncoder().encode($0) }

        let orderW = try outbox.reserveDailyProjectionObservation()
        let emptyWindow = HealthBridgeBatchV1(
            generatedAt: batchA.generatedAt, exportWindow: batchA.exportWindow,
            sources: batchA.sources, healthTypes: batchA.healthTypes,
            samples: [], workouts: [], sleepSessions: [], deletedRecords: [], sync: batchA.sync
        )
        try outbox.noteProjectionStatisticsWindow(
            batch: emptyWindow, order: orderW, receiverBindingID: receiver,
            typeCodes: [type], start: dayA, end: dayBEnd, calendar: calendar
        )

        XCTAssertThrowsError(try outbox.enqueueSequence(
            payloadsA, receiverIdentity: receiver, projectionIndexUpdate: preparedA.indexUpdate
        )) { error in
            XCTAssertEqual(error as? FileOutbox.ProjectionIndexError, .staleIndex)
        }
        XCTAssertEqual(try outbox.pendingItems().count, 0)
        // The window still needs repair: a repair start exists for the type.
        XCTAssertNotNil(try outbox.projectionRepairStart(
            receiverBindingID: receiver, sourceKey: sourceKey, typeCodes: [type]
        ))
    }
}
