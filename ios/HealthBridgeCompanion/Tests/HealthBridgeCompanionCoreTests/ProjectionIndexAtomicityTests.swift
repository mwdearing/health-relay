import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

// The projection interval index must commit in the same transaction as the payloads it
// describes. If the enqueue fails, the index must not claim days that were never queued.
final class ProjectionIndexAtomicityTests: XCTestCase {
    private func makeBatch(
        dayStart: Date, dayEnd: Date, windowEnd: Date, value: Double, type: String
    ) throws -> HealthBridgeBatchV1 {
        let aggregate = HealthKitDailyActivityAggregate(
            typeCode: type, dayStart: dayStart, dayEnd: dayEnd, value: value, isComplete: true,
            timeZoneIdentifier: "UTC"
        )
        let built = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: [aggregate], typeCodes: [type], windowStart: dayStart, windowEnd: windowEnd,
            generatedAt: windowEnd
        ))
        return HealthBridgeBatchV1(
            generatedAt: built.generatedAt, exportWindow: built.exportWindow,
            sources: [HealthBridgeAppleHealthSource.phone],
            healthTypes: built.healthTypes, samples: built.samples, workouts: [], sleepSessions: [],
            deletedRecords: [], sync: built.sync
        )
    }

    private func intervalIndexCount(in directory: URL) throws -> Int {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: directory.appendingPathComponent(".fifo-sequence"))
        ) as? [String: Any])
        let index = json["projectionIntervals"] as? [String: Any] ?? [:]
        return index.count
    }

    private func fixtures() throws -> (URL, FileOutbox, [HealthBridgeBatchV1], DailyProjectionObservationOrder, Calendar, Date, Date) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let outbox = try FileOutbox(directory: directory)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let dayStart = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 15)))
        let dayEnd = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: dayStart))
        let type = "basal_energy"
        let batch = try makeBatch(dayStart: dayStart, dayEnd: dayEnd, windowEnd: dayEnd, value: 5, type: type)
        let order = try outbox.reserveDailyProjectionObservation()
        return (directory, outbox, [batch], order, calendar, dayStart, dayEnd)
    }

    // Enqueue fails before anything is committed: the index written by prepare must not land.
    func testFailedEnqueueLeavesIntervalIndexUnchanged() throws {
        let (directory, outbox, batches, order, calendar, dayStart, dayEnd) = try fixtures()
        defer { try? FileManager.default.removeItem(at: directory) }
        let prepared = try outbox.prepareProjectionRawBatches(
            batches, order: order, receiverBindingID: "synthetic-receiver", typeCode: "basal_energy",
            fallbackStart: dayStart, end: dayEnd, calendar: calendar
        )
        XCTAssertFalse(prepared.indexUpdate.intervals.isEmpty, "precondition: the batch must produce index entries")
        let before = try intervalIndexCount(in: directory)

        XCTAssertThrowsError(try outbox.enqueueSequence(
            [Data("synthetic".utf8)], receiverIdentity: "synthetic-receiver",
            pendingGenerationRetirements: ["synthetic-generation": 0],
            projectionIndexUpdate: prepared.indexUpdate
        ))

        XCTAssertEqual(try intervalIndexCount(in: directory), before)
        let reopened = try FileOutbox(directory: directory)
        XCTAssertEqual(try reopened.pendingItems().count, 0)
    }

    // A successful enqueue commits the index and the payloads together.
    func testSuccessfulEnqueueCommitsIntervalIndexWithPayloads() throws {
        let (directory, outbox, batches, order, calendar, dayStart, dayEnd) = try fixtures()
        defer { try? FileManager.default.removeItem(at: directory) }
        let prepared = try outbox.prepareProjectionRawBatches(
            batches, order: order, receiverBindingID: "synthetic-receiver", typeCode: "basal_energy",
            fallbackStart: dayStart, end: dayEnd, calendar: calendar
        )
        let items = try outbox.enqueueSequence(
            [Data("synthetic".utf8)], receiverIdentity: "synthetic-receiver",
            projectionIndexUpdate: prepared.indexUpdate
        )
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(try intervalIndexCount(in: directory), prepared.indexUpdate.intervals.count)
    }

    // Two batches go through one enqueue, so a failure part-way cannot leave the index
    // claiming days whose payloads were not queued.
    func testMultiBatchEnqueueFailurePartwayLeavesIntervalIndexUnchanged() throws {
        let (directory, outbox, _, order, calendar, dayStart, dayEnd) = try fixtures()
        defer { try? FileManager.default.removeItem(at: directory) }
        let type = "basal_energy"
        let nextEnd = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: dayEnd))
        let first = try makeBatch(dayStart: dayStart, dayEnd: dayEnd, windowEnd: dayEnd, value: 5, type: type)
        let second = try makeBatch(dayStart: dayEnd, dayEnd: nextEnd, windowEnd: nextEnd, value: 6, type: type)
        let prepared = try outbox.prepareProjectionRawBatches(
            [first, second], order: order, receiverBindingID: "synthetic-receiver", typeCode: type,
            fallbackStart: dayStart, end: nextEnd, calendar: calendar
        )
        let before = try intervalIndexCount(in: directory)

        XCTAssertThrowsError(try outbox.enqueueSequence(
            [Data("first".utf8), Data("second".utf8)], receiverIdentity: "synthetic-receiver",
            pendingGenerationRetirements: ["synthetic-generation": 0],
            projectionIndexUpdate: prepared.indexUpdate
        ))

        XCTAssertEqual(try intervalIndexCount(in: directory), before)
        XCTAssertEqual(try FileOutbox(directory: directory).pendingItems().count, 0)
    }
}
