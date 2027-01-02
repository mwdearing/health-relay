import Foundation

/// Coverage for missed-days catch-up, kept in the sync cursor store.
///
/// Each type has one cursor kind, `catchup.<typeCode>`. Its value is the earliest instant
/// the receiver has accepted. The value is saved as a checkpoint on the queued item, so it
/// moves only when the outbox sees the receiver accept that batch, and a restart between
/// queueing and acceptance keeps the link. Nothing else stores coverage.
public enum HealthCatchUpCoverage {
    /// How far back catch-up looks. `allAvailable` has no bound in the planner, so this is
    /// the floor. It is a product choice; change it here only.
    public static let lookbackYears = 2

    /// Stored value that means "no coverage". `decode` returns nil for it, so the planner
    /// starts again from now.
    public static let clearedValue = ""

    public static func cursorKind(for typeCode: String) -> String {
        "catchup.\(typeCode)"
    }

    /// Types whose days are projected by a separate observation path on main: steps, and the
    /// daily activity aggregates. Catch-up skips them until that path is routed, so they are
    /// never planned and no coverage is recorded for them. Otherwise a later follow-up would
    /// treat those days as already done.
    public static let projectionPathTypeCodes: Set<String> = Set(["steps"])
        .union(HealthBridgeBackgroundSync.dailyActivityTypeCodes)

    /// The types catch-up may plan. Everything else is dropped before any cursor is read.
    public static func catchUpTypeCodes(_ typeCodes: [String]) -> [String] {
        typeCodes.filter { !projectionPathTypeCodes.contains($0) }
    }

    /// Types split by window size, matching the normal foreground sync: high-volume types use
    /// 1-day windows, everything else 7-day windows.
    public static func windowGroups(
        typeCodes: [String]
    ) -> [(typeCodes: [String], maxDaysPerChunk: Int)] {
        let typeCodes = catchUpTypeCodes(typeCodes)
        let highVolume = typeCodes.filter {
            GenericQuantityCoveragePolicy.highVolumeTypeCodes.contains($0)
        }
        let standard = typeCodes.filter {
            !GenericQuantityCoveragePolicy.highVolumeTypeCodes.contains($0)
        }
        return [
            (highVolume, GenericQuantityCoveragePolicy.highVolumeMaximumForegroundWindowDays),
            (standard, 7),
        ].filter { !$0.0.isEmpty }
    }

    public static func encode(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    public static func decode(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    public static func lookbackFloor(now: Date, calendar: Calendar = HealthCatchUpPlanner.utcCalendar()) -> Date {
        calendar.date(byAdding: .year, value: -lookbackYears, to: now)
            ?? now.addingTimeInterval(-TimeInterval(lookbackYears) * 365 * 86_400)
    }

    /// Coverage per type, read back from the cursor store. `cursorValue` looks up one cursor kind.
    public static func coveredFrom(
        typeCodes: [String],
        cursorValue: (String) throws -> String?
    ) rethrows -> [String: Date] {
        var coverage: [String: Date] = [:]
        for typeCode in catchUpTypeCodes(typeCodes) {
            let raw = try cursorValue(cursorKind(for: typeCode))
            if let date = decode(raw) {
                coverage[typeCode] = date
            }
        }
        return coverage
    }

    public static func nextChunks(
        typeCodes: [String],
        historyDepth: HealthHistoryDepth,
        coveredFrom: [String: Date],
        now: Date,
        maxDaysPerChunk: Int = 7,
        maxChunksPerRun: Int = 1,
        calendar: Calendar = HealthCatchUpPlanner.utcCalendar()
    ) -> [HealthCatchUpChunk] {
        HealthCatchUpPlanner.plan(
            typeCodes: catchUpTypeCodes(typeCodes),
            historyDepth: historyDepth,
            coveredFrom: coveredFrom,
            now: now,
            floor: historyDepth == .allAvailable ? lookbackFloor(now: now, calendar: calendar) : .distantPast,
            maxDaysPerChunk: maxDaysPerChunk,
            maxChunksPerRun: maxChunksPerRun,
            calendar: calendar
        )
    }

    /// Set once a window of the type has queued at least one record. Only then is an empty
    /// window a real gap. Until then, a type that never returns records may just be unauthorized.
    public static let seenValue = "1"

    public static func seenCursorKind(for typeCode: String) -> String {
        "catchup.seen.\(typeCode)"
    }

    /// The earliest time a type whose full pass found nothing may be read again.
    public static func retryCursorKind(for typeCode: String) -> String {
        "catchup.retry.\(typeCode)"
    }

    /// How long a pass that found no records waits before it starts again.
    public static let emptyPassRetryInterval: TimeInterval = 86_400

    public enum PassOutcome: Equatable, Sendable {
        /// The planner still has windows to read for this type.
        case inProgress
        /// The whole pass is done and the type has records, so its gaps are real. Keep coverage.
        case completedWithRecords
        /// The whole pass is done and no record was ever found. Forget coverage, and read again after `retryAfter`.
        case completedEmpty(retryAfter: Date)
    }

    public static func passOutcome(
        typeCode: String,
        coveredFrom: [String: Date],
        sawRecords: Bool,
        historyDepth: HealthHistoryDepth,
        now: Date,
        calendar: Calendar = HealthCatchUpPlanner.utcCalendar()
    ) -> PassOutcome {
        let remaining = nextChunks(
            typeCodes: [typeCode],
            historyDepth: historyDepth,
            coveredFrom: coveredFrom,
            now: now,
            maxChunksPerRun: 1,
            calendar: calendar
        )
        guard remaining.isEmpty else { return .inProgress }
        if sawRecords { return .completedWithRecords }
        return .completedEmpty(retryAfter: now.addingTimeInterval(emptyPassRetryInterval))
    }

    /// Retry times per type, read back from the cursor store.
    public static func retryDates(
        typeCodes: [String],
        cursorValue: (String) throws -> String?
    ) rethrows -> [String: Date] {
        var dates: [String: Date] = [:]
        for typeCode in catchUpTypeCodes(typeCodes) {
            if let date = decode(try cursorValue(retryCursorKind(for: typeCode))) {
                dates[typeCode] = date
            }
        }
        return dates
    }

    /// The types whose retry time has passed, or that have none.
    public static func dueTypeCodes(
        _ typeCodes: [String],
        retryAfter: [String: Date],
        now: Date
    ) -> [String] {
        catchUpTypeCodes(typeCodes).filter { retryAfter[$0].map { $0 <= now } ?? true }
    }

    /// The checkpoint saved with a chunk's queued batch. Accepting the batch sets coverage
    /// to the chunk's start.
    public static func checkpoint(
        for chunk: HealthCatchUpChunk,
        receiverIdentity: String,
        sourceKey: String
    ) -> FileOutboxCursorCheckpoint {
        FileOutboxCursorCheckpoint(
            receiverIdentity: receiverIdentity,
            sourceKey: sourceKey,
            cursorKind: cursorKind(for: chunk.typeCode),
            cursorValue: encode(chunk.start)
        )
    }
}
