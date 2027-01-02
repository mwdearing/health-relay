import XCTest
@testable import HealthBridgeCompanionCore

final class HealthCatchUpPlannerTests: XCTestCase {
    private let calendar = HealthCatchUpPlanner.utcCalendar()

    private func day(_ iso: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: iso + "T00:00:00Z")!
    }

    func testNoCoverageFillsBackwardFromNowInWindows() {
        let now = day("2026-12-23")
        let floor = day("2026-12-01")
        let chunks = HealthCatchUpPlanner.plan(
            typeCodes: ["heart_rate"],
            historyDepth: .allAvailable,
            coveredFrom: [:],
            now: now,
            floor: floor,
            maxDaysPerChunk: 7,
            maxChunksPerRun: 20,
            calendar: calendar
        )
        // Newest first, 7-day windows down to the floor: 12-23 to 12-16, 12-16 to 12-09,
        // 12-09 to 12-02, then the last window clipped at the floor (12-02 to 12-01 is empty, so 12-02 to 12-01 is dropped by the floor check).
        XCTAssertEqual(chunks.map(\.end), [day("2026-12-23"), day("2026-12-16"), day("2026-12-09"), day("2026-12-02")])
        XCTAssertEqual(chunks.map(\.start), [day("2026-12-16"), day("2026-12-09"), day("2026-12-02"), day("2026-12-01")])
        XCTAssertTrue(chunks.allSatisfy { $0.typeCode == "heart_rate" })
    }

    func testCoveredRangeIsNeverPlannedAgain() {
        let chunks = HealthCatchUpPlanner.plan(
            typeCodes: ["steps"],
            historyDepth: .allAvailable,
            coveredFrom: ["steps": day("2026-12-09")],
            now: day("2026-12-23"),
            floor: day("2026-12-01"),
            maxDaysPerChunk: 7,
            maxChunksPerRun: 20,
            calendar: calendar
        )
        XCTAssertFalse(chunks.isEmpty)
        XCTAssertTrue(chunks.allSatisfy { $0.end <= day("2026-12-09") })
        XCTAssertEqual(chunks.last?.start, day("2026-12-01"))
    }

    func testRunIsCappedByChunkCount() {
        let chunks = HealthCatchUpPlanner.plan(
            typeCodes: ["heart_rate", "steps"],
            historyDepth: .allAvailable,
            coveredFrom: [:],
            now: day("2026-12-23"),
            floor: day("2026-01-01"),
            maxDaysPerChunk: 7,
            maxChunksPerRun: 5,
            calendar: calendar
        )
        XCTAssertEqual(chunks.count, 5)
    }

    func testLastDaysDepthBoundsTheRange() {
        let now = day("2026-12-23")
        let chunks = HealthCatchUpPlanner.plan(
            typeCodes: ["steps"],
            historyDepth: .lastDays(14),
            coveredFrom: [:],
            now: now,
            floor: day("2000-01-01"),
            maxDaysPerChunk: 7,
            maxChunksPerRun: 50,
            calendar: calendar
        )
        let depthFloor = HealthHistoryDepth.lastDays(14).lowerBoundDate(now: now, calendar: calendar)!
        XCTAssertTrue(chunks.allSatisfy { $0.start >= depthFloor })
    }

    func testEmptyWhenCoverageReachesFloor() {
        let chunks = HealthCatchUpPlanner.plan(
            typeCodes: ["steps"],
            historyDepth: .allAvailable,
            coveredFrom: ["steps": day("2026-12-01")],
            now: day("2026-12-23"),
            floor: day("2026-12-01"),
            maxDaysPerChunk: 7,
            maxChunksPerRun: 20,
            calendar: calendar
        )
        XCTAssertTrue(chunks.isEmpty)
    }

    func testQueuedChunkIsNotCoveredUntilReceiverAccepts() {
        var progress = HealthCatchUpProgress()
        let chunk = HealthCatchUpChunk(typeCode: "steps", start: day("2026-12-09"), end: day("2026-12-16"))
        progress.markQueued(chunk)
        XCTAssertNil(progress.coveredFrom["steps"])
        XCTAssertTrue(progress.receiverAccepted(chunk))
        XCTAssertEqual(progress.coveredFrom["steps"], day("2026-12-09"))
        XCTAssertTrue(progress.queued.isEmpty)
    }

    func testQueueResetKeepsCoverageSoChunksArePlannedAgain() {
        var progress = HealthCatchUpProgress()
        let chunk = HealthCatchUpChunk(typeCode: "steps", start: day("2026-12-09"), end: day("2026-12-16"))
        progress.markQueued(chunk)
        progress.queueWasReset()
        XCTAssertNil(progress.coveredFrom["steps"])
        XCTAssertTrue(progress.queued.isEmpty)
        let replanned = HealthCatchUpPlanner.plan(
            typeCodes: ["steps"],
            historyDepth: .allAvailable,
            coveredFrom: progress.coveredFrom,
            now: day("2026-12-16"),
            floor: day("2026-12-09"),
            maxDaysPerChunk: 7,
            maxChunksPerRun: 20,
            calendar: calendar
        )
        XCTAssertTrue(replanned.contains { $0.start == day("2026-12-09") })
    }

    func testProgressNeverMovesForward() {
        var progress = HealthCatchUpProgress()
        let older = HealthCatchUpChunk(typeCode: "steps", start: day("2026-12-09"), end: day("2026-12-16"))
        let newer = HealthCatchUpChunk(typeCode: "steps", start: day("2026-12-16"), end: day("2026-12-23"))
        XCTAssertTrue(progress.receiverAccepted(older))
        XCTAssertFalse(progress.receiverAccepted(newer))
        XCTAssertEqual(progress.coveredFrom["steps"], day("2026-12-09"))
    }

    func testProgressRepeatAcceptedChunkIsNoOp() {
        var progress = HealthCatchUpProgress()
        let chunk = HealthCatchUpChunk(typeCode: "steps", start: day("2026-12-09"), end: day("2026-12-16"))
        XCTAssertTrue(progress.receiverAccepted(chunk))
        XCTAssertFalse(progress.receiverAccepted(chunk))
    }
}
