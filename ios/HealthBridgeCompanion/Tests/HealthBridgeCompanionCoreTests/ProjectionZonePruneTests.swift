import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

// Producer calendar zones are pruned only when no live payload can still acknowledge them.
// Each case below asserts the zone survives whenever something could still use it.
final class ProjectionZonePruneTests: XCTestCase {
    private let receiver = "synthetic-receiver"
    private let type = "steps"

    private func makeDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func utcCalendar() throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        return calendar
    }

    /// Enqueues one daily-projection payload and records its producer zone. Returns the item and its sequence.
    private func enqueueProjectionItem(
        _ outbox: FileOutbox, calendar: Calendar
    ) throws -> (item: FileOutboxItem, sequence: UInt64) {
        let dayStart = Date(timeIntervalSince1970: 0)
        let dayEnd = Date(timeIntervalSince1970: 86_400)
        let aggregate = HealthKitDailyActivityAggregate(
            typeCode: type, dayStart: dayStart, dayEnd: dayEnd, value: 1, isComplete: true,
            timeZoneIdentifier: "UTC"
        )
        let base = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: [aggregate], typeCodes: [type], windowStart: dayStart,
            windowEnd: dayEnd, generatedAt: dayEnd
        ))
        let order = try outbox.reserveDailyProjectionObservation()
        try outbox.noteProjectionStatisticsWindow(
            batch: base, order: order, receiverBindingID: receiver,
            typeCodes: [type], start: dayStart, end: dayEnd, calendar: calendar
        )
        let observed = try DailyProjectionObservation(
            order: order, typeCode: type, statisticsWindow: base.exportWindow
        ).appending(to: base)
        let item = try XCTUnwrap(outbox.enqueueSequence(
            [try JSONEncoder().encode(observed)], receiverIdentity: receiver, pendingGenerationRetirements: [:]
        ).first)
        return (item, order.sequence)
    }

    /// An unrelated upload with no projection zone, used only to trigger a prune.
    private func uploadUnrelatedItem(_ outbox: FileOutbox) throws {
        let item = try XCTUnwrap(outbox.enqueueSequence(
            [Data("synthetic-unrelated".utf8)], receiverIdentity: receiver, pendingGenerationRetirements: [:]
        ).first)
        try outbox.markUploaded(item)
    }

    /// Zone sequences stored in the manifest. Codable encodes the dictionary as an array of
    /// alternating keys and values, or as an object when keys are strings.
    private func storedZoneSequences(_ directory: URL) throws -> [UInt64] {
        let data = try Data(contentsOf: directory.appendingPathComponent(".fifo-sequence"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        guard let zones = object["projectionCalendarZones"] else { return [] }
        if let keyed = zones as? [String: Any] {
            return keyed.keys.compactMap { UInt64($0) }.sorted()
        }
        let pairs = try XCTUnwrap(zones as? [Any])
        return stride(from: 0, to: pairs.count, by: 2).compactMap { (pairs[$0] as? NSNumber)?.uint64Value }.sorted()
    }

    func testZoneKeptWhileQueuedPayloadStillReferencesIt() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let calendar = try utcCalendar()
        let queued = try enqueueProjectionItem(outbox, calendar: calendar)

        try uploadUnrelatedItem(outbox)

        XCTAssertEqual(try storedZoneSequences(directory), [queued.sequence])
        XCTAssertEqual(try outbox.pendingItems().count, 1)
    }

    func testZoneDroppedOnceNothingReferencesIt() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let calendar = try utcCalendar()
        let done = try enqueueProjectionItem(outbox, calendar: calendar)

        try outbox.markUploaded(done.item)

        XCTAssertEqual(try storedZoneSequences(directory), [])
    }

    func testUnreadablePayloadKeepsEveryZone() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let calendar = try utcCalendar()
        let queued = try enqueueProjectionItem(outbox, calendar: calendar)
        // A payload no prune can read could still reference any zone, so pruning must stop.
        try Data("{not json".utf8).write(to: directory.appendingPathComponent("unreadable.json"))

        try uploadUnrelatedItem(outbox)

        XCTAssertEqual(try storedZoneSequences(directory), [queued.sequence])
    }

    func testQuarantinedPayloadKeepsItsZone() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let calendar = try utcCalendar()
        let quarantined = try enqueueProjectionItem(outbox, calendar: calendar)
        _ = try XCTUnwrap(outbox.quarantineItemReturningCheckpoint(
            id: quarantined.item.id, reason: .invalidPayload, statusCode: 422
        ))

        try uploadUnrelatedItem(outbox)

        XCTAssertEqual(try storedZoneSequences(directory), [quarantined.sequence])
    }

    func testRestartPartwayKeepsZoneUntilPayloadIsGone() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let calendar = try utcCalendar()
        let queued = try enqueueProjectionItem(outbox, calendar: calendar)
        try uploadUnrelatedItem(outbox)

        // Simulate a relaunch before the queued item is acknowledged.
        let relaunched = try FileOutbox(directory: directory)
        try uploadUnrelatedItem(relaunched)

        XCTAssertEqual(try storedZoneSequences(directory), [queued.sequence])
        XCTAssertEqual(try relaunched.pendingItems().count, 1)

        // After the payload is acknowledged on the relaunched outbox, the zone is released.
        try relaunched.markUploaded(queued.item)
        XCTAssertEqual(try storedZoneSequences(directory), [])
    }
    func testPendingEnqueueJournalKeepsEveryZoneAcrossRestart() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let calendar = try utcCalendar()
        let earlier = try enqueueProjectionItem(outbox, calendar: calendar)

        // Crash after the enqueue journal is durable but before commit: the second window's
        // zone is stored, and its journal stays pending on disk.
        outbox.enqueueBoundaryHook = { boundary in
            if boundary == .journalPersisted { throw SyntheticCrash.afterJournal }
        }
        let dayStart = Date(timeIntervalSince1970: 0)
        let dayEnd = Date(timeIntervalSince1970: 86_400)
        let aggregate = HealthKitDailyActivityAggregate(
            typeCode: type, dayStart: dayStart, dayEnd: dayEnd, value: 2, isComplete: true,
            timeZoneIdentifier: "UTC"
        )
        let base = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: [aggregate], typeCodes: [type], windowStart: dayStart,
            windowEnd: dayEnd, generatedAt: dayEnd
        ))
        let order = try outbox.reserveDailyProjectionObservation()
        try outbox.noteProjectionStatisticsWindow(
            batch: base, order: order, receiverBindingID: receiver,
            typeCodes: [type], start: dayStart, end: dayEnd, calendar: calendar
        )
        let observed = try DailyProjectionObservation(
            order: order, typeCode: type, statisticsWindow: base.exportWindow
        ).appending(to: base)
        XCTAssertThrowsError(try outbox.enqueueSequence(
            [try JSONEncoder().encode(observed)], receiverIdentity: receiver, pendingGenerationRetirements: [:]
        ))
        outbox.enqueueBoundaryHook = { _ in }

        // markUploaded reconciles first: recoverEnqueueTransactionsIfNeeded finishes the crashed
        // enqueue because its staged payload exists. Its zone is live, and the uploaded item's
        // zone is released. The pending-journal guard is a backstop here, not reachable via markUploaded.
        try outbox.markUploaded(earlier.item)
        XCTAssertEqual(try storedZoneSequences(directory), [order.sequence])

        // Restart: the journal is recovered, and the pending zone stays while its payload is live.
        let relaunched = try FileOutbox(directory: directory)
        XCTAssertTrue(try storedZoneSequences(directory).contains(order.sequence))
        XCTAssertFalse(try relaunched.pendingItems().isEmpty)
    }

    func testZoneSurvivesPruneInGapBetweenRecordingAndEnqueue() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory)
        let calendar = try utcCalendar()
        let dayStart = Date(timeIntervalSince1970: 0)
        let dayEnd = Date(timeIntervalSince1970: 86_400)
        let aggregate = HealthKitDailyActivityAggregate(
            typeCode: type, dayStart: dayStart, dayEnd: dayEnd, value: 1, isComplete: true,
            timeZoneIdentifier: "UTC"
        )
        let base = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: [aggregate], typeCodes: [type], windowStart: dayStart,
            windowEnd: dayEnd, generatedAt: dayEnd
        ))
        let order = try outbox.reserveDailyProjectionObservation()
        try outbox.noteProjectionStatisticsWindow(
            batch: base, order: order, receiverBindingID: receiver,
            typeCodes: [type], start: dayStart, end: dayEnd, calendar: calendar
        )

        // Another upload retires inside the gap, before the reserved payload is enqueued.
        try uploadUnrelatedItem(outbox)
        XCTAssertEqual(try storedZoneSequences(directory), [order.sequence])

        let observed = try DailyProjectionObservation(
            order: order, typeCode: type, statisticsWindow: base.exportWindow
        ).appending(to: base)
        _ = try XCTUnwrap(outbox.enqueueSequence(
            [try JSONEncoder().encode(observed)], receiverIdentity: receiver, pendingGenerationRetirements: [:]
        ).first)
        XCTAssertEqual(try storedZoneSequences(directory), [order.sequence])
    }
}

private enum SyntheticCrash: Error {
    case afterJournal
}
