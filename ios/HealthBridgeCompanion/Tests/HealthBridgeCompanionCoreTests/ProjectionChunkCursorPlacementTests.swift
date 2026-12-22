import XCTest
@testable import HealthBridgeCompanionCore

final class ProjectionChunkCursorPlacementTests: XCTestCase {
    private let ordinaryKind = "foreground_quantity_sync:heart_rate"

    private func date(_ value: String) throws -> Date {
        try XCTUnwrap(HealthBridgeUTCFormatter.date(from: value))
    }

    private func sampleBatches(count: Int, maxPerBatch: Int) throws -> [HealthBridgeBatchV1] {
        let samples: [HealthKitQuantitySampleSummary] = try (0..<count).map { index in
            HealthKitQuantitySampleSummary(
                uuid: try XCTUnwrap(UUID(uuidString: "BBBBBBBB-1111-2222-3333-44445555666\(index)")),
                typeCode: "heart_rate",
                start: try date("2026-06-15T07:0\(index):00Z"),
                end: try date("2026-06-15T07:0\(index):05Z"),
                value: Double(60 + index)
            )
        }
        return GenericQuantitySyncBatchFactory.makeQuantityBatches(
            samples: samples,
            selectedTypeCodes: ["heart_rate"],
            windowStart: try date("2026-06-15T00:00:00Z"),
            windowEnd: try date("2026-06-16T00:00:00Z"),
            generatedAt: try date("2026-06-16T00:01:00Z"),
            maxSamplesPerBatch: maxPerBatch
        )
    }

    private func observation() -> DailyProjectionObservation {
        DailyProjectionObservation(
            order: DailyProjectionObservationOrder(namespace: "test-namespace", sequence: 1),
            typeCode: "heart_rate",
            rawIntervals: []
        )
    }

    func testSingleChunkCarriesOrdinaryAndObservationCursors() throws {
        let batches = try sampleBatches(count: 2, maxPerBatch: 10)
        let chunk = try XCTUnwrap(batches.first)
        let appended = try observation().appending(to: chunk, carriesOrdinaryCursors: true)

        XCTAssertTrue(appended.sync.cursors.contains { $0.cursorKind == ordinaryKind })
        XCTAssertTrue(appended.sync.cursors.contains {
            $0.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix)
        })
    }

    func testSeveralChunksCarryOrdinaryCursorOnlyOnTheLastChunk() throws {
        let batches = try sampleBatches(count: 5, maxPerBatch: 2)
        XCTAssertEqual(batches.count, 3)

        let appended = try batches.enumerated().map { index, batch in
            try observation().appending(to: batch, carriesOrdinaryCursors: index == batches.count - 1)
        }

        for chunk in appended.dropLast() {
            XCTAssertFalse(chunk.sync.cursors.contains { $0.cursorKind == ordinaryKind })
            XCTAssertTrue(chunk.sync.cursors.contains {
                $0.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix)
            })
        }
        let last = try XCTUnwrap(appended.last)
        XCTAssertTrue(last.sync.cursors.contains { $0.cursorKind == ordinaryKind })
        XCTAssertTrue(last.sync.cursors.contains {
            $0.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix)
        })
    }
}
