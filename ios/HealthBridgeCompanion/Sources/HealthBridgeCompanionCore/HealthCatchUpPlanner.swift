import Foundation

/// One bounded read the app should make to fill older history for a type.
/// The window is half-open: [start, end).
public struct HealthCatchUpChunk: Equatable, Sendable {
    public let typeCode: String
    public let start: Date
    public let end: Date

    public init(typeCode: String, start: Date, end: Date) {
        self.typeCode = typeCode
        self.start = start
        self.end = end
    }
}

/// Pure planner for filling older history after a reinstall, lost pairing or outage.
/// It does no I/O. The caller reads each chunk, and marks coverage only after the
/// outbox has accepted that chunk's batch (see `HealthCatchUpProgress`).
///
/// Rules:
/// - Only the range older than what is already covered is planned. Coverage never
///   overlaps a planned window.
/// - Each type's windows are newest first, so the nearest gap fills before older
///   history. Each window is at most `maxDaysPerChunk` days.
/// - The total chunks per run is capped by `maxChunksPerRun`, so one run is bounded.
/// - Depth `lastDays(n)` limits the lower bound; `allAvailable` has no lower bound in
///   the planner, so the caller must bound it with a real floor (passed as `floor`).
public enum HealthCatchUpPlanner {
    public static func plan(
        typeCodes: [String],
        historyDepth: HealthHistoryDepth,
        coveredFrom: [String: Date],
        now: Date,
        floor: Date,
        maxDaysPerChunk: Int = 7,
        maxChunksPerRun: Int = 20,
        calendar: Calendar = HealthCatchUpPlanner.utcCalendar()
    ) -> [HealthCatchUpChunk] {
        guard maxDaysPerChunk > 0, maxChunksPerRun > 0 else { return [] }
        let depthFloor = historyDepth.lowerBoundDate(now: now, calendar: calendar)
        let lowerBound = [depthFloor, floor].compactMap { $0 }.max() ?? floor

        var chunks: [HealthCatchUpChunk] = []
        for typeCode in Set(typeCodes).sorted() {
            // Everything before `covered` is still missing. With no coverage yet, the
            // whole range is missing, so start from `now`.
            var cursor = coveredFrom[typeCode] ?? now
            while cursor > lowerBound, chunks.count < maxChunksPerRun {
                let start = max(
                    lowerBound,
                    calendar.date(byAdding: .day, value: -maxDaysPerChunk, to: cursor)
                        ?? cursor.addingTimeInterval(-TimeInterval(maxDaysPerChunk) * 86_400)
                )
                chunks.append(HealthCatchUpChunk(typeCode: typeCode, start: start, end: cursor))
                cursor = start
            }
            if chunks.count >= maxChunksPerRun { break }
        }
        return chunks
    }

    /// Calendar for planner arithmetic: UTC, so chunk edges do not shift with the
    /// phone's time zone.
    public static func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }
}

/// Coverage per type: the earliest instant already read and accepted. It only moves
/// backwards, and only when the caller has accepted the chunk.
public struct HealthCatchUpProgress: Codable, Equatable, Sendable {
    public private(set) var coveredFrom: [String: Date]

    public init(coveredFrom: [String: Date] = [:]) {
        self.coveredFrom = coveredFrom
    }

    /// Records that `chunk` was accepted. A value newer than the current coverage is
    /// refused, so the cursor never moves forward, and a repeat is a no-op.
    @discardableResult
    public mutating func markAccepted(_ chunk: HealthCatchUpChunk) -> Bool {
        if let current = coveredFrom[chunk.typeCode], chunk.start >= current {
            return false
        }
        coveredFrom[chunk.typeCode] = chunk.start
        return true
    }
}
