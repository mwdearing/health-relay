import XCTest
@testable import HealthBridgeCompanionCore

final class HealthCatchUpCoverageTests: XCTestCase {
    private let calendar = HealthCatchUpPlanner.utcCalendar()

    private func day(_ iso: String) -> Date {
        HealthCatchUpCoverage.decode(iso + "T00:00:00Z")!
    }

    func testCursorKindUsesCatchupPrefix() {
        XCTAssertEqual(HealthCatchUpCoverage.cursorKind(for: "heart_rate"), "catchup.heart_rate")
    }

    func testEncodeDecodeRoundTrip() {
        let date = day("2026-12-16")
        XCTAssertEqual(HealthCatchUpCoverage.decode(HealthCatchUpCoverage.encode(date)), date)
    }

    func testDecodeRejectsMissingAndGarbageValues() {
        XCTAssertNil(HealthCatchUpCoverage.decode(nil))
        XCTAssertNil(HealthCatchUpCoverage.decode("not a date"))
    }

    func testCoveredFromReadsOnlyStoredTypes() throws {
        let coverage = try HealthCatchUpCoverage.coveredFrom(
            typeCodes: ["heart_rate", "steps"],
            cursorValue: { kind in
                kind == "catchup.heart_rate" ? HealthCatchUpCoverage.encode(self.day("2026-12-16")) : nil
            }
        )
        XCTAssertEqual(coverage, ["heart_rate": day("2026-12-16")])
    }

    func testNextChunkStartsBelowStoredCoverage() {
        let chunks = HealthCatchUpCoverage.nextChunks(
            typeCodes: ["heart_rate"],
            historyDepth: .allAvailable,
            coveredFrom: ["heart_rate": day("2026-12-16")],
            now: day("2026-12-23"),
            calendar: calendar
        )
        XCTAssertEqual(chunks.map(\.end), [day("2026-12-16")])
        XCTAssertEqual(chunks.map(\.start), [day("2026-12-09")])
    }

    func testNoStoredCoverageStartsFromNow() {
        let chunks = HealthCatchUpCoverage.nextChunks(
            typeCodes: ["heart_rate"],
            historyDepth: .allAvailable,
            coveredFrom: [:],
            now: day("2026-12-23"),
            calendar: calendar
        )
        XCTAssertEqual(chunks.first?.end, day("2026-12-23"))
    }

    func testFloorIsBoundedByLookback() {
        let now = day("2026-12-23")
        XCTAssertEqual(
            HealthCatchUpCoverage.lookbackFloor(now: now, calendar: calendar),
            day("2024-12-23")
        )
    }

    func testStepsAndDailyActivityTypesAreNeverPlanned() {
        let chunks = HealthCatchUpCoverage.nextChunks(
            typeCodes: ["steps", "energy", "distance_walking_running"],
            historyDepth: .allAvailable,
            coveredFrom: [:],
            now: day("2026-12-23"),
            calendar: calendar
        )
        XCTAssertTrue(chunks.isEmpty)
        let groups = HealthCatchUpCoverage.windowGroups(
            typeCodes: ["steps", "energy", "heart_rate"]
        )
        XCTAssertEqual(groups.flatMap(\.typeCodes), ["heart_rate"])
    }

    func testSkippedTypesAreNeverReadFromTheCursorStore() throws {
        var requestedKinds: [String] = []
        _ = try HealthCatchUpCoverage.coveredFrom(
            typeCodes: ["steps", "energy", "heart_rate"],
            cursorValue: { kind in
                requestedKinds.append(kind)
                return nil
            }
        )
        XCTAssertEqual(requestedKinds, ["catchup.heart_rate"])
    }

    func testClearedValueDecodesToNoCoverage() {
        XCTAssertNil(HealthCatchUpCoverage.decode(HealthCatchUpCoverage.clearedValue))
    }

    func testWindowGroupsUseOneDayForHighVolumeTypes() {
        let highVolume = GenericQuantityCoveragePolicy.highVolumeTypeCodes.sorted()
        guard let first = highVolume.first else {
            XCTFail("expected at least one high-volume type")
            return
        }
        let groups = HealthCatchUpCoverage.windowGroups(typeCodes: [first, "not_a_real_type"])
        XCTAssertEqual(groups.first?.maxDaysPerChunk, 1)
        XCTAssertEqual(groups.first?.typeCodes, [first])
        XCTAssertEqual(groups.last?.maxDaysPerChunk, 7)
        XCTAssertEqual(groups.last?.typeCodes, ["not_a_real_type"])
    }

    func testCheckpointCarriesCatchupKindAndChunkStart() {
        let chunk = HealthCatchUpChunk(
            typeCode: "steps", start: day("2026-12-09"), end: day("2026-12-16")
        )
        let checkpoint = HealthCatchUpCoverage.checkpoint(
            for: chunk, receiverIdentity: "receiver-a", sourceKey: "apple_health.phone.x"
        )
        XCTAssertEqual(checkpoint.cursorKind, "catchup.steps")
        XCTAssertEqual(checkpoint.cursorValue, HealthCatchUpCoverage.encode(day("2026-12-09")))
        XCTAssertEqual(checkpoint.receiverIdentity, "receiver-a")
        XCTAssertNil(checkpoint.coreLaneUploadProof)
    }
}
