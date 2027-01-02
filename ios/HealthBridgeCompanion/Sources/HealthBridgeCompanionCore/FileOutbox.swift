import CryptoKit
import Foundation
#if canImport(Security)
import Security
#endif

public actor AsyncExclusiveAccessGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private var isHeld = false
    private var waiters: [Waiter] = []

    public init() {}

    public func acquire() async throws {
        try Task.checkCancellation()
        if !isHeld {
            isHeld = true
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(Waiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
        if Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    public func release() {
        precondition(isHeld, "Cannot release an exclusive access gate that is not held.")
        guard !waiters.isEmpty else {
            isHeld = false
            return
        }
        let next = waiters.removeFirst()
        next.continuation.resume()
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }
}

@MainActor
public final class PairingRequestEpoch {
    private var value: UInt64 = 0

    public init() {}

    public func capture() -> UInt64 {
        value
    }

    public func invalidate() {
        value &+= 1
    }

    public func isCurrent(_ capturedValue: UInt64) -> Bool {
        capturedValue == value
    }
}

@MainActor
public final class TerminalRequestCoordinator {
    private let gate: AsyncExclusiveAccessGate
    public private(set) var isActive = false

    public init(gate: AsyncExclusiveAccessGate = AsyncExclusiveAccessGate()) {
        self.gate = gate
    }

    public func perform<Result>(
        canStartAfterAcquire: @MainActor () -> Bool = { true },
        operation: @MainActor () async throws -> Result
    ) async throws -> Result {
        guard !isActive else {
            throw CancellationError()
        }
        isActive = true
        do {
            try await gate.acquire()
        } catch {
            isActive = false
            throw error
        }
        guard canStartAfterAcquire() else {
            await gate.release()
            isActive = false
            throw CancellationError()
        }
        let result: Result
        do {
            result = try await operation()
        } catch {
            await gate.release()
            isActive = false
            throw error
        }
        await gate.release()
        isActive = false
        return result
    }
}

public actor AsyncCompletionBarrier<ID: Hashable & Sendable> {
    private struct Waiter {
        var remainingIDs: Set<ID>
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var completedIDs: Set<ID> = []
    private var waiters: [UUID: Waiter] = [:]

    public init() {}

    public func wait(for ids: Set<ID>) async {
        _ = await waitUntilCompleted(for: ids, timeout: nil)
    }

    public func wait(for ids: Set<ID>, timeout: TimeInterval) async -> Bool {
        await waitUntilCompleted(for: ids, timeout: timeout)
    }

    private func waitUntilCompleted(
        for ids: Set<ID>,
        timeout: TimeInterval?
    ) async -> Bool {
        guard !ids.isEmpty else { return true }
        let remainingIDs = ids.subtracting(completedIDs)
        if remainingIDs.isEmpty {
            return true
        }
        if let timeout, timeout <= 0 {
            return false
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters[waiterID] = Waiter(
                    remainingIDs: remainingIDs,
                    continuation: continuation
                )
                if let timeout {
                    let nanoseconds = UInt64(min(timeout, 86_400) * 1_000_000_000)
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: nanoseconds)
                        await self?.expireWaiter(waiterID)
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
    }

    private func expireWaiter(_ waiterID: UUID) {
        guard let waiter = waiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume(returning: false)
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let waiter = waiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume(returning: false)
    }

    func retainedWaiterBookkeepingCountForTesting() -> Int {
        waiters.count
    }

    public func complete(_ id: ID) {
        complete(Set([id]))
    }

    public func complete(_ ids: Set<ID>) {
        guard !ids.isEmpty else { return }
        completedIDs.formUnion(ids)
        var completedContinuations: [CheckedContinuation<Bool, Never>] = []
        for waiterID in Array(waiters.keys) {
            guard var waiter = waiters[waiterID] else { continue }
            waiter.remainingIDs.subtract(ids)
            if waiter.remainingIDs.isEmpty {
                waiters.removeValue(forKey: waiterID)
                completedContinuations.append(waiter.continuation)
            } else {
                waiters[waiterID] = waiter
            }
        }
        completedContinuations.forEach { $0.resume(returning: true) }
    }

    public func retainCompletions(for ids: Set<ID>) {
        completedIDs.formIntersection(ids)
    }

    func retainedCompletionCountForTesting() -> Int {
        completedIDs.count
    }
}

enum PairingOperationCategory: Sendable {
    case bootstrapRecovery
    case userInitiated
}

enum PairingOperationSequencingPolicy {
    static func shouldRunAfterWaiting(
        existing: PairingOperationCategory?,
        requested: PairingOperationCategory,
        matchesPendingBootstrapInvitation: Bool
    ) -> Bool {
        existing == .bootstrapRecovery
            && requested == .userInitiated
            && !matchesPendingBootstrapInvitation
    }
}

public enum ReceiverOutboxIdentityError: LocalizedError, Equatable {
    case missingReceiverIdentity
    case unknownReceiverIdentity
    case oldestItemBelongsToDifferentReceiver
    case receiverTransitionRequiresEmptyOutbox

    public var errorDescription: String? {
        switch self {
        case .missingReceiverIdentity:
            return "A current receiver binding is required before queued uploads can be sent."
        case .unknownReceiverIdentity:
            return "The oldest queued upload has no verifiable receiver origin. It is quarantined on this device and can only be deleted."
        case .oldestItemBelongsToDifferentReceiver:
            return "The oldest queued upload belongs to a different receiver binding. It is quarantined on this device and can only be deleted."
        case .receiverTransitionRequiresEmptyOutbox:
            return "Delete all queued uploads before changing or disconnecting the receiver."
        }
    }
}

public enum FileOutboxClearIntentError: LocalizedError, Equatable {
    case clearInProgress
    case clearIntentRequired

    public var errorDescription: String? {
        switch self {
        case .clearInProgress:
            return "Queued-upload deletion is in progress. New uploads remain blocked."
        case .clearIntentRequired:
            return "A durable queued-upload deletion intent is required before clearing payloads."
        }
    }
}

public struct FileOutboxItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let fileURL: URL
    public let receiverIdentity: String?
    public let mailboxBinding: FileOutboxMailboxBindingV1?
    public let deliveryState: FileOutboxDeliveryStateV1?

    public init(
        id: String,
        fileURL: URL,
        receiverIdentity: String? = nil,
        mailboxBinding: FileOutboxMailboxBindingV1? = nil,
        deliveryState: FileOutboxDeliveryStateV1? = nil
    ) {
        self.id = id
        self.fileURL = fileURL
        self.receiverIdentity = receiverIdentity
        self.mailboxBinding = mailboxBinding
        self.deliveryState = deliveryState
    }
}

/// A receiver response that resending the same bytes can never turn into a success.
///
/// 401, other 403s, 409, 429 and 5xx stay retryable. A permanent rejection of the FIFO head
/// would otherwise block every later upload, so the outbox moves that item aside
/// (`FileOutbox.quarantineItem`) and keeps delivering.
public enum PermanentUploadRejection: String, Codable, Equatable, Sendable {
    /// 413: the body is over the receiver's batch limit.
    case payloadTooLarge = "payload_too_large"
    /// 400 `invalid_json` / `invalid_batch`, or 422 (schema validation failed).
    case invalidPayload = "invalid_payload"
    /// Kept so quarantine records written by earlier builds still decode; `classify` no
    /// longer produces it.
    case sourcePrincipalMismatch = "source_principal_mismatch"

    public static func classify(statusCode: Int, errorCode: String?) -> PermanentUploadRejection? {
        switch statusCode {
        case 413:
            return .payloadTooLarge
        case 422:
            return .invalidPayload
        case 400 where errorCode == "invalid_json" || errorCode == "invalid_batch":
            return .invalidPayload
        // 403 `source_principal_mismatch` is deliberately not classified: it can come from
        // a wrong or stale connection, and the same bytes would be accepted once the
        // connection is fixed, so the item stays queued (retained) instead of moved aside.
        default:
            return nil
        }
    }

    /// The `error` string of a receiver JSON error body, if there is one.
    public static func errorCode(fromResponseBody body: Data?) -> String? {
        guard let body,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return nil
        }
        return object["error"] as? String
    }

    /// Short, value-free description for the status card and activity log.
    public var userDescription: String {
        switch self {
        case .payloadTooLarge:
            return "the server said the upload was too large"
        case .invalidPayload:
            return "the server said the upload was not valid"
        case .sourcePrincipalMismatch:
            return "the server said the upload came from a different source"
        }
    }
}

/// Local record of an upload the receiver permanently rejected and the outbox moved aside.
/// Holds no Health values: the payload itself stays in the outbox's quarantine folder until
/// the user discards it.
public struct FileOutboxQuarantineRecord: Codable, Equatable, Identifiable, Sendable {
    public let itemID: String
    public let reason: PermanentUploadRejection
    public let statusCode: Int
    public let quarantinedAt: Date
    public let byteCount: Int
    /// Receiver the window was bound to. Optional so records written before it existed still
    /// decode; a record without it is never requeued.
    public let receiverIdentity: String?

    public var id: String { itemID }

    public init(
        itemID: String,
        reason: PermanentUploadRejection,
        statusCode: Int,
        quarantinedAt: Date,
        byteCount: Int,
        receiverIdentity: String? = nil
    ) {
        self.itemID = itemID
        self.reason = reason
        self.statusCode = statusCode
        self.quarantinedAt = quarantinedAt
        self.byteCount = byteCount
        self.receiverIdentity = receiverIdentity
    }
}

public struct FileOutboxMailboxBindingV1: Codable, Equatable, Sendable {
    public let payloadSHA256: String
    public let envelopeSHA256: String
    public let envelopeFilename: String

    public init(
        payloadSHA256: String,
        envelopeSHA256: String,
        envelopeFilename: String
    ) {
        self.payloadSHA256 = payloadSHA256
        self.envelopeSHA256 = envelopeSHA256
        self.envelopeFilename = envelopeFilename
    }
}

public enum FileOutboxMailboxError: Error, Equatable, Sendable {
    case itemNotFound
    case invalidDigest
    case payloadDigestMismatch
    case finalizationConflict
    case invalidFinalizationIntent
    case mailboxArtifactsRequireHold
    case legacyReaderCannotOpen
    case invalidDeliveryState
    case deliveryOwnershipMismatch
    case deliveryTransitionConflict
}

public enum FileOutboxDowngradeHoldReason: String, Codable, Equatable, Sendable {
    case v4Manifest
    case finalizationIntent
    case envelopeArtifact
}

public enum FileOutboxDowngradeReadiness: Equatable, Sendable {
    case ready
    case hold(FileOutboxDowngradeHoldReason)
}

enum FileOutboxEnvelopeFinalizationBoundary: CaseIterable, Equatable {
    case intentPersisted
    case stagedEnvelopePersisted
    case envelopeFinalized
    case manifestBound
}

/// Internal crash-point seam for enqueue. Production uses the no-op default.
enum FileOutboxEnqueueBoundary: Equatable {
    /// The enqueue journal is durable on disk, but nothing has been committed yet.
    case journalPersisted
}

enum FileOutboxCommittedFinalizationBoundary: CaseIterable, Equatable {
    case statePersisted
    case payloadRetired
    case envelopeRetired
}

public enum FileOutboxCoreLaneUploadProof: String, Codable, Equatable, Sendable {
    case steps
    case workouts
}

/// Result of quarantining one item: the stored record and the cursor checkpoint of the
/// enqueue transaction that was dropped with it (nil when that transaction had none).
public struct FileOutboxQuarantineOutcome: Equatable, Sendable {
    public let record: FileOutboxQuarantineRecord
    public let cursorCheckpoint: FileOutboxCursorCheckpoint?

    public init(record: FileOutboxQuarantineRecord, cursorCheckpoint: FileOutboxCursorCheckpoint?) {
        self.record = record
        self.cursorCheckpoint = cursorCheckpoint
    }
}

public struct FileOutboxCursorCheckpoint: Codable, Equatable, Sendable {
    public let receiverIdentity: String
    public let sourceKey: String
    public let cursorKind: String
    public let cursorValue: String
    public let coreLaneUploadProof: FileOutboxCoreLaneUploadProof?

    public init(
        receiverIdentity: String,
        sourceKey: String,
        cursorKind: String,
        cursorValue: String,
        coreLaneUploadProof: FileOutboxCoreLaneUploadProof? = nil
    ) {
        self.receiverIdentity = receiverIdentity
        self.sourceKey = sourceKey
        self.cursorKind = cursorKind
        self.cursorValue = cursorValue
        self.coreLaneUploadProof = coreLaneUploadProof
    }
}

public struct FileOutboxFinalizationRecord: Equatable, Sendable {
    public let itemIDs: [String]
    public let cursorCheckpoint: FileOutboxCursorCheckpoint?
    public let pendingGenerationRetirements: [String: Int]
    public let stepsRawAndDailyCoverage: Bool?
    /// True when a rejected entry was quarantined out of this transaction. The cursor then
    /// moves past the window without an upload proof, since the receiver never accepted it.
    public let hasQuarantinedEntries: Bool
    public let receiverIdentity: String?

    public var eligiblePendingGenerationRetirements: [String: Int] {
        pendingGenerationRetirements.filter {
            $0.key != "steps" || stepsRawAndDailyCoverage == true
        }
    }

    public init(
        itemIDs: [String] = [],
        cursorCheckpoint: FileOutboxCursorCheckpoint?,
        pendingGenerationRetirements: [String: Int],
        stepsRawAndDailyCoverage: Bool? = nil,
        hasQuarantinedEntries: Bool = false,
        receiverIdentity: String? = nil
    ) {
        self.itemIDs = itemIDs
        self.cursorCheckpoint = cursorCheckpoint
        self.pendingGenerationRetirements = pendingGenerationRetirements
        self.stepsRawAndDailyCoverage = stepsRawAndDailyCoverage
        self.hasQuarantinedEntries = hasQuarantinedEntries
        self.receiverIdentity = receiverIdentity
    }
}

public struct DailyProjectionObservationOrder: Codable, Equatable, Sendable {
    public let namespace: String
    public let sequence: UInt64
}

/// A daily projection observation was issued under a namespace that no longer matches the outbox (a clear completed).
public enum DailyProjectionObservationGenerationError: Error, Equatable {
    case stale
}

public enum FileOutboxCursorCheckpointError: Error, Equatable {
    case pendingCommit
    case checkpointMismatch
}

public struct FileOutboxEnqueueResult: Equatable, Sendable {
    public let item: FileOutboxItem
    public let wasInserted: Bool

    public init(item: FileOutboxItem, wasInserted: Bool) {
        self.item = item
        self.wasInserted = wasInserted
    }
}

public enum DurablePayloadEnqueueAccounting {
    public static func durableItemCount(
        initialItemIDs: Set<String>,
        finalItemIDs: Set<String>?,
        successfulEnqueueCount: Int,
        enqueueWasAttempted: Bool
    ) -> Int {
        if let finalItemIDs {
            return finalItemIDs.subtracting(initialItemIDs).count
        }
        return max(successfulEnqueueCount, enqueueWasAttempted ? 1 : 0)
    }
}

public struct DurablePayloadEnqueueFailure: Error, LocalizedError {
    public let durableItemCount: Int
    public let underlyingError: Error

    public init(durableItemCount: Int, underlyingError: Error) {
        self.durableItemCount = durableItemCount
        self.underlyingError = underlyingError
    }

    public var errorDescription: String? {
        underlyingError.localizedDescription
    }
}

public struct FileOutboxFlushSummary: Equatable, Sendable {
    public let attemptedCount: Int
    public let uploadedCount: Int
    public let failedItemIDs: [String]
    public let failedDescriptions: [String]
    public let mailboxDeliveryDiagnosticLine: String
    /// Items moved to quarantine after a permanent rejection, counted at the
    /// quarantine event rather than inferred from the other counters.
    public let quarantinedCount: Int

    public var failedCount: Int { failedItemIDs.count }

    public init(
        attemptedCount: Int,
        uploadedCount: Int,
        failedItemIDs: [String],
        failedDescriptions: [String] = [],
        mailboxDeliveryDiagnosticLine: String = "",
        quarantinedCount: Int = 0
    ) {
        self.quarantinedCount = quarantinedCount
        self.attemptedCount = attemptedCount
        self.uploadedCount = uploadedCount
        self.failedItemIDs = failedItemIDs
        self.failedDescriptions = failedDescriptions
        self.mailboxDeliveryDiagnosticLine = mailboxDeliveryDiagnosticLine
    }
}

public struct FileOutboxFlushError: Error, Equatable, LocalizedError, Sendable {
    public let summary: FileOutboxFlushSummary

    public init(summary: FileOutboxFlushSummary) {
        self.summary = summary
    }

    public var errorDescription: String? {
        var description = "Outbox upload incomplete: attempted \(summary.attemptedCount), uploaded \(summary.uploadedCount), failed \(summary.failedCount)."
        if let firstFailure = summary.failedDescriptions.first, !firstFailure.isEmpty {
            description += " First failure: \(firstFailure)"
        }
        return description
    }
}

public struct FileOutboxDestructiveRecoveryResult {
    public let outbox: FileOutbox
    public let removedPayloadCount: Int

    public init(outbox: FileOutbox, removedPayloadCount: Int) {
        self.outbox = outbox
        self.removedPayloadCount = removedPayloadCount
    }
}

public final class FileOutbox {
    struct SequenceEntry: Codable, Equatable {
        let sequence: UInt64
        let id: String
        var receiverIdentity: String?
        var mailboxBinding: FileOutboxMailboxBindingV1?
        var deliveryState: FileOutboxDeliveryStateV1?
    }

    private struct SequenceManifest: Codable, Equatable {
        static let directOnlyVersion = 3
        static let mailboxVersion = 4

        var version: Int
        var nextSequence: UInt64
        var entries: [SequenceEntry]
        var observationNamespace: String? = nil
        var projectionIntervals: [String: ProjectionInterval]? = nil
        var projectionRepairs: [String: [ProjectionRepair]]? = nil
        var projectionHistory: [String: Date]? = nil
        var projectionCompleted: [String: [ProjectionRepair]]? = nil
        /// Producer calendar time zone per observation sequence, kept on the phone only.
        /// Absent entries fall back to Calendar.current.
        var projectionCalendarZones: [UInt64: String]? = nil

        static var empty: SequenceManifest {
            SequenceManifest(version: directOnlyVersion, nextSequence: 1, entries: [])
        }
    }

    private static func projectionCalendar(zoneIdentifier: String?) -> Calendar {
        guard let zoneIdentifier, let zone = TimeZone(identifier: zoneIdentifier) else { return .current }
        var calendar = Calendar.current
        calendar.timeZone = zone
        return calendar
    }

    struct ProjectionInterval: Codable, Equatable {
        let start: Date
        let end: Date
    }

    struct ProjectionRepair: Codable, Equatable {
        let start: Date
        let end: Date
        let sequence: UInt64
    }

    /// Interval index and repairs computed by `prepareProjectionRawBatches`.
    /// They are not persisted there: `enqueueSequence` commits them in the same
    /// transaction as the payloads, so an enqueue that fails leaves them unchanged.
    public struct ProjectionIndexUpdate: Codable, Equatable {
        let intervals: [String: ProjectionInterval]
        let repairs: [String: [ProjectionRepair]]
        /// Digest of the index that prepare read. Commit refuses the update if the stored
        /// index has changed since, so a prepare/enqueue pair cannot overwrite a newer index.
        /// Nil for updates journaled before this field existed: no check is made for them.
        let baseDigest: String?

        init(intervals: [String: ProjectionInterval], repairs: [String: [ProjectionRepair]], baseDigest: String?) {
            self.intervals = intervals
            self.repairs = repairs
            self.baseDigest = baseDigest
        }
    }

    public enum ProjectionIndexError: Error, Equatable {
        case staleIndex
    }

    static func projectionIndexDigest(
        intervals: [String: ProjectionInterval], repairs: [String: [ProjectionRepair]]
    ) throws -> String {
        struct Snapshot: Encodable {
            let intervals: [String: ProjectionInterval]
            let repairs: [String: [ProjectionRepair]]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Snapshot(intervals: intervals, repairs: repairs))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public struct ProjectionRawBatches {
        public let batches: [HealthBridgeBatchV1]
        public let indexUpdate: ProjectionIndexUpdate
    }

    private struct MailboxEnvelopeFinalizationIntent: Codable, Equatable {
        static let currentVersion = 1

        let version: Int
        let itemID: String
        let payloadSHA256: String
        let envelopeSHA256: String
        let stagedFilename: String
        let envelopeFilename: String
    }

    private struct ManifestVersion: Decodable {
        let version: Int
    }

    struct EnqueueTransaction: Codable, Equatable {
        static let currentVersion = 1

        let version: Int
        let entries: [SequenceEntry]
        let cursorCheckpoint: FileOutboxCursorCheckpoint?
        let pendingGenerationRetirements: [String: Int]?
        let stepsRawAndDailyCoverage: Bool?
        let directAcknowledgedItemIDs: [String]?
        let quarantinedItemIDs: [String]?
        let projectionIndexUpdate: ProjectionIndexUpdate?

        init(
            version: Int,
            entries: [SequenceEntry],
            cursorCheckpoint: FileOutboxCursorCheckpoint?,
            pendingGenerationRetirements: [String: Int]? = nil,
            stepsRawAndDailyCoverage: Bool? = nil,
            directAcknowledgedItemIDs: [String]? = nil,
            quarantinedItemIDs: [String]? = nil,
            projectionIndexUpdate: ProjectionIndexUpdate? = nil
        ) {
            self.version = version
            self.entries = entries
            self.cursorCheckpoint = cursorCheckpoint
            self.pendingGenerationRetirements = pendingGenerationRetirements
            self.stepsRawAndDailyCoverage = stepsRawAndDailyCoverage
            self.directAcknowledgedItemIDs = directAcknowledgedItemIDs
            self.quarantinedItemIDs = quarantinedItemIDs
            self.projectionIndexUpdate = projectionIndexUpdate
        }

        var finalizationRecord: FileOutboxFinalizationRecord? {
            let retirements = pendingGenerationRetirements ?? [:]
            guard cursorCheckpoint != nil || !retirements.isEmpty else { return nil }
            return FileOutboxFinalizationRecord(
                itemIDs: entries.map(\.id),
                cursorCheckpoint: cursorCheckpoint,
                pendingGenerationRetirements: retirements,
                stepsRawAndDailyCoverage: stepsRawAndDailyCoverage,
                hasQuarantinedEntries: !(quarantinedItemIDs ?? []).isEmpty,
                receiverIdentity: entries.first?.receiverIdentity
            )
        }

        var directAcknowledgedIDs: Set<String> {
            Set(directAcknowledgedItemIDs ?? [])
        }

        func removingEntry(id itemID: String) -> EnqueueTransaction {
            EnqueueTransaction(
                version: version,
                entries: entries.filter { $0.id != itemID },
                cursorCheckpoint: cursorCheckpoint,
                pendingGenerationRetirements: pendingGenerationRetirements,
                stepsRawAndDailyCoverage: stepsRawAndDailyCoverage,
                directAcknowledgedItemIDs: directAcknowledgedItemIDs,
                quarantinedItemIDs: ((quarantinedItemIDs ?? []) + [itemID]).sorted()
            )
        }

        func recordingDirectAcknowledgment(for itemID: String) -> EnqueueTransaction {
            var acknowledged = directAcknowledgedIDs
            acknowledged.insert(itemID)
            return EnqueueTransaction(
                version: version,
                entries: entries,
                cursorCheckpoint: cursorCheckpoint,
                pendingGenerationRetirements: pendingGenerationRetirements,
                stepsRawAndDailyCoverage: stepsRawAndDailyCoverage,
                directAcknowledgedItemIDs: acknowledged.sorted(),
                quarantinedItemIDs: quarantinedItemIDs
            )
        }
    }

    private struct DeferredRetirementJournal: Codable, Equatable {
        static let currentVersion = 1

        let version: Int
        /// receiverIdentity -> lane -> retirement count
        let lanes: [String: [String: Int]]
    }

    private struct EnqueueTransactionJournal: Codable, Equatable {
        static let currentVersion = 2

        let version: Int
        var transactions: [EnqueueTransaction]
    }

    private struct OrphanPayload {
        let id: String
        let modificationDate: Date
    }

    private enum SequenceError: Error {
        case exhausted
        case invalidManifest
    }

    private static let sequenceFilename = ".fifo-sequence"
    private static let clearIntentFilename = ".clear-intent"
    private static let terminalResetRequestFilename = ".terminal-reset-request"
    private static let enqueueTransactionFilename = ".enqueue-transaction"
    private static let mailboxEnvelopeIntentFilename = ".mailbox-envelope-intent"
    private static let quarantineDirectoryName = "quarantine"
    private static let quarantineRecordExtension = "record"
    private let directory: URL
    private let fileManager: FileManager
    /// Serialises all instance access. The outbox is shared between the main actor and
    /// detached background work; recursive so public methods can call each other.
    private let stateLock = NSRecursiveLock()

    #if !HEALTH_BRIDGE_MAILBOX_QA
    private weak var diagnosticDraftStorage: AutomaticSyncDiagnosticDraft?
    private var diagnosticStoreStorage = AutomaticSyncDiagnosticStore()
    /// Both diagnostic handles are read from background work, so access is serialised with stateLock.
    public var automaticSyncDiagnosticDraft: AutomaticSyncDiagnosticDraft? {
        get {
            stateLock.lock(); defer { stateLock.unlock() }
            return diagnosticDraftStorage
        }
        set {
            stateLock.lock(); defer { stateLock.unlock() }
            diagnosticDraftStorage = newValue
        }
    }
    public var automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore {
        get {
            stateLock.lock(); defer { stateLock.unlock() }
            return diagnosticStoreStorage
        }
        set {
            stateLock.lock(); defer { stateLock.unlock() }
            diagnosticStoreStorage = newValue
        }
    }

    public func noteDiagnosticEnqueue(_ items: [FileOutboxItem], complete: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let draft = automaticSyncDiagnosticDraft else { return }
        draft.noteQueued(itemIDs: items.compactMap { UUID(uuidString: String($0.id.suffix(36))) }, complete: complete)
        draft.checkpoint(using: automaticSyncDiagnosticStore)
    }

    public func noteDiagnosticDelivery(itemID: String, outcome: AutomaticSyncDeliveryOutcome) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let localID = UUID(uuidString: String(itemID.suffix(36))) else { return }
        automaticSyncDiagnosticDraft?.noteDelivery(itemID: localID, outcome: outcome)
        guard automaticSyncDiagnosticDraft?.defersPersistenceUntilObserverAcknowledgement != true else { return }
        _ = automaticSyncDiagnosticStore.noteDelivery(itemID: localID, outcome: outcome)
    }
    #endif

    public var directoryURL: URL { directory }
    public var clearIntentIsActive: Bool {
        fileManager.fileExists(atPath: clearIntentURL.path)
    }
    public var terminalResetRequestIsActive: Bool {
        fileManager.fileExists(atPath: terminalResetRequestURL.path)
    }
    public var destructiveRecoveryIsRequested: Bool {
        clearIntentIsActive || terminalResetRequestIsActive
    }

    public static func beginTerminalResetRequest(
        directory: URL,
        fileManager: FileManager = .default
    ) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try applySensitiveFileAttributes(to: directory, fileManager: fileManager)
        let requestURL = directory.appendingPathComponent(terminalResetRequestFilename)
        if !fileManager.fileExists(atPath: requestURL.path) {
            try Data("reset".utf8).write(to: requestURL, options: [.atomic])
        }
        try applySensitiveFileAttributes(to: requestURL, fileManager: fileManager)
    }

    public static func destructiveRecoveryIsRequested(
        directory: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        fileManager.fileExists(
            atPath: directory.appendingPathComponent(clearIntentFilename).path
        ) || fileManager.fileExists(
            atPath: directory.appendingPathComponent(terminalResetRequestFilename).path
        )
    }

    public static func beginDestructiveRecovery(
        directory: URL,
        fileManager: FileManager = .default
    ) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try applySensitiveFileAttributes(to: directory, fileManager: fileManager)
        let intentURL = directory.appendingPathComponent(clearIntentFilename)
        if !fileManager.fileExists(atPath: intentURL.path) {
            try Data("clear".utf8).write(to: intentURL, options: [.atomic])
        }
        try applySensitiveFileAttributes(to: intentURL, fileManager: fileManager)
    }

    public static func completeDestructiveRecovery(
        directory: URL,
        fileManager: FileManager = .default
    ) throws -> FileOutboxDestructiveRecoveryResult {
        try completeDestructiveRecovery(
            directory: directory,
            fileManager: fileManager,
            allowsMailboxArtifacts: false
        )
    }

    public static func completeConfirmedTerminalReset(
        directory: URL,
        fileManager: FileManager = .default
    ) throws -> FileOutboxDestructiveRecoveryResult {
        try completeDestructiveRecovery(
            directory: directory,
            fileManager: fileManager,
            allowsMailboxArtifacts: true
        )
    }

    private static func completeDestructiveRecovery(
        directory: URL,
        fileManager: FileManager,
        allowsMailboxArtifacts: Bool
    ) throws -> FileOutboxDestructiveRecoveryResult {
        let intentURL = directory.appendingPathComponent(clearIntentFilename)
        guard fileManager.fileExists(atPath: intentURL.path) else {
            throw FileOutboxClearIntentError.clearIntentRequired
        }
        if !allowsMailboxArtifacts,
           try downgradeReadiness(directory: directory, fileManager: fileManager) != .ready {
            throw FileOutboxMailboxError.mailboxArtifactsRequireHold
        }
        let children = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        var removedPayloadCount = 0
        for child in children where child.lastPathComponent != clearIntentFilename {
            if child.pathExtension == "json" {
                removedPayloadCount += 1
            }
            try fileManager.removeItem(at: child)
        }
        let outbox = try FileOutbox(directory: directory, fileManager: fileManager)
        try outbox.finishClearIntent()
        return FileOutboxDestructiveRecoveryResult(
            outbox: outbox,
            removedPayloadCount: removedPayloadCount
        )
    }

    public init(directory: URL, fileManager: FileManager = .default) throws {
        self.directory = directory
        self.fileManager = fileManager
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.applySensitiveFileAttributes(to: directory, fileManager: fileManager)
        try hardenExistingPayloads()
        if clearIntentIsActive {
            try Self.applySensitiveFileAttributes(to: clearIntentURL, fileManager: fileManager)
        }
        if terminalResetRequestIsActive {
            try Self.applySensitiveFileAttributes(
                to: terminalResetRequestURL,
                fileManager: fileManager
            )
        }
        if destructiveRecoveryIsRequested { return }
        try recoverMailboxEnvelopeFinalizationIfNeeded()
        _ = try reconciledManifest()
    }

    public func reserveDailyProjectionObservation() throws -> DailyProjectionObservationOrder {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireUploadAdmission()
        var manifest = try reconciledManifest()
        guard manifest.nextSequence < UInt64.max else { throw SequenceError.exhausted }
        let namespace = manifest.observationNamespace ?? UUID().uuidString.lowercased()
        let order = DailyProjectionObservationOrder(namespace: namespace, sequence: manifest.nextSequence)
        manifest.observationNamespace = namespace
        manifest.nextSequence += 1
        try persistManifest(manifest)
        openProjectionReservations.insert(order.sequence)
        return order
    }

    #if !HEALTH_BRIDGE_MAILBOX_QA
    public func prepareProjectionRawBatches(
        _ batches: [HealthBridgeBatchV1], order: DailyProjectionObservationOrder,
        receiverBindingID: String, typeCode rawTypeCode: String, fallbackStart: Date, end: Date,
        calendar: Calendar
    ) throws -> ProjectionRawBatches {
        stateLock.lock()
        defer { stateLock.unlock() }
        var manifest = try reconciledManifest()
        guard manifest.observationNamespace == order.namespace else {
            throw DailyProjectionObservationGenerationError.stale
        }
        guard order.sequence > 0, manifest.observationNamespace == order.namespace,
              order.sequence < manifest.nextSequence else { throw SequenceError.invalidManifest }
        let source = batches.first?.sources.first?.sourceKey ?? HealthBridgeAppleHealthSource.phone.sourceKey
        // Repair keys use the canonical code, matching acknowledgeProjectionPayload.
        let typeCode = GenericQuantityCoveragePolicy.canonicalTypeCode(for: rawTypeCode)
        let key = receiverBindingID + "\n" + source + "\n" + typeCode
        let entry = HealthKitTypeCatalog.entry(for: rawTypeCode)
        let tracksDaily = rawTypeCode == "steps" || (entry?.aggregation == .sum
            && entry.map { HealthKitTypeCatalog.healthType(from: $0).category == .activity } == true)
        let baseDigest = try Self.projectionIndexDigest(
            intervals: manifest.projectionIntervals ?? [:], repairs: manifest.projectionRepairs ?? [:]
        )
        var index = manifest.projectionIntervals ?? [:]
        var repairs = manifest.projectionRepairs ?? [:]
        var evidence: [String: DailyProjectionObservation.RawInterval] = [:]
        let today = calendar.startOfDay(for: end)
        func note(_ interval: ProjectionInterval) {
            guard tracksDaily else { return }
            let start = calendar.startOfDay(for: interval.start)
            let lastDay = calendar.startOfDay(for: interval.end)
            let exclusiveEnd = interval.end == lastDay && interval.end > interval.start
                ? lastDay : (calendar.date(byAdding: .day, value: 1, to: lastDay) ?? today)
            let last = min(today, exclusiveEnd)
            if start < last {
                let repair = ProjectionRepair(start: start, end: last, sequence: order.sequence)
                if let index = repairs[key]?.firstIndex(where: { $0.start == start && $0.end == last }) {
                    repairs[key]?[index] = repair
                } else {
                    repairs[key, default: []].append(repair)
                }
            }
        }
        for batch in batches {
            for sample in batch.samples {
                guard let start = HealthBridgeUTCFormatter.date(from: sample.startTime),
                      let end = HealthBridgeUTCFormatter.date(from: sample.endTime) else {
                    throw SequenceError.invalidManifest
                }
                let identity = key + "\n" + sample.clientRecordID
                if let previous = index[identity] { note(previous) }
                let interval = ProjectionInterval(start: start, end: end)
                note(interval)
                if tracksDaily { index[identity] = interval }
                evidence[sample.clientRecordID] = .init(clientRecordID: sample.clientRecordID, start: start, end: end)
            }
            for deletion in batch.deletedRecords where deletion.recordFamily == "sample" {
                let identity = key + "\n" + deletion.clientRecordID
                if let previous = index[identity] {
                    note(previous)
                    evidence[deletion.clientRecordID] = .init(clientRecordID: deletion.clientRecordID, start: previous.start, end: previous.end)
                } else {
                    let start = manifest.projectionHistory?[key] ?? fallbackStart
                    note(ProjectionInterval(start: start, end: today))
                }
            }
        }
        // Not persisted here. enqueueSequence commits this update with the payloads.
        let update = ProjectionIndexUpdate(intervals: index, repairs: repairs, baseDigest: baseDigest)
        let stamped = try batches.enumerated().map { index, batch in
            let ids = Set(batch.samples.map(\.clientRecordID) + batch.deletedRecords.map(\.clientRecordID))
            return try DailyProjectionObservation(
                order: order, typeCode: typeCode,
                rawIntervals: evidence.values.filter { ids.contains($0.clientRecordID) }.sorted { $0.clientRecordID < $1.clientRecordID }
            ).appending(to: batch, carriesOrdinaryCursors: index == batches.count - 1)
        }
        return ProjectionRawBatches(batches: stamped, indexUpdate: update)
    }

    public func projectionRepairStart(receiverBindingID: String, sourceKey: String, typeCodes: [String]) throws -> Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        let manifest = try reconciledManifest()
        let repairs: [ProjectionRepair] = typeCodes.flatMap { (type: String) -> [ProjectionRepair] in
            let key: String = receiverBindingID + "\n" + sourceKey + "\n" + GenericQuantityCoveragePolicy.canonicalTypeCode(for: type)
            return manifest.projectionRepairs?[key] ?? []
        }
        let starts: [Date] = repairs.map { $0.start }
        return starts.min()
    }

    private func subtractProjectionCoverage(
        _ repairs: [ProjectionRepair], samples: [HealthBridgeSample], sequence: UInt64
    ) -> [ProjectionRepair] {
        var remaining = repairs
        for sample in samples where sample.metadata["aggregation_completeness"] == "complete" {
            guard let start = HealthBridgeUTCFormatter.date(from: sample.startTime),
                  let end = HealthBridgeUTCFormatter.date(from: sample.endTime) else { continue }
            remaining = remaining.flatMap { repair -> [ProjectionRepair] in
                guard sequence > repair.sequence, start < repair.end, end > repair.start else { return [repair] }
                return projectionRemainder(repair, excluding: ProjectionInterval(start: start, end: end))
            }
        }
        return remaining
    }

    private func projectionRemainder(_ repair: ProjectionRepair, excluding interval: ProjectionInterval) -> [ProjectionRepair] {
        guard interval.start < repair.end, interval.end > repair.start else { return [repair] }
        var pieces: [ProjectionRepair] = []
        if repair.start < interval.start {
            pieces.append(.init(start: repair.start, end: interval.start, sequence: repair.sequence))
        }
        if interval.end < repair.end {
            pieces.append(.init(start: interval.end, end: repair.end, sequence: repair.sequence))
        }
        return pieces
    }

    private func completedProjectionSamples(
        _ batch: HealthBridgeBatchV1, sourceKey: String, typeCode: String,
        start: Date, end: Date, calendar: Calendar
    ) -> [HealthBridgeSample] {
        batch.samples.filter { sample in
            guard sample.sourceKey == sourceKey, sample.typeCode == typeCode,
                  sample.metadata["sample_kind"] == "daily_aggregate",
                  sample.metadata["aggregation_completeness"] == "complete",
                  sample.value.isFinite, sample.value >= 0,
                  let dayStart = HealthBridgeUTCFormatter.date(from: sample.startTime),
                  let dayEnd = HealthBridgeUTCFormatter.date(from: sample.endTime) else { return false }
            var sampleCalendar = calendar
            if let identifier = sample.metadata["time_zone_identifier"] {
                guard let timeZone = TimeZone(identifier: identifier) else { return false }
                sampleCalendar.timeZone = timeZone
            }
            return dayStart >= start && dayStart == sampleCalendar.startOfDay(for: dayStart)
                && sampleCalendar.date(byAdding: .day, value: 1, to: dayStart) == dayEnd
                && dayEnd <= sampleCalendar.startOfDay(for: end)
        }
    }

    public func projectionRetirementsCovered(
        _ retirements: [String: Int], batch: HealthBridgeBatchV1,
        order: DailyProjectionObservationOrder, receiverBindingID: String,
        calendar: Calendar = .current
    ) throws -> [String: Int] {
        stateLock.lock()
        defer { stateLock.unlock() }
        let manifest = try reconciledManifest()
        let source = batch.sources.first?.sourceKey ?? HealthBridgeAppleHealthSource.phone.sourceKey
        // The producer zone recorded for this sequence wins, so a later time-zone change cannot
        // move the day boundaries. The parameter is used only for sequences with no stored zone.
        let storedZone = manifest.projectionCalendarZones?[order.sequence]
        let observationCalendar = storedZone == nil ? calendar : Self.projectionCalendar(zoneIdentifier: storedZone)
        return retirements.filter { type, _ in
            guard let start = HealthBridgeUTCFormatter.date(from: batch.exportWindow.startTime),
                  let end = HealthBridgeUTCFormatter.date(from: batch.exportWindow.endTime) else { return false }
            let samples = completedProjectionSamples(
                batch, sourceKey: source, typeCode: type, start: start, end: end, calendar: observationCalendar
            )
            let key = receiverBindingID + "\n" + source + "\n" + GenericQuantityCoveragePolicy.canonicalTypeCode(for: type)
            return !samples.isEmpty && subtractProjectionCoverage(
                manifest.projectionRepairs?[key] ?? [], samples: samples, sequence: order.sequence
            ).isEmpty
        }
    }

    public func noteProjectionStatisticsWindow(
        batch: HealthBridgeBatchV1, order: DailyProjectionObservationOrder,
        receiverBindingID: String, typeCodes: [String], start: Date, end: Date, calendar: Calendar
    ) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        let last = calendar.startOfDay(for: end)
        guard start < last else { return }
        var manifest = try reconciledManifest()
        guard manifest.observationNamespace == order.namespace else {
            throw DailyProjectionObservationGenerationError.stale
        }
        guard order.sequence > 0, manifest.observationNamespace == order.namespace,
              order.sequence < manifest.nextSequence else { throw SequenceError.invalidManifest }
        var repairs = manifest.projectionRepairs ?? [:]
        let source = batch.sources.first?.sourceKey ?? HealthBridgeAppleHealthSource.phone.sourceKey
        for type in typeCodes {
            let key = receiverBindingID + "\n" + source + "\n" + GenericQuantityCoveragePolicy.canonicalTypeCode(for: type)
            let completed = completedProjectionSamples(
                batch, sourceKey: source, typeCode: type, start: start, end: end, calendar: calendar
            )
            var missing: [ProjectionRepair]
            if completed.isEmpty {
                let unknownStart = max(calendar.startOfDay(for: start), manifest.projectionHistory?[key] ?? start)
                missing = unknownStart < last
                    ? [ProjectionRepair(start: unknownStart, end: last, sequence: order.sequence)] : []
                for known in manifest.projectionCompleted?[key] ?? [] where known.sequence >= order.sequence {
                    missing = missing.flatMap {
                        projectionRemainder($0, excluding: ProjectionInterval(start: known.start, end: known.end))
                    }
                }
            } else {
                let known = (manifest.projectionCompleted?[key] ?? []).filter {
                    $0.start >= start && $0.end <= last && $0.sequence < order.sequence
                }
                missing = subtractProjectionCoverage(known, samples: completed, sequence: order.sequence)
            }
            for interval in missing {
                let repair = ProjectionRepair(start: interval.start, end: interval.end, sequence: order.sequence)
                if let index = repairs[key]?.firstIndex(where: { $0.start == repair.start && $0.end == repair.end }) {
                    if let existing = repairs[key]?[index], existing.sequence < repair.sequence {
                        repairs[key]?[index] = repair
                    }
                } else {
                    repairs[key, default: []].append(repair)
                }
            }
        }
        manifest.projectionRepairs = repairs
        var zones = manifest.projectionCalendarZones ?? [:]
        zones[order.sequence] = calendar.timeZone.identifier
        manifest.projectionCalendarZones = zones
        try persistManifest(manifest)
    }

    private func acknowledgeProjectionPayload(itemID: String, receiverBindingID: String) throws {
        let url = finalPayloadURL(for: itemID)
        guard fileManager.fileExists(atPath: url.path) else { return }
        // An unreadable final payload must not block retirement. The day stays in repairs, so it is repaired, never shown complete.
        guard let bytes = try? Data(contentsOf: url) else { return }
        guard let batch = try? JSONDecoder().decode(HealthBridgeBatchV1.self, from: bytes),
              batch.sync.cursors.contains(where: { $0.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) }) else { return }
        var manifest = try loadManifest() ?? .empty
        var repairs = manifest.projectionRepairs ?? [:]
        var history = manifest.projectionHistory ?? [:]
        var completed = manifest.projectionCompleted ?? [:]
        for cursor in batch.sync.cursors where cursor.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) {
            // A malformed cursor completes no day. The payload still retires, so it cannot stick.
            guard let observation = try? JSONDecoder().decode(DailyProjectionObservation.self, from: Data(cursor.cursorValue.utf8)) else { continue }
            guard observation.namespace == manifest.observationNamespace,
                  observation.sequence > 0, observation.sequence < manifest.nextSequence,
                  let window = observation.statisticsWindow,
                  let start = HealthBridgeUTCFormatter.date(from: window.startTime),
                  let end = HealthBridgeUTCFormatter.date(from: window.endTime) else { continue }
            // Without the producer zone, the device zone may differ. Leave the repair pending instead of completing days in the wrong zone.
            guard let zoneIdentifier = manifest.projectionCalendarZones?[observation.sequence],
                  TimeZone(identifier: zoneIdentifier) != nil else { continue }
            let observationCalendar = Self.projectionCalendar(zoneIdentifier: zoneIdentifier)
            let samples = completedProjectionSamples(
                batch, sourceKey: cursor.sourceKey, typeCode: observation.typeCode,
                start: start, end: end, calendar: observationCalendar
            )
            let key = receiverBindingID + "\n" + cursor.sourceKey + "\n" + observation.typeCode
            repairs[key] = subtractProjectionCoverage(repairs[key] ?? [], samples: samples, sequence: observation.sequence)
            for sample in samples {
                guard let dayStart = HealthBridgeUTCFormatter.date(from: sample.startTime),
                      let dayEnd = HealthBridgeUTCFormatter.date(from: sample.endTime) else { continue }
                let interval = ProjectionRepair(start: dayStart, end: dayEnd, sequence: observation.sequence)
                if let index = completed[key]?.firstIndex(where: { $0.start == dayStart && $0.end == dayEnd }) {
                    if let previous = completed[key]?[index], previous.sequence < interval.sequence {
                        completed[key]?[index] = interval
                    }
                } else {
                    completed[key, default: []].append(interval)
                }
            }
            if let first = samples.compactMap({ HealthBridgeUTCFormatter.date(from: $0.startTime) }).min() {
                history[key] = min(history[key] ?? first, first)
            }
        }
        manifest.projectionRepairs = repairs
        manifest.projectionHistory = history
        manifest.projectionCompleted = completed
        // The zone entry is kept here on purpose. This step runs before the transaction
        // and payload are retired, so a retry must still find the producer zone. Entries
        // are pruned once their payload is gone; see the follow-up issue.
        try persistManifest(manifest)
    }
    #endif

    public func enqueue(
        _ payload: Data,
        receiverIdentity: String
    ) throws -> FileOutboxItem {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireUploadAdmission()
        var manifest = try reconciledManifest()
        let sequence = manifest.nextSequence
        guard sequence < UInt64.max else { throw SequenceError.exhausted }
        let id = String(format: "%020llu-%@", sequence, UUID().uuidString.lowercased())
        let fileURL = directory.appendingPathComponent(id).appendingPathExtension("json")

        manifest.entries.append(
            SequenceEntry(
                sequence: sequence,
                id: id,
                receiverIdentity: receiverIdentity,
                mailboxBinding: nil,
                deliveryState: nil
            )
        )
        manifest.nextSequence = sequence + 1
        try persistManifest(manifest)
        try payload.write(to: fileURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        let item = FileOutboxItem(
            id: id,
            fileURL: fileURL,
            receiverIdentity: receiverIdentity,
            deliveryState: nil
        )
        #if !HEALTH_BRIDGE_MAILBOX_QA
        noteDiagnosticEnqueue([item], complete: true)
        #endif
        return item
    }

    var enqueueBoundaryHook: (FileOutboxEnqueueBoundary) throws -> Void = { _ in }
    /// Sequences reserved but not yet enqueued in this process. Their zones must survive a prune.
    private var openProjectionReservations = Set<UInt64>()

    public func enqueueSequence(
        _ payloads: [Data],
        receiverIdentity: String,
        cursorCheckpoint: FileOutboxCursorCheckpoint? = nil,
        pendingGenerationRetirements: [String: Int] = [:],
        stepsRawAndDailyCoverage: Bool? = nil,
        projectionIndexUpdate: ProjectionIndexUpdate? = nil
    ) throws -> [FileOutboxItem] {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !payloads.isEmpty else { return [] }
#if !HEALTH_BRIDGE_MAILBOX_QA
        try requireWellFormedProjectionCursors(payloads)
#endif
        let prepared = try prepareEnqueueTransaction(
            payloads,
            receiverIdentity: receiverIdentity,
            cursorCheckpoint: cursorCheckpoint,
            pendingGenerationRetirements: pendingGenerationRetirements,
            stepsRawAndDailyCoverage: stepsRawAndDailyCoverage,
            stagedPayloadCount: payloads.count,
            projectionIndexUpdate: projectionIndexUpdate
        )
        try enqueueBoundaryHook(.journalPersisted)
        let items = try commitEnqueueTransaction(
            prepared.transaction,
            manifest: prepared.manifest
        )
        #if !HEALTH_BRIDGE_MAILBOX_QA
        // Entry sequences come from nextSequence, not the reserved observation sequence, so release by the
        // observation sequence inside each committed payload. A payload on disk keeps its zone live instead.
        releaseProjectionReservations(for: payloads)
        #endif
        #if !HEALTH_BRIDGE_MAILBOX_QA
        noteDiagnosticEnqueue(items, complete: true)
        #endif
        return items
    }

    func stageEnqueueSequenceForTesting(
        _ payloads: [Data],
        receiverIdentity: String,
        stagedPayloadCount: Int
    ) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        _ = try prepareEnqueueTransaction(
            payloads,
            receiverIdentity: receiverIdentity,
            cursorCheckpoint: nil,
            pendingGenerationRetirements: [:],
            stagedPayloadCount: stagedPayloadCount
        )
    }

    public func enqueueIfAbsent(
        _ payload: Data,
        receiverIdentity: String,
        pendingGenerationRetirements: [String: Int] = [:]
    ) throws -> FileOutboxEnqueueResult {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireUploadAdmission()
        for item in try pendingItems() {
            guard item.receiverIdentity == receiverIdentity else { continue }
            if try Data(contentsOf: item.fileURL) == payload {
                return FileOutboxEnqueueResult(item: item, wasInserted: false)
            }
        }
        if !pendingGenerationRetirements.isEmpty {
            guard let item = try enqueueSequence(
                [payload],
                receiverIdentity: receiverIdentity,
                pendingGenerationRetirements: pendingGenerationRetirements
            ).first else {
                throw SequenceError.invalidManifest
            }
            return FileOutboxEnqueueResult(item: item, wasInserted: true)
        }
        return FileOutboxEnqueueResult(
            item: try enqueue(payload, receiverIdentity: receiverIdentity),
            wasInserted: true
        )
    }

    public func pendingItems() throws -> [FileOutboxItem] {
        stateLock.lock()
        defer { stateLock.unlock() }
        let manifest = try reconciledManifest()
        let payloadIDs = Set(try payloadFileURLs().map { payloadID(for: $0) })
        return manifest.entries
            .sorted { $0.sequence < $1.sequence }
            .compactMap { entry in
                guard payloadIDs.contains(entry.id) else { return nil }
                let fileURL = directory
                    .appendingPathComponent(entry.id)
                    .appendingPathExtension("json")
                return FileOutboxItem(
                    id: entry.id,
                    fileURL: fileURL,
                    receiverIdentity: entry.receiverIdentity,
                    mailboxBinding: entry.mailboxBinding,
                    deliveryState: entry.deliveryState
                )
            }
    }

    @discardableResult
    public func migrateLegacyHashedReceiverIdentities(
        currentReceiverURLString: String?,
        currentBearerToken: String?,
        currentBindingID: String?
    ) throws -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        var manifest = try reconciledManifest()
        let expectedLegacyIdentity: String?
        if let currentReceiverURLString,
           let currentBearerToken,
           !currentBearerToken.isEmpty,
           let currentBindingID,
           !currentBindingID.isEmpty {
            expectedLegacyIdentity = Self.legacyReceiverIdentity(
                receiverURLString: currentReceiverURLString,
                bearerToken: currentBearerToken
            )
        } else {
            expectedLegacyIdentity = nil
        }
        guard expectedLegacyIdentity != nil else {
            return 0
        }
        var migratedCount = 0
        for index in manifest.entries.indices {
            guard let identity = manifest.entries[index].receiverIdentity,
                  Self.isLegacyHashedReceiverIdentity(identity) else {
                continue
            }
            manifest.entries[index].receiverIdentity = identity == expectedLegacyIdentity
                ? currentBindingID
                : nil
            migratedCount += 1
        }
        if migratedCount > 0 {
            try persistManifest(manifest)
        }
        return migratedCount
    }

    public func pendingCursorCheckpoint() throws -> FileOutboxCursorCheckpoint? {
        stateLock.lock()
        defer { stateLock.unlock() }
        _ = try reconciledManifest()
        return try loadEnqueueTransactions().lazy.compactMap(\.cursorCheckpoint).first
    }

    public func hasPendingGenerationRetirements(
        _ retirements: [String: Int]
    ) throws -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !retirements.isEmpty else { return false }
        _ = try reconciledManifest()
        return try loadEnqueueTransactions().contains {
            $0.finalizationRecord?.eligiblePendingGenerationRetirements == retirements
        }
    }

    public func hasPendingGenerationRetirement(
        typeCode: String,
        generation: Int
    ) throws -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !typeCode.isEmpty, generation > 0 else { return false }
        _ = try reconciledManifest()
        return try loadEnqueueTransactions().contains {
            $0.finalizationRecord?.eligiblePendingGenerationRetirements[typeCode] == generation
        }
    }

    public func acknowledgeFinalizationRecord(
        _ record: FileOutboxFinalizationRecord
    ) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireUploadAdmission()
        var transactions = try loadEnqueueTransactions()
        guard let transactionIndex = transactions.firstIndex(where: {
            $0.finalizationRecord == record
        }) else {
            throw FileOutboxCursorCheckpointError.checkpointMismatch
        }
        guard transactionIndex == 0 else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        let transaction = transactions[transactionIndex]
        guard let manifest = try loadManifest() else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        try Self.validate(manifest)
        let manifestEntries = Dictionary(
            uniqueKeysWithValues: manifest.entries.map { ($0.id, $0) }
        )
        let directAcknowledgedIDs = transaction.directAcknowledgedIDs
        guard transaction.entries.allSatisfy({ entry in
            if directAcknowledgedIDs.contains(entry.id) {
                return true
            }
            guard let current = manifestEntries[entry.id],
                  Self.hasSameCollectionIdentity(current, entry),
                  !fileManager.fileExists(atPath: stagedPayloadURL(for: entry.id).path)
            else {
                return false
            }
            return fileManager.fileExists(atPath: finalPayloadURL(for: entry.id).path)
                || current.deliveryState?.phase == .committedFinalized
        }) else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        transactions.remove(at: transactionIndex)
        try persistEnqueueTransactions(transactions)
    }

    public func acknowledgeCursorCheckpoint(
        _ checkpoint: FileOutboxCursorCheckpoint
    ) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let record = try loadEnqueueTransactions().lazy
            .compactMap(\.finalizationRecord)
            .first(where: { $0.cursorCheckpoint == checkpoint }) else {
            throw FileOutboxCursorCheckpointError.checkpointMismatch
        }
        try acknowledgeFinalizationRecord(record)
    }

    @discardableResult
    public func recordDirectUploadAccepted(
        itemID: String,
        receiverIdentity: String
    ) throws -> FileOutboxFinalizationRecord? {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireUploadAdmission()
        guard Self.isSafeItemID(itemID), !receiverIdentity.isEmpty else {
            throw ReceiverOutboxIdentityError.missingReceiverIdentity
        }
        var transactions = try loadEnqueueTransactions()
        if let transactionIndex = transactions.firstIndex(where: {
            $0.finalizationRecord != nil && $0.entries.contains(where: { $0.id == itemID })
        }) {
            let transaction = transactions[transactionIndex]
            guard let finalizationRecord = transaction.finalizationRecord else {
                throw FileOutboxCursorCheckpointError.pendingCommit
            }
            guard transaction.entries.allSatisfy({
                $0.receiverIdentity == receiverIdentity
            }), finalizationRecord.cursorCheckpoint?.receiverIdentity
                == receiverIdentity || finalizationRecord.cursorCheckpoint == nil else {
                throw ReceiverOutboxIdentityError.oldestItemBelongsToDifferentReceiver
            }
            if !transaction.directAcknowledgedIDs.contains(itemID) {
                try requireDirectRetirementAllowed(itemID: itemID)
            }
            #if !HEALTH_BRIDGE_MAILBOX_QA
            try acknowledgeProjectionPayload(itemID: itemID, receiverBindingID: receiverIdentity)
            #endif
            let updated = transaction.recordingDirectAcknowledgment(for: itemID)
            if updated != transaction {
                transactions[transactionIndex] = updated
                try persistEnqueueTransactions(transactions)
            }
            _ = try reconciledManifest()
            guard transactionIndex == 0,
                  updated.directAcknowledgedIDs == Set(updated.entries.map(\.id)) else {
                return nil
            }
            return finalizationRecord
        }
        guard let item = try pendingItem(id: itemID) else {
            // A replayed successful callback may follow durable local retirement.
            return nil
        }
        guard item.receiverIdentity == receiverIdentity else {
            throw ReceiverOutboxIdentityError.oldestItemBelongsToDifferentReceiver
        }
        try markUploaded(item)
        return nil
    }

    public func directFinalizationRecordReady(
        receiverIdentity: String
    ) throws -> FileOutboxFinalizationRecord? {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireUploadAdmission()
        _ = try reconciledManifest()
        guard let transaction = try loadEnqueueTransactions().first,
              let finalizationRecord = transaction.finalizationRecord,
              transaction.entries.allSatisfy({
                  $0.receiverIdentity == receiverIdentity
              }),
              finalizationRecord.cursorCheckpoint?.receiverIdentity
                == receiverIdentity || finalizationRecord.cursorCheckpoint == nil,
              transaction.directAcknowledgedIDs == Set(transaction.entries.map(\.id)) else {
            return nil
        }
        return finalizationRecord
    }

    public func uploadablePendingItems(for receiverIdentity: String) throws -> [FileOutboxItem] {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireUploadAdmission()
        guard !receiverIdentity.isEmpty else {
            throw ReceiverOutboxIdentityError.missingReceiverIdentity
        }
        let items = try pendingItems()
        guard let first = items.first else { return [] }
        guard let oldestReceiverIdentity = first.receiverIdentity else {
            throw ReceiverOutboxIdentityError.unknownReceiverIdentity
        }
        guard oldestReceiverIdentity == receiverIdentity else {
            throw ReceiverOutboxIdentityError.oldestItemBelongsToDifferentReceiver
        }
        let uploadable = items.prefix { $0.receiverIdentity == receiverIdentity }.map { $0 }
        for item in uploadable {
            try requireDirectRetirementAllowed(itemID: item.id)
        }
        return uploadable
    }

    /// Moves a permanently rejected item out of the FIFO so the items behind it can send.
    ///
    /// The payload is kept in a quarantine folder with a small record (reason, status code,
    /// time, size) until `discardQuarantinedItem` removes it. The enqueue transaction that
    /// owns the item is dropped without applying its cursor checkpoint, so the lane's cursor
    /// does not advance past data the receiver never accepted and the next sync rebuilds it.
    /// Items of the same transaction that are still queued stay and send normally. A payload
    /// byte-identical to one already quarantined is not stored twice; the stored record is
    /// returned for it. Returns nil when the
    /// item is no longer pending.
    @discardableResult
    public func quarantineItem(
        id: String,
        reason: PermanentUploadRejection,
        statusCode: Int,
        at now: Date = Date()
    ) throws -> FileOutboxQuarantineRecord? {
        try quarantineItemReturningCheckpoint(
            id: id,
            reason: reason,
            statusCode: statusCode,
            at: now
        )?.record
    }

    /// Same as `quarantineItem`, and also returns the cursor checkpoint of the enqueue
    /// transaction that was dropped. The caller advances the lane cursor past the rejected
    /// window with that checkpoint, without an upload proof: the receiver never accepted
    /// the data, so nothing is claimed for it. The quarantined payload stays on device.
    public func quarantineItemReturningCheckpoint(
        id: String,
        reason: PermanentUploadRejection,
        statusCode: Int,
        at now: Date = Date()
    ) throws -> FileOutboxQuarantineOutcome? {
        try requireUploadAdmission()
        guard Self.isSafeItemID(id) else { return nil }
        try requireDirectRetirementAllowed(itemID: id)
        guard let item = try pendingItem(id: id),
              fileManager.fileExists(atPath: item.fileURL.path) else {
            return nil
        }
        let attributes = try fileManager.attributesOfItem(atPath: item.fileURL.path)
        let record = FileOutboxQuarantineRecord(
            itemID: id,
            reason: reason,
            statusCode: statusCode,
            quarantinedAt: now,
            byteCount: (attributes[.size] as? NSNumber)?.intValue ?? 0,
            receiverIdentity: item.receiverIdentity
        )

        // The cursor advances past a quarantined window with its checkpoint, so the next sync
        // does not rebuild the same rejected bytes. Keep one copy of identical payloads.
        // A failed read is never a match: only two successful reads of equal bytes count.
        let itemData = try Data(contentsOf: item.fileURL)
        let duplicate = try quarantinedItems().first { existing in
            guard existing.byteCount == record.byteCount,
                  let existingData = try? Data(contentsOf: quarantinedPayloadURL(for: existing.itemID))
            else { return false }
            return existingData == itemData
        }
        if duplicate == nil {
            try fileManager.createDirectory(at: quarantineDirectory, withIntermediateDirectories: true)
            try Self.applySensitiveFileAttributes(to: quarantineDirectory, fileManager: fileManager)
            let recordURL = quarantineRecordURL(for: id)
            try JSONEncoder().encode(record).write(to: recordURL, options: [.atomic])
            try Self.applySensitiveFileAttributes(to: recordURL, fileManager: fileManager)
        }

        // Drop the owning transaction first: if the payload moved first, recovery would
        // treat the transaction as incomplete and delete its remaining payloads.
        // Only the rejected entry leaves its transaction. Siblings stay queued, and the cursor
        // checkpoint is released only when the transaction has no entries left.
        let transactionsBeforeDrop = try loadEnqueueTransactions()
        var transactions = transactionsBeforeDrop
        var droppedCheckpoint: FileOutboxCursorCheckpoint?
        if let index = transactions.firstIndex(where: { $0.entries.contains { $0.id == id } }) {
            let transaction = transactions[index]
            if transaction.entries.count > 1 {
                transactions[index] = transaction.removingEntry(id: id)
            } else {
                // The window is dropped with a rejected entry. Park its retirements on the lane
                // before the transaction goes, so they are not lost and never applied here.
                if let receiverIdentity = transaction.entries.first?.receiverIdentity {
                    try deferRetirements(
                        transaction.pendingGenerationRetirements ?? [:],
                        receiverIdentity: receiverIdentity
                    )
                }
                droppedCheckpoint = transaction.cursorCheckpoint
                transactions.remove(at: index)
            }
            try persistEnqueueTransactions(transactions)
        }

        do {
            if duplicate != nil {
                try removeIfExists(item.fileURL)
            } else {
                let destinationURL = quarantinedPayloadURL(for: id)
                try removeIfExists(destinationURL)
                try fileManager.moveItem(at: item.fileURL, to: destinationURL)
                try Self.applySensitiveFileAttributes(to: destinationURL, fileManager: fileManager)
            }
        } catch {
            // Put the transaction back so siblings are not orphaned if the payload move fails.
            try? persistEnqueueTransactions(transactionsBeforeDrop)
            throw error
        }
        _ = try reconciledManifest()
        // A duplicate returns the stored record, so the outcome always names an entry that
        // quarantinedItems() returns. Callers use the outcome for its cursor checkpoint and counts.
        return FileOutboxQuarantineOutcome(
            record: duplicate ?? record,
            cursorCheckpoint: droppedCheckpoint
        )
    }

    /// Quarantined uploads that still have their payload, oldest first.
    public func quarantinedItems() throws -> [FileOutboxQuarantineRecord] {
        guard fileManager.fileExists(atPath: quarantineDirectory.path) else { return [] }
        let decoder = JSONDecoder()
        return try fileManager
            .contentsOfDirectory(at: quarantineDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == Self.quarantineRecordExtension }
            .compactMap { try? decoder.decode(FileOutboxQuarantineRecord.self, from: Data(contentsOf: $0)) }
            .filter { fileManager.fileExists(atPath: quarantinedPayloadURL(for: $0.itemID).path) }
            .sorted { lhs, rhs in
                lhs.quarantinedAt == rhs.quarantinedAt
                    ? lhs.itemID < rhs.itemID
                    : lhs.quarantinedAt < rhs.quarantinedAt
            }
    }

    /// Permanently deletes one quarantined upload and its record. This is the user's
    /// "discard" action; nothing else removes quarantined data.
    public func discardQuarantinedItem(id: String) throws {
        guard Self.isSafeItemID(id) else { return }
        try removeIfExists(quarantinedPayloadURL(for: id))
        try removeIfExists(quarantineRecordURL(for: id))
    }

    /// Discards every quarantined upload. Returns how many were removed.
    @discardableResult
    public func discardAllQuarantinedItems() throws -> Int {
        let records = try quarantinedItems()
        for record in records {
            try discardQuarantinedItem(id: record.itemID)
        }
        return records.count
    }

    /// True only for a batch whose every cursor is a daily projection observation and which
    /// carries no samples or other records. Anything else (including undecodable bytes) is not
    /// requeued: an old sample replayed over a newer one, or one deleted since, would put wrong
    /// health data back.
    static func isProjectionOnlyPayload(_ payload: Data) -> Bool {
        guard let batch = try? JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload) else {
            return false
        }
        guard batch.samples.isEmpty, batch.workouts.isEmpty, batch.electrocardiograms.isEmpty,
              batch.medicationDoseEvents.isEmpty, batch.labResults.isEmpty,
              batch.sleepSessions.isEmpty, batch.deletedRecords.isEmpty
        else { return false }
        let cursors = batch.sync.cursors
        return !cursors.isEmpty
            && cursors.allSatisfy { $0.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) }
    }

    private struct QuarantineRequeueMarker: Codable {
        let appVersion: String
    }

    // No .json extension: payload scans treat every .json in the outbox as a queued payload.
    private static let quarantineRequeueMarkerFileName = "quarantine-requeue-version.marker"

    /// Re-enqueues each quarantined window once per app version, using its stored bytes and
    /// the receiver identity recorded with it. Windows without that identity, and windows
    /// whose observation namespace is no longer current, and windows bound to any receiver other
    /// than `currentReceiverIdentity`, stay quarantined. The cursor is not moved: quarantine
    /// already advanced it. Returns how many windows were re-enqueued.
    @discardableResult
    public func requeueQuarantinedOnce(currentReceiverIdentity: String, appVersion: String) throws -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireUploadAdmission()
        guard !currentReceiverIdentity.isEmpty else { return 0 }
        let markerURL = directory.appendingPathComponent(Self.quarantineRequeueMarkerFileName)
        if let stored = try? JSONDecoder().decode(
            QuarantineRequeueMarker.self,
            from: Data(contentsOf: markerURL)
        ), stored.appVersion == appVersion {
            return 0
        }
        // The marker is written before any window moves, so a crash mid-run strands the rest
        // until the next version and no window is ever requeued twice within one version.
        let markerData = try JSONEncoder().encode(QuarantineRequeueMarker(appVersion: appVersion))
        try markerData.write(to: markerURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(to: markerURL, fileManager: fileManager)

        var requeued = 0
        for record in try quarantinedItems() {
            guard let identity = record.receiverIdentity, identity == currentReceiverIdentity,
                  let payload = try? Data(contentsOf: quarantinedPayloadURL(for: record.itemID)),
                  Self.isProjectionOnlyPayload(payload)
            else { continue }
            #if !HEALTH_BRIDGE_MAILBOX_QA
            // A window from an old observation namespace is refused at enqueue. Leave it quarantined.
            let manifest = try reconciledManifest()
            if (try? requireObservationNamespaceCurrent([payload], manifest: manifest)) == nil {
                continue
            }
            #endif
            // Same bytes, new sequence. A crash before the two removals below repeats only
            // the enqueue, and the receiver upserts records by client id, so the repeat is harmless.
            _ = try enqueueSequence([payload], receiverIdentity: identity)
            try removeIfExists(quarantinedPayloadURL(for: record.itemID))
            try removeIfExists(quarantineRecordURL(for: record.itemID))
            requeued += 1
        }
        return requeued
    }

    private var quarantineDirectory: URL {
        directory.appendingPathComponent(Self.quarantineDirectoryName, isDirectory: true)
    }

    private func quarantinedPayloadURL(for id: String) -> URL {
        quarantineDirectory.appendingPathComponent(id).appendingPathExtension("json")
    }

    private func quarantineRecordURL(for id: String) -> URL {
        quarantineDirectory.appendingPathComponent(id)
            .appendingPathExtension(Self.quarantineRecordExtension)
    }

    public func pendingItem(id: String) throws -> FileOutboxItem? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard id == URL(fileURLWithPath: id).lastPathComponent, !id.isEmpty else {
            return nil
        }
        return try pendingItems().first { $0.id == id }
    }

    public func markUploaded(_ item: FileOutboxItem) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireDirectRetirementAllowed(itemID: item.id)
        #if !HEALTH_BRIDGE_MAILBOX_QA
        if let identity = item.receiverIdentity {
            try acknowledgeProjectionPayload(itemID: item.id, receiverBindingID: identity)
        }
        #endif
        if fileManager.fileExists(atPath: item.fileURL.path) {
            try fileManager.removeItem(at: item.fileURL)
        }
        #if !HEALTH_BRIDGE_MAILBOX_QA
        // A failed prune only keeps zones longer, so it must not fail the upload.
        try? pruneProjectionCalendarZones()
        #endif
        _ = try reconciledManifest()
    }

    #if !HEALTH_BRIDGE_MAILBOX_QA
    /// Releases reservations whose observation sequence is now carried by a committed payload.
    private func releaseProjectionReservations(for payloads: [Data]) {
        let decoder = JSONDecoder()
        for payload in payloads {
            guard let batch = try? decoder.decode(HealthBridgeBatchV1.self, from: payload) else { continue }
            for cursor in batch.sync.cursors where cursor.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) {
                guard let observation = try? decoder.decode(
                    DailyProjectionObservation.self, from: Data(cursor.cursorValue.utf8)
                ) else { continue }
                openProjectionReservations.remove(observation.sequence)
            }
        }
    }

    /// Drops producer calendar zones that no live payload can still acknowledge.
    /// Fails safe: a pending enqueue, any envelope artifact, or any unreadable or
    /// unrecognised payload keeps every zone.
    private func pruneProjectionCalendarZones() throws {
        guard let current = try loadManifest(),
              let zones = current.projectionCalendarZones, !zones.isEmpty else { return }
        guard try loadEnqueueTransactions().isEmpty else { return }
        let entries = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let hasEnvelopeState = entries.contains { url in
            ["hbe", "hbe-staged"].contains(url.pathExtension)
                || url.lastPathComponent == Self.mailboxEnvelopeIntentFilename
        }
        guard !hasEnvelopeState else { return }
        var payloadURLs = entries.filter { ["json", "staged"].contains($0.pathExtension) }
        if fileManager.fileExists(atPath: quarantineDirectory.path) {
            payloadURLs += try fileManager
                .contentsOfDirectory(at: quarantineDirectory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
        }
        let decoder = JSONDecoder()
        var live = Set<UInt64>()
        for url in payloadURLs {
            guard let bytes = try? Data(contentsOf: url),
                  let batch = try? decoder.decode(HealthBridgeBatchV1.self, from: bytes) else { return }
            for cursor in batch.sync.cursors where cursor.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) {
                guard let observation = try? decoder.decode(
                    DailyProjectionObservation.self, from: Data(cursor.cursorValue.utf8)
                ) else { return }
                live.insert(observation.sequence)
            }
        }
        live.formUnion(openProjectionReservations)
        let kept = zones.filter { live.contains($0.key) }
        guard kept.count != zones.count else { return }
        var pruned = current
        pruned.projectionCalendarZones = kept
        try persistManifest(pruned)
    }
    #endif

    private func requireDirectRetirementAllowed(itemID: String) throws {
        let current = try reconciledManifest().entries.first { $0.id == itemID }
        let hasMailboxBinding = current?.mailboxBinding != nil
        let hasDeliveryState = current?.deliveryState != nil
        let hasEnvelope = try hasEnvelopeArtifact(for: itemID)
        let hasIntent = try loadMailboxEnvelopeFinalizationIntent()?.itemID == itemID
        if hasMailboxBinding || hasDeliveryState || hasEnvelope || hasIntent {
            throw FileOutboxMailboxError.mailboxArtifactsRequireHold
        }
    }

    public func beginClearIntent() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        if clearIntentIsActive { return }
        guard try downgradeReadiness() == .ready else {
            throw FileOutboxMailboxError.mailboxArtifactsRequireHold
        }
        try Data("clear".utf8).write(to: clearIntentURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(to: clearIntentURL, fileManager: fileManager)
    }

    public func clearPendingWhileIntentIsActive() throws -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard clearIntentIsActive else {
            throw FileOutboxClearIntentError.clearIntentRequired
        }
        guard try downgradeReadiness() == .ready else {
            throw FileOutboxMailboxError.mailboxArtifactsRequireHold
        }
        let items = try pendingItems()
        for item in items {
            if fileManager.fileExists(atPath: item.fileURL.path) {
                try fileManager.removeItem(at: item.fileURL)
            }
        }
        _ = try reconciledManifest()
        return items.count
    }

    public func finishClearIntent() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        if fileManager.fileExists(atPath: clearIntentURL.path) {
            try fileManager.removeItem(at: clearIntentURL)
        }
    }

    public func clearPending() throws -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        try beginClearIntent()
        let count = try clearPendingWhileIntentIsActive()
        try finishClearIntent()
        return count
    }

    public func flushPending(
        receiverIdentity: String,
        upload: (FileOutboxItem, Data) async throws -> Void
    ) async throws -> FileOutboxFlushSummary {
        let items = try uploadablePendingItems(for: receiverIdentity)
        var attemptedCount = 0
        var uploadedCount = 0
        var failedItemIDs: [String] = []
        var failedDescriptions: [String] = []

        for item in items {
            try requireUploadAdmission()
            attemptedCount += 1
            do {
                let payload = try Data(contentsOf: item.fileURL)
                try await upload(item, payload)
                try markUploaded(item)
                #if !HEALTH_BRIDGE_MAILBOX_QA
                noteDiagnosticDelivery(itemID: item.id, outcome: .accepted)
                #endif
                uploadedCount += 1
            } catch {
                #if !HEALTH_BRIDGE_MAILBOX_QA
                noteDiagnosticDelivery(itemID: item.id, outcome: error is CancellationError ? .cancelled : .failed)
                #endif
                failedItemIDs.append(item.id)
                failedDescriptions.append(error.localizedDescription)
                break
            }
        }

        return FileOutboxFlushSummary(
            attemptedCount: attemptedCount,
            uploadedCount: uploadedCount,
            failedItemIDs: failedItemIDs,
            failedDescriptions: failedDescriptions
        )
    }

    public func finalizeMailboxEnvelope(
        itemID: String,
        envelope: Data,
        expectedPayloadSHA256: String
    ) throws -> FileOutboxMailboxBindingV1 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try finalizeMailboxEnvelope(
            itemID: itemID,
            envelope: envelope,
            expectedPayloadSHA256: expectedPayloadSHA256,
            stopAfter: nil
        )
    }

    func finalizeMailboxEnvelopeForTesting(
        itemID: String,
        envelope: Data,
        expectedPayloadSHA256: String,
        through boundary: FileOutboxEnvelopeFinalizationBoundary
    ) throws -> FileOutboxMailboxBindingV1 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try finalizeMailboxEnvelope(
            itemID: itemID,
            envelope: envelope,
            expectedPayloadSHA256: expectedPayloadSHA256,
            stopAfter: boundary
        )
    }

    public func mailboxBinding(for itemID: String) throws -> FileOutboxMailboxBindingV1? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard Self.isSafeItemID(itemID) else { return nil }
        return try reconciledManifest().entries.first(where: { $0.id == itemID })?
            .mailboxBinding
    }

    public func deliveryState(for itemID: String) throws -> FileOutboxDeliveryStateV1? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard Self.isSafeItemID(itemID) else { return nil }
        return try reconciledManifest().entries.first(where: { $0.id == itemID })?
            .deliveryState
    }

    func compareAndSetDeliveryState(
        itemID: String,
        expected: FileOutboxDeliveryStateV1?,
        updated: FileOutboxDeliveryStateV1
    ) throws -> FileOutboxDeliveryStateV1 {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireUploadAdmission()
        guard Self.isSafeItemID(itemID), updated.isStructurallyValid else {
            throw FileOutboxMailboxError.invalidDeliveryState
        }
        var manifest = try reconciledManifest()
        guard let index = manifest.entries.firstIndex(where: { $0.id == itemID }) else {
            throw FileOutboxMailboxError.itemNotFound
        }
        let entry = manifest.entries[index]
        guard entry.deliveryState == expected else {
            throw FileOutboxMailboxError.deliveryTransitionConflict
        }
        guard let ownership = updated.ownership else {
            if updated.phase != .collected && updated.phase != .encrypted {
                throw FileOutboxMailboxError.invalidDeliveryState
            }
            manifest.entries[index].deliveryState = updated
            manifest.version = SequenceManifest.mailboxVersion
            try persistManifest(manifest)
            return updated
        }
        guard entry.receiverIdentity == ownership.receiverBindingID else {
            throw FileOutboxMailboxError.deliveryOwnershipMismatch
        }
        if updated.phase != .collected, entry.mailboxBinding == nil {
            throw FileOutboxMailboxError.invalidDeliveryState
        }
        manifest.entries[index].deliveryState = updated
        manifest.version = SequenceManifest.mailboxVersion
        try persistManifest(manifest)
        #if !HEALTH_BRIDGE_MAILBOX_QA
        switch updated.phase {
        case .published, .providerObserved:
            noteDiagnosticDelivery(itemID: itemID, outcome: .mailboxAckPending)
        case .ackVerified, .committedFinalized:
            noteDiagnosticDelivery(itemID: itemID, outcome: .accepted)
        case .retryableFailure:
            noteDiagnosticDelivery(itemID: itemID, outcome: .failed)
        case .terminalFailure:
            noteDiagnosticDelivery(itemID: itemID, outcome: .rejected)
        case .collected, .encrypted:
            break
        }
        #endif
        return updated
    }

    func finalizationRecordReadyForDelivery(
        itemID: String,
        ownership: OutboxDeliveryOwnershipV1
    ) throws -> FileOutboxFinalizationRecord? {
        stateLock.lock()
        defer { stateLock.unlock() }
        let transactions = try loadEnqueueTransactions()
        guard let transactionIndex = transactions.firstIndex(where: {
            $0.entries.contains(where: { $0.id == itemID })
        }) else {
            return nil
        }
        guard transactionIndex == 0 else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        let transaction = transactions[transactionIndex]
        guard let finalizationRecord = transaction.finalizationRecord,
              transaction.entries.allSatisfy({
                  $0.receiverIdentity == ownership.receiverBindingID
              }),
              finalizationRecord.cursorCheckpoint?.receiverIdentity
                == ownership.receiverBindingID || finalizationRecord.cursorCheckpoint == nil,
              transaction.entries.contains(where: { $0.id == itemID }) else {
            return nil
        }
        let manifest = try reconciledManifest()
        let states = Dictionary(
            uniqueKeysWithValues: manifest.entries.compactMap { entry in
                entry.deliveryState.map { (entry.id, $0.phase) }
            }
        )
        guard transaction.entries.allSatisfy({
            states[$0.id] == .ackVerified || states[$0.id] == .committedFinalized
        }) else {
            return nil
        }
        return finalizationRecord
    }

    func finalizeCommittedMailboxDelivery(
        itemID: String,
        expected: FileOutboxDeliveryStateV1,
        committed: FileOutboxDeliveryStateV1,
        fault: (FileOutboxCommittedFinalizationBoundary) throws -> Void = { _ in }
    ) throws -> FileOutboxDeliveryStateV1 {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireUploadAdmission()
        guard expected.phase == .ackVerified,
              committed.phase == .committedFinalized,
              expected.ownership == committed.ownership,
              expected.committedReceipt == committed.committedReceipt else {
            throw FileOutboxMailboxError.invalidDeliveryState
        }
        var manifest = try reconciledManifest()
        guard let index = manifest.entries.firstIndex(where: { $0.id == itemID }) else {
            throw FileOutboxMailboxError.itemNotFound
        }
        if manifest.entries[index].deliveryState == committed {
            try retireCommittedArtifacts(for: manifest.entries[index], fault: fault)
            return committed
        }
        guard manifest.entries[index].deliveryState == expected,
              manifest.entries[index].mailboxBinding != nil else {
            throw FileOutboxMailboxError.deliveryTransitionConflict
        }
        manifest.entries[index].deliveryState = committed
        try persistManifest(manifest)
        try fault(.statePersisted)
        try retireCommittedArtifacts(for: manifest.entries[index], fault: fault)
        return committed
    }

    public func mailboxBoundItemsForAckScanning() throws -> [FileOutboxItem] {
        stateLock.lock()
        defer { stateLock.unlock() }
        if fileManager.fileExists(atPath: mailboxEnvelopeIntentURL.path) {
            throw FileOutboxMailboxError.finalizationConflict
        }
        guard fileManager.fileExists(atPath: sequenceURL.path) else {
            return []
        }
        let bytes = try MailboxRegularFileReader.read(
            sequenceURL,
            maximumBytes: 64 * 1024 * 1024
        )
        let manifest = try JSONDecoder().decode(SequenceManifest.self, from: bytes)
        try Self.validate(manifest)
        return manifest.entries
            .sorted { $0.sequence < $1.sequence }
            .compactMap { entry in
                guard let binding = entry.mailboxBinding else { return nil }
                return FileOutboxItem(
                    id: entry.id,
                    fileURL: finalPayloadURL(for: entry.id),
                    receiverIdentity: entry.receiverIdentity,
                    mailboxBinding: binding,
                    deliveryState: entry.deliveryState
                )
            }
    }

    public func downgradeReadiness() throws -> FileOutboxDowngradeReadiness {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try Self.downgradeReadiness(directory: directory, fileManager: fileManager)
    }

    public static func downgradeReadiness(
        directory: URL,
        fileManager: FileManager = .default
    ) throws -> FileOutboxDowngradeReadiness {
        let manifestURL = directory.appendingPathComponent(sequenceFilename)
        if fileManager.fileExists(atPath: manifestURL.path) {
            let header = try? JSONDecoder().decode(
                ManifestVersion.self,
                from: Data(contentsOf: manifestURL)
            )
            if let header, header.version >= SequenceManifest.mailboxVersion {
                return .hold(.v4Manifest)
            }
        }
        if fileManager.fileExists(
            atPath: directory.appendingPathComponent(mailboxEnvelopeIntentFilename).path
        ) {
            return .hold(.finalizationIntent)
        }
        let children = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        if children.contains(where: { isEnvelopeArtifact($0) }) {
            return .hold(.envelopeArtifact)
        }
        return .ready
    }

    public static func assertReadableByLegacyV3Reader(
        directory: URL,
        fileManager: FileManager = .default
    ) throws {
        let manifestURL = directory.appendingPathComponent(sequenceFilename)
        if fileManager.fileExists(atPath: manifestURL.path) {
            guard let header = try? JSONDecoder().decode(
                ManifestVersion.self,
                from: Data(contentsOf: manifestURL)
            ), header.version <= SequenceManifest.directOnlyVersion else {
                throw FileOutboxMailboxError.legacyReaderCannotOpen
            }
        }
        guard try downgradeReadiness(directory: directory, fileManager: fileManager) == .ready else {
            throw FileOutboxMailboxError.legacyReaderCannotOpen
        }
    }

    private func finalizeMailboxEnvelope(
        itemID: String,
        envelope: Data,
        expectedPayloadSHA256: String,
        stopAfter: FileOutboxEnvelopeFinalizationBoundary?
    ) throws -> FileOutboxMailboxBindingV1 {
        try requireUploadAdmission()
        guard Self.isSafeItemID(itemID), Self.isSHA256(expectedPayloadSHA256) else {
            throw FileOutboxMailboxError.invalidDigest
        }
        var manifest = try reconciledManifest()
        guard let entryIndex = manifest.entries.firstIndex(where: { $0.id == itemID }) else {
            throw FileOutboxMailboxError.itemNotFound
        }
        let payloadURL = finalPayloadURL(for: itemID)
        let payload = try Data(contentsOf: payloadURL)
        let payloadSHA256 = Self.sha256(payload)
        guard payloadSHA256 == expectedPayloadSHA256 else {
            throw FileOutboxMailboxError.payloadDigestMismatch
        }
        let envelopeSHA256 = Self.sha256(envelope)
        let finalURL = finalEnvelopeURL(for: itemID)
        let stagedURL = stagedEnvelopeURL(for: itemID)
        let binding = FileOutboxMailboxBindingV1(
            payloadSHA256: payloadSHA256,
            envelopeSHA256: envelopeSHA256,
            envelopeFilename: finalURL.lastPathComponent
        )
        if let existing = manifest.entries[entryIndex].mailboxBinding {
            guard existing == binding,
                  fileManager.fileExists(atPath: finalURL.path),
                  Self.sha256(try Data(contentsOf: finalURL)) == envelopeSHA256 else {
                throw FileOutboxMailboxError.finalizationConflict
            }
            return existing
        }
        guard !(try hasEnvelopeArtifact(for: itemID)) else {
            throw FileOutboxMailboxError.finalizationConflict
        }

        let intent = MailboxEnvelopeFinalizationIntent(
            version: MailboxEnvelopeFinalizationIntent.currentVersion,
            itemID: itemID,
            payloadSHA256: payloadSHA256,
            envelopeSHA256: envelopeSHA256,
            stagedFilename: stagedURL.lastPathComponent,
            envelopeFilename: finalURL.lastPathComponent
        )
        try persistMailboxEnvelopeFinalizationIntent(intent)
        if stopAfter == .intentPersisted { return binding }

        do {
            try envelope.write(to: stagedURL, options: [.withoutOverwriting])
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain
                && error.code == NSFileWriteFileExistsError {
            throw FileOutboxMailboxError.finalizationConflict
        }
        try Self.applySensitiveFileAttributes(to: stagedURL, fileManager: fileManager)
        if stopAfter == .stagedEnvelopePersisted { return binding }

        guard !fileManager.fileExists(atPath: finalURL.path) else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        try fileManager.moveItem(at: stagedURL, to: finalURL)
        try hardenFinalEnvelope(finalURL)
        if stopAfter == .envelopeFinalized { return binding }

        manifest.entries[entryIndex].mailboxBinding = binding
        manifest.entries[entryIndex].deliveryState = try Self.encryptedDeliveryState(
            manifest.entries[entryIndex].deliveryState
        )
        manifest.version = SequenceManifest.mailboxVersion
        try persistManifest(manifest)
        if stopAfter == .manifestBound { return binding }

        try removeIfExists(mailboxEnvelopeIntentURL)
        return binding
    }

    private func recoverMailboxEnvelopeFinalizationIfNeeded() throws {
        guard let intent = try loadMailboxEnvelopeFinalizationIntent() else { return }
        guard !clearIntentIsActive else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        let loadedManifest = try loadManifest()
        var manifest = loadedManifest ?? .empty
        guard let entryIndex = manifest.entries.firstIndex(where: { $0.id == intent.itemID }) else {
            throw FileOutboxMailboxError.invalidFinalizationIntent
        }
        let payloadURL = finalPayloadURL(for: intent.itemID)
        guard fileManager.fileExists(atPath: payloadURL.path),
              Self.sha256(try Data(contentsOf: payloadURL)) == intent.payloadSHA256 else {
            throw FileOutboxMailboxError.payloadDigestMismatch
        }
        let stagedURL = directory.appendingPathComponent(intent.stagedFilename)
        let finalURL = directory.appendingPathComponent(intent.envelopeFilename)
        let stagedExists = fileManager.fileExists(atPath: stagedURL.path)
        let finalExists = fileManager.fileExists(atPath: finalURL.path)
        guard !(stagedExists && finalExists) else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        if !stagedExists && !finalExists {
            try removeIfExists(mailboxEnvelopeIntentURL)
            return
        }
        if stagedExists {
            guard Self.sha256(try Data(contentsOf: stagedURL)) == intent.envelopeSHA256 else {
                throw FileOutboxMailboxError.finalizationConflict
            }
            try fileManager.moveItem(at: stagedURL, to: finalURL)
        }
        guard Self.sha256(try Data(contentsOf: finalURL)) == intent.envelopeSHA256 else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        try hardenFinalEnvelope(finalURL)
        let binding = FileOutboxMailboxBindingV1(
            payloadSHA256: intent.payloadSHA256,
            envelopeSHA256: intent.envelopeSHA256,
            envelopeFilename: intent.envelopeFilename
        )
        if let existing = manifest.entries[entryIndex].mailboxBinding, existing != binding {
            throw FileOutboxMailboxError.finalizationConflict
        }
        manifest.entries[entryIndex].mailboxBinding = binding
        manifest.entries[entryIndex].deliveryState = try Self.encryptedDeliveryState(
            manifest.entries[entryIndex].deliveryState
        )
        manifest.version = SequenceManifest.mailboxVersion
        try persistManifest(manifest)
        try removeIfExists(mailboxEnvelopeIntentURL)
    }

    private func persistMailboxEnvelopeFinalizationIntent(
        _ intent: MailboxEnvelopeFinalizationIntent
    ) throws {
        try Self.validate(intent)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            try encoder.encode(intent).write(
                to: mailboxEnvelopeIntentURL,
                options: [.withoutOverwriting]
            )
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain
                && error.code == NSFileWriteFileExistsError {
            throw FileOutboxMailboxError.finalizationConflict
        }
        try Self.applySensitiveFileAttributes(
            to: mailboxEnvelopeIntentURL,
            fileManager: fileManager
        )
    }

    private func loadMailboxEnvelopeFinalizationIntent()
        throws -> MailboxEnvelopeFinalizationIntent? {
        guard fileManager.fileExists(atPath: mailboxEnvelopeIntentURL.path) else {
            return nil
        }
        guard let intent = try? JSONDecoder().decode(
            MailboxEnvelopeFinalizationIntent.self,
            from: Data(contentsOf: mailboxEnvelopeIntentURL)
        ) else {
            throw FileOutboxMailboxError.invalidFinalizationIntent
        }
        try Self.validate(intent)
        return intent
    }

    private static func validate(_ intent: MailboxEnvelopeFinalizationIntent) throws {
        guard intent.version == MailboxEnvelopeFinalizationIntent.currentVersion,
              isSafeItemID(intent.itemID),
              isSHA256(intent.payloadSHA256),
              isSHA256(intent.envelopeSHA256),
              intent.stagedFilename == "\(intent.itemID).hbe-staged",
              intent.envelopeFilename == "\(intent.itemID).hbe" else {
            throw FileOutboxMailboxError.invalidFinalizationIntent
        }
    }

    private func validateEnvelopeArtifacts(for manifest: SequenceManifest) throws {
        let children = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        let artifacts = children.filter { Self.isEnvelopeArtifact($0) }
        guard !artifacts.contains(where: { $0.pathExtension == "hbe-staged" }) else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        let expectedFilenames = Set(
            manifest.entries.compactMap { entry in
                entry.deliveryState?.phase == .committedFinalized
                    ? nil
                    : entry.mailboxBinding?.envelopeFilename
            }
        )
        let actualFilenames = Set(artifacts.map(\.lastPathComponent))
        guard expectedFilenames == actualFilenames else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        for entry in manifest.entries {
            if entry.deliveryState?.phase == .committedFinalized { continue }
            guard let binding = entry.mailboxBinding else { continue }
            let payloadURL = finalPayloadURL(for: entry.id)
            let envelopeURL = directory.appendingPathComponent(binding.envelopeFilename)
            guard fileManager.fileExists(atPath: payloadURL.path),
                  fileManager.fileExists(atPath: envelopeURL.path),
                  Self.sha256(try Data(contentsOf: payloadURL)) == binding.payloadSHA256,
                  Self.sha256(try Data(contentsOf: envelopeURL)) == binding.envelopeSHA256 else {
                throw FileOutboxMailboxError.finalizationConflict
            }
            try hardenFinalEnvelope(envelopeURL)
        }
    }

    private func hasEnvelopeArtifact(for itemID: String) throws -> Bool {
        let children = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        return children.contains { fileURL in
            Self.isEnvelopeArtifact(fileURL)
                && (fileURL.lastPathComponent == "\(itemID).hbe"
                    || fileURL.lastPathComponent == "\(itemID).hbe-staged")
        }
    }

    private static func isEnvelopeArtifact(_ fileURL: URL) -> Bool {
        fileURL.pathExtension == "hbe" || fileURL.pathExtension == "hbe-staged"
    }

    private func stagedEnvelopeURL(for itemID: String) -> URL {
        directory.appendingPathComponent(itemID).appendingPathExtension("hbe-staged")
    }

    private func finalEnvelopeURL(for itemID: String) -> URL {
        directory.appendingPathComponent(itemID).appendingPathExtension("hbe")
    }

    private static func encryptedDeliveryState(
        _ state: FileOutboxDeliveryStateV1?
    ) throws -> FileOutboxDeliveryStateV1 {
        guard let state else {
            return .stable(.encrypted, ownership: nil)
        }
        switch state.phase {
        case .collected:
            return .stable(.encrypted, ownership: state.ownership)
        case .encrypted:
            return state
        case .published, .providerObserved, .ackVerified, .committedFinalized,
             .retryableFailure, .terminalFailure:
            throw FileOutboxMailboxError.deliveryTransitionConflict
        }
    }

    private func retireCommittedArtifacts(
        for entry: SequenceEntry,
        fault: (FileOutboxCommittedFinalizationBoundary) throws -> Void
    ) throws {
        guard entry.deliveryState?.phase == .committedFinalized,
              let binding = entry.mailboxBinding,
              binding.envelopeFilename == "\(entry.id).hbe" else {
            throw FileOutboxMailboxError.invalidDeliveryState
        }
        #if !HEALTH_BRIDGE_MAILBOX_QA
        if let identity = entry.receiverIdentity {
            try acknowledgeProjectionPayload(itemID: entry.id, receiverBindingID: identity)
        }
        #endif
        try removeIfExists(finalPayloadURL(for: entry.id))
        try fault(.payloadRetired)
        try removeIfExists(directory.appendingPathComponent(binding.envelopeFilename))
        try fault(.envelopeRetired)
    }

    private func hardenFinalEnvelope(_ fileURL: URL) throws {
        try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        try fileManager.setAttributes([.posixPermissions: 0o400], ofItemAtPath: fileURL.path)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func hardenExistingPayloads() throws {
        for fileURL in try payloadFileURLs() {
            try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        }
    }

    private var sequenceURL: URL {
        directory.appendingPathComponent(Self.sequenceFilename)
    }

    private var clearIntentURL: URL {
        directory.appendingPathComponent(Self.clearIntentFilename)
    }

    private var terminalResetRequestURL: URL {
        directory.appendingPathComponent(Self.terminalResetRequestFilename)
    }

    private var enqueueTransactionURL: URL {
        directory.appendingPathComponent(Self.enqueueTransactionFilename)
    }

    // MARK: Retirements deferred by quarantined windows

    private static let deferredRetirementFilename = ".deferred-retirements"

    private var deferredRetirementURL: URL {
        directory.appendingPathComponent(Self.deferredRetirementFilename)
    }

    /// Peeks the retirements parked for a receiver's lanes. They are applied only when a
    /// later window on that receiver finishes with nothing quarantined.
    func deferredRetirements(receiverIdentity: String) throws -> [String: Int] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try loadDeferredRetirements()[receiverIdentity] ?? [:]
    }

    /// Parks retirements from a window that had a rejected entry. Keeps the larger count
    /// per lane, so a repeated save after a crash is idempotent.
    func deferRetirements(_ retirements: [String: Int], receiverIdentity: String) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !retirements.isEmpty else { return }
        var lanes = try loadDeferredRetirements()
        var lane = lanes[receiverIdentity] ?? [:]
        for (laneKey, count) in retirements {
            lane[laneKey] = max(lane[laneKey] ?? 0, count)
        }
        lanes[receiverIdentity] = lane
        try persistDeferredRetirements(lanes)
    }

    /// Replaces a receiver's parked retirements with what is still unapplied.
    /// An empty map removes the receiver's entry.
    func setDeferredRetirements(_ retirements: [String: Int], receiverIdentity: String) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        var lanes = try loadDeferredRetirements()
        if retirements.isEmpty {
            guard lanes.removeValue(forKey: receiverIdentity) != nil else { return }
        } else {
            lanes[receiverIdentity] = retirements
        }
        try persistDeferredRetirements(lanes)
    }

    /// Drops every parked retirement for a receiver on a full lane reset.
    func clearDeferredRetirements(receiverIdentity: String) throws {
        try setDeferredRetirements([:], receiverIdentity: receiverIdentity)
    }

    private func loadDeferredRetirements() throws -> [String: [String: Int]] {
        guard fileManager.fileExists(atPath: deferredRetirementURL.path) else { return [:] }
        let journal = try JSONDecoder().decode(
            DeferredRetirementJournal.self,
            from: Data(contentsOf: deferredRetirementURL)
        )
        guard journal.version == DeferredRetirementJournal.currentVersion else {
            throw SequenceError.invalidManifest
        }
        return journal.lanes
    }

    private func persistDeferredRetirements(_ lanes: [String: [String: Int]]) throws {
        guard !lanes.isEmpty else {
            try removeIfExists(deferredRetirementURL)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let journal = DeferredRetirementJournal(
            version: DeferredRetirementJournal.currentVersion,
            lanes: lanes
        )
        try encoder.encode(journal).write(to: deferredRetirementURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(to: deferredRetirementURL, fileManager: fileManager)
    }

    private var mailboxEnvelopeIntentURL: URL {
        directory.appendingPathComponent(Self.mailboxEnvelopeIntentFilename)
    }

    private func stagedPayloadURL(for id: String) -> URL {
        directory.appendingPathComponent(id).appendingPathExtension("staged")
    }

    func finalPayloadURL(for id: String) -> URL {
        directory.appendingPathComponent(id).appendingPathExtension("json")
    }

    public func requireUploadAdmission() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        if destructiveRecoveryIsRequested {
            throw FileOutboxClearIntentError.clearInProgress
        }
    }

    private func payloadFileURLs() throws -> [URL] {
        try fileManager
            .contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
    }

    private func payloadID(for fileURL: URL) -> String {
        fileURL.deletingPathExtension().lastPathComponent
    }

    private func prepareEnqueueTransaction(
        _ payloads: [Data],
        receiverIdentity: String,
        cursorCheckpoint: FileOutboxCursorCheckpoint?,
        pendingGenerationRetirements: [String: Int],
        stepsRawAndDailyCoverage: Bool? = nil,
        stagedPayloadCount: Int,
        projectionIndexUpdate: ProjectionIndexUpdate? = nil
    ) throws -> (transaction: EnqueueTransaction, manifest: SequenceManifest) {
        try requireUploadAdmission()
        guard (0 ... payloads.count).contains(stagedPayloadCount) else {
            throw SequenceError.invalidManifest
        }
        var manifest = try reconciledManifest()
        #if !HEALTH_BRIDGE_MAILBOX_QA
        try requireObservationNamespaceCurrent(payloads, manifest: manifest)
        #endif
        // Checked before anything is staged or journaled. A check at commit would leave the
        // journaled transaction behind, and every later replay would fail on it again.
        if let base = projectionIndexUpdate?.baseDigest {
            let current = try Self.projectionIndexDigest(
                intervals: manifest.projectionIntervals ?? [:], repairs: manifest.projectionRepairs ?? [:]
            )
            guard current == base else { throw ProjectionIndexError.staleIndex }
        }
        var transactions = try loadEnqueueTransactions()
        guard pendingGenerationRetirements.allSatisfy({
            !$0.key.isEmpty && $0.value > 0
        }) else {
            throw SequenceError.invalidManifest
        }
        var entries: [SequenceEntry] = []
        for _ in payloads {
            let sequence = manifest.nextSequence
            guard sequence < UInt64.max else { throw SequenceError.exhausted }
            let id = String(
                format: "%020llu-%@",
                sequence,
                UUID().uuidString.lowercased()
            )
            entries.append(
                SequenceEntry(
                    sequence: sequence,
                    id: id,
                    receiverIdentity: receiverIdentity,
                    mailboxBinding: nil,
                    deliveryState: nil
                )
            )
            manifest.nextSequence = sequence + 1
        }
        let transaction = EnqueueTransaction(
            version: EnqueueTransaction.currentVersion,
            entries: entries,
            cursorCheckpoint: cursorCheckpoint,
            pendingGenerationRetirements: pendingGenerationRetirements.isEmpty
                ? nil
                : pendingGenerationRetirements,
            stepsRawAndDailyCoverage: stepsRawAndDailyCoverage,
            directAcknowledgedItemIDs: nil,
            quarantinedItemIDs: nil,
            projectionIndexUpdate: projectionIndexUpdate
        )
        transactions.append(transaction)
        try persistEnqueueTransactions(transactions)
        for (entry, payload) in zip(entries, payloads).prefix(stagedPayloadCount) {
            let stagedURL = stagedPayloadURL(for: entry.id)
            try payload.write(to: stagedURL, options: [.atomic])
            try Self.applySensitiveFileAttributes(
                to: stagedURL,
                fileManager: fileManager
            )
        }
        return (transaction, manifest)
    }

    private func commitEnqueueTransaction(
        _ transaction: EnqueueTransaction,
        manifest initialManifest: SequenceManifest
    ) throws -> [FileOutboxItem] {
        guard transaction.version == EnqueueTransaction.currentVersion,
              !transaction.entries.isEmpty else {
            throw SequenceError.invalidManifest
        }
        var manifest = initialManifest
        var knownIDs = Set(manifest.entries.map(\.id))
        let directAcknowledgedIDs = transaction.directAcknowledgedIDs
        for entry in transaction.entries {
            guard entry.sequence < UInt64.max else {
                throw SequenceError.exhausted
            }
            manifest.nextSequence = max(manifest.nextSequence, entry.sequence + 1)
            if directAcknowledgedIDs.contains(entry.id) {
                try removeIfExists(stagedPayloadURL(for: entry.id))
                try removeIfExists(finalPayloadURL(for: entry.id))
                manifest.entries.removeAll { $0.id == entry.id }
                knownIDs.remove(entry.id)
                continue
            }
            let stagedURL = stagedPayloadURL(for: entry.id)
            let finalURL = finalPayloadURL(for: entry.id)
            let existing = manifest.entries.first { $0.id == entry.id }
            if fileManager.fileExists(atPath: stagedURL.path) {
                try Self.applySensitiveFileAttributes(
                    to: stagedURL,
                    fileManager: fileManager
                )
                if fileManager.fileExists(atPath: finalURL.path) {
                    try fileManager.removeItem(at: stagedURL)
                } else {
                    try fileManager.moveItem(at: stagedURL, to: finalURL)
                }
            }
            guard fileManager.fileExists(atPath: finalURL.path)
                || existing?.deliveryState?.phase == .committedFinalized else {
                throw SequenceError.invalidManifest
            }
            if fileManager.fileExists(atPath: finalURL.path) {
                try Self.applySensitiveFileAttributes(
                    to: finalURL,
                    fileManager: fileManager
                )
            }
            if knownIDs.insert(entry.id).inserted {
                manifest.entries.append(entry)
            }
        }
        if let update = transaction.projectionIndexUpdate {
            manifest.projectionIntervals = update.intervals
            manifest.projectionRepairs = update.repairs
        }
        try persistManifest(manifest)
        if transaction.finalizationRecord == nil {
            try removeEnqueueTransaction(transaction)
        }
        return transaction.entries
            .filter { !directAcknowledgedIDs.contains($0.id) }
            .map { entry in
            FileOutboxItem(
                id: entry.id,
                fileURL: finalPayloadURL(for: entry.id),
                receiverIdentity: entry.receiverIdentity,
                mailboxBinding: entry.mailboxBinding,
                deliveryState: entry.deliveryState
            )
        }
    }

    private func persistEnqueueTransactions(
        _ transactions: [EnqueueTransaction]
    ) throws {
        guard !transactions.isEmpty else {
            try removeIfExists(enqueueTransactionURL)
            return
        }
        try validateEnqueueTransactions(transactions)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let journal = EnqueueTransactionJournal(
            version: EnqueueTransactionJournal.currentVersion,
            transactions: transactions
        )
        try encoder.encode(journal).write(
            to: enqueueTransactionURL,
            options: [.atomic]
        )
        try Self.applySensitiveFileAttributes(
            to: enqueueTransactionURL,
            fileManager: fileManager
        )
    }

    private func loadEnqueueTransactions() throws -> [EnqueueTransaction] {
        guard fileManager.fileExists(atPath: enqueueTransactionURL.path) else {
            return []
        }
        let data = try Data(contentsOf: enqueueTransactionURL)
        let decoder = JSONDecoder()
        let transactions: [EnqueueTransaction]
        if let journal = try? decoder.decode(EnqueueTransactionJournal.self, from: data) {
            guard journal.version == EnqueueTransactionJournal.currentVersion else {
                throw SequenceError.invalidManifest
            }
            transactions = journal.transactions
        } else {
            transactions = [try decoder.decode(EnqueueTransaction.self, from: data)]
        }
        try validateEnqueueTransactions(transactions)
        return transactions
    }

    private func validateEnqueueTransactions(
        _ transactions: [EnqueueTransaction]
    ) throws {
        guard !transactions.isEmpty else {
            throw SequenceError.invalidManifest
        }
        var allEntryIDs: Set<String> = []
        var allSequences: Set<UInt64> = []
        var previousLastSequence: UInt64?
        for transaction in transactions {
            let entryIDs = Set(transaction.entries.map(\.id))
            let sequences = Set(transaction.entries.map(\.sequence))
            let acknowledgedIDs = transaction.directAcknowledgedIDs
            guard transaction.version == EnqueueTransaction.currentVersion,
                  !transaction.entries.isEmpty,
                  entryIDs.count == transaction.entries.count,
                  sequences.count == transaction.entries.count,
                  acknowledgedIDs.isSubset(of: entryIDs),
                  transaction.pendingGenerationRetirements?.allSatisfy({
                      !$0.key.isEmpty && $0.value > 0
                  }) != false,
                  acknowledgedIDs.isEmpty || transaction.finalizationRecord != nil,
                  allEntryIDs.isDisjoint(with: entryIDs),
                  allSequences.isDisjoint(with: sequences),
                  transaction.entries.map(\.sequence) == transaction.entries.map(\.sequence).sorted(),
                  previousLastSequence.map({ $0 < transaction.entries[0].sequence }) != false else {
                throw SequenceError.invalidManifest
            }
            allEntryIDs.formUnion(entryIDs)
            allSequences.formUnion(sequences)
            previousLastSequence = transaction.entries.last?.sequence
        }
    }

    private func removeEnqueueTransaction(_ transaction: EnqueueTransaction) throws {
        var transactions = try loadEnqueueTransactions()
        guard let index = transactions.firstIndex(of: transaction) else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        transactions.remove(at: index)
        try persistEnqueueTransactions(transactions)
    }

    private func recoverEnqueueTransactionsIfNeeded() throws {
        let transactions = try loadEnqueueTransactions()
        for transaction in transactions {
            let loadedManifest = try loadManifest()
            var manifest = loadedManifest ?? .empty
            try Self.validate(manifest)
            let manifestEntries = Dictionary(
                uniqueKeysWithValues: manifest.entries.map { ($0.id, $0) }
            )
            let allPayloadsAreRecoverable = !clearIntentIsActive
                && transaction.entries.allSatisfy { entry in
                    transaction.directAcknowledgedIDs.contains(entry.id)
                        || fileManager.fileExists(atPath: stagedPayloadURL(for: entry.id).path)
                        || fileManager.fileExists(atPath: finalPayloadURL(for: entry.id).path)
                        || manifestEntries[entry.id]?.deliveryState?.phase == .committedFinalized
                }
            if allPayloadsAreRecoverable {
                _ = try commitEnqueueTransaction(transaction, manifest: manifest)
                continue
            }
            if !transaction.directAcknowledgedIDs.isEmpty
                || transaction.entries.contains(where: {
                manifestEntries[$0.id]?.deliveryState?.phase == .committedFinalized
            }) {
                throw FileOutboxCursorCheckpointError.pendingCommit
            }

            let transactionIDs = Set(transaction.entries.map(\.id))
            for entry in transaction.entries {
                try removeIfExists(stagedPayloadURL(for: entry.id))
                try removeIfExists(finalPayloadURL(for: entry.id))
            }
            manifest.entries.removeAll { transactionIDs.contains($0.id) }
            if manifest != loadedManifest {
                try persistManifest(manifest)
            }
            try removeEnqueueTransaction(transaction)
        }
    }

    private func removeIfExists(_ fileURL: URL) throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        try fileManager.removeItem(at: fileURL)
    }

    private func reconciledManifest() throws -> SequenceManifest {
        try recoverEnqueueTransactionsIfNeeded()
        let loadedManifest = try loadManifest()
        var manifest = loadedManifest ?? .empty
        try Self.validate(manifest)
        if manifest.version < SequenceManifest.directOnlyVersion {
            manifest.version = SequenceManifest.directOnlyVersion
        }
        if manifest.version == SequenceManifest.mailboxVersion {
            for index in manifest.entries.indices
                where manifest.entries[index].deliveryState == nil {
                manifest.entries[index].deliveryState = .stable(
                    manifest.entries[index].mailboxBinding == nil ? .collected : .encrypted,
                    ownership: nil
                )
            }
        }
        for entry in manifest.entries
            where entry.deliveryState?.phase == .committedFinalized {
            try retireCommittedArtifacts(for: entry, fault: { _ in })
        }
        if let acknowledged = try loadManifest() {
            manifest.projectionRepairs = acknowledged.projectionRepairs
            manifest.projectionHistory = acknowledged.projectionHistory
            manifest.projectionCompleted = acknowledged.projectionCompleted
        }
        let payloadURLs = try payloadFileURLs()
        let payloadIDs = Set(payloadURLs.map(payloadID))

        if manifest.entries.contains(where: {
            !payloadIDs.contains($0.id)
                && $0.deliveryState?.phase != .committedFinalized
                && ($0.mailboxBinding != nil || $0.deliveryState != nil)
        }) {
            throw FileOutboxMailboxError.finalizationConflict
        }
        manifest.entries.removeAll {
            $0.mailboxBinding == nil
                && $0.deliveryState == nil
                && !payloadIDs.contains($0.id)
        }
        let knownIDs = Set(manifest.entries.map(\.id))
        let orphanIDs = try payloadURLs
            .map { fileURL -> OrphanPayload in
                let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
                let modificationDate = attributes[.modificationDate] as? Date
                    ?? attributes[.creationDate] as? Date
                    ?? .distantPast
                return OrphanPayload(
                    id: payloadID(for: fileURL),
                    modificationDate: modificationDate
                )
            }
            .filter { !knownIDs.contains($0.id) }
            .sorted { lhs, rhs in
                if lhs.modificationDate == rhs.modificationDate {
                    return lhs.id < rhs.id
                }
                return lhs.modificationDate < rhs.modificationDate
            }
            .map(\.id)

        for id in orphanIDs {
            let sequence = manifest.nextSequence
            guard sequence < UInt64.max else { throw SequenceError.exhausted }
            manifest.entries.append(
                SequenceEntry(
                    sequence: sequence,
                    id: id,
                    receiverIdentity: nil,
                    mailboxBinding: nil,
                    deliveryState: manifest.version == SequenceManifest.mailboxVersion
                        ? .stable(.collected, ownership: nil)
                        : nil
                )
            )
            manifest.nextSequence = sequence + 1
        }

        try Self.validate(manifest)
        try validateEnvelopeArtifacts(for: manifest)
        if manifest != loadedManifest {
            try persistManifest(manifest)
        }
        return manifest
    }

    private func loadManifest() throws -> SequenceManifest? {
        guard fileManager.fileExists(atPath: sequenceURL.path) else { return nil }
        let manifest = try JSONDecoder().decode(
            SequenceManifest.self,
            from: Data(contentsOf: sequenceURL)
        )
        try Self.validate(manifest)
        try Self.applySensitiveFileAttributes(to: sequenceURL, fileManager: fileManager)
        return manifest
    }

    #if !HEALTH_BRIDGE_MAILBOX_QA
    /// Refuses a payload whose daily projection observation was issued under a namespace the outbox no longer holds.
    /// Called under stateLock from prepareEnqueueTransaction, so the check and the manifest write are atomic.
    /// Needed at enqueue: prepareProjectionRawBatches checks the namespace only when the order is reserved, so a clear
    /// between reserve and enqueue would otherwise enqueue stale observations. Not compiled in the QA target.
    private func requireObservationNamespaceCurrent(_ payloads: [Data], manifest: SequenceManifest) throws {
        let marker = Data("daily_projection_observation:".utf8)
        let decoder = JSONDecoder()
        for payload in payloads where payload.range(of: marker) != nil {
            // Fail closed: a payload that carries the observation marker must decode, or it is refused.
            let batch = try decoder.decode(HealthBridgeBatchV1.self, from: payload)
            for cursor in batch.sync.cursors where cursor.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) {
                let observation = try decoder.decode(
                    DailyProjectionObservation.self, from: Data(cursor.cursorValue.utf8)
                )
                guard let current = manifest.observationNamespace, observation.namespace == current else {
                    throw DailyProjectionObservationGenerationError.stale
                }
            }
        }
    }
    #endif

    private func persistManifest(_ manifest: SequenceManifest) throws {
        try Self.validate(manifest)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(to: sequenceURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(to: sequenceURL, fileManager: fileManager)
    }

    private static func validate(_ manifest: SequenceManifest) throws {
        let ids = manifest.entries.map(\.id)
        let sequences = manifest.entries.map(\.sequence)
        let mailboxBindings = manifest.entries.compactMap(\.mailboxBinding)
        let deliveryStates = manifest.entries.compactMap(\.deliveryState)
        guard (1 ... SequenceManifest.mailboxVersion).contains(manifest.version),
              manifest.nextSequence > 0,
              ids.allSatisfy(isSafeItemID),
              Set(ids).count == ids.count,
              Set(sequences).count == sequences.count,
              sequences.allSatisfy({ $0 > 0 }),
              (sequences.max().map { manifest.nextSequence > $0 } ?? true),
              (manifest.version == SequenceManifest.mailboxVersion
                  ? !mailboxBindings.isEmpty || !deliveryStates.isEmpty
                  : mailboxBindings.isEmpty && deliveryStates.isEmpty),
              manifest.entries.allSatisfy({ entry in
                  let bindingIsValid = entry.mailboxBinding.map { binding in
                      isSHA256(binding.payloadSHA256)
                      && isSHA256(binding.envelopeSHA256)
                      && binding.envelopeFilename == "\(entry.id).hbe"
                  } ?? true
                  return bindingIsValid && deliveryStateIsValid(for: entry)
              }) else {
            throw SequenceError.invalidManifest
        }
    }

    private static func deliveryStateIsValid(for entry: SequenceEntry) -> Bool {
        guard let state = entry.deliveryState else { return true }
        guard state.isStructurallyValid,
              state.ownership?.receiverBindingID == entry.receiverIdentity
                || state.ownership == nil else {
            return false
        }
        switch state.phase {
        case .collected:
            return entry.mailboxBinding == nil
        case .encrypted, .published, .providerObserved, .ackVerified,
             .committedFinalized, .retryableFailure, .terminalFailure:
            return entry.mailboxBinding != nil
        }
    }

    private static func hasSameCollectionIdentity(
        _ lhs: SequenceEntry,
        _ rhs: SequenceEntry
    ) -> Bool {
        lhs.id == rhs.id
            && lhs.sequence == rhs.sequence
            && lhs.receiverIdentity == rhs.receiverIdentity
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    private static func isSafeItemID(_ id: String) -> Bool {
        !id.isEmpty && id == URL(fileURLWithPath: id).lastPathComponent
    }

    private static func isLegacyHashedReceiverIdentity(_ identity: String) -> Bool {
        identity.utf8.count == 64 && identity.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    private static func legacyReceiverIdentity(
        receiverURLString: String,
        bearerToken: String
    ) -> String {
        let material = Data("\(receiverURLString)\u{0}\(bearerToken)".utf8)
        return SHA256.hash(data: material)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func applySensitiveFileAttributes(to url: URL, fileManager: FileManager) throws {
        let existingResourceValues = try url.resourceValues(
            forKeys: [.isExcludedFromBackupKey]
        )
        if existingResourceValues.isExcludedFromBackup != true {
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            var mutableURL = url
            try mutableURL.setResourceValues(resourceValues)
        }

        #if os(iOS)
        let existingAttributes = try fileManager.attributesOfItem(atPath: url.path)
        if existingAttributes[.protectionKey] as? FileProtectionType
            != .completeUntilFirstUserAuthentication {
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        }
        #endif
    }
}

#if !HEALTH_BRIDGE_MAILBOX_QA
public protocol SyncCursorStoring {
    func cursorValue(receiverBindingID: String, sourceKey: String, cursorKind: String) throws -> String?
    func saveCursorValue(
        _ cursorValue: String,
        receiverBindingID: String,
        sourceKey: String,
        cursorKind: String
    ) throws
}

public enum FileSyncCursorStoreError: Error, Equatable {
    case invalidData
}

public final class CoreLaneUploadProofStore {
    public enum Lane: String, CaseIterable, Sendable {
        case steps
        case workouts
    }

    private let userDefaults: UserDefaults
    private let keyPrefix = "coreLaneUploadedRecords"
    private let versionedKeyPrefix = "coreLaneUploadedRecords.receiver_binding_v1"

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        for key in userDefaults.dictionaryRepresentation().keys
            where key.hasPrefix("\(keyPrefix).") && !key.hasPrefix("\(versionedKeyPrefix).") {
            userDefaults.removeObject(forKey: key)
        }
    }

    public func hasUploadedRecords(lane: Lane, receiverBindingID: String) -> Bool {
        userDefaults.bool(forKey: key(for: lane, receiverBindingID: receiverBindingID))
    }

    public func markUploadedRecords(lane: Lane, receiverBindingID: String) {
        userDefaults.set(true, forKey: key(for: lane, receiverBindingID: receiverBindingID))
    }

    public func resetAll() {
        for key in userDefaults.dictionaryRepresentation().keys where key.hasPrefix("\(keyPrefix).") {
            userDefaults.removeObject(forKey: key)
        }
    }

    private func key(for lane: Lane, receiverBindingID: String) -> String {
        "\(versionedKeyPrefix).\(receiverBindingID).\(lane.rawValue)"
    }
}

public final class FileSyncCursorStore: SyncCursorStoring {
    private static let versionedKeyPrefix = "receiver_binding_v1#"

    public let fileURL: URL
    private let fileManager: FileManager

    public init(fileURL: URL, fileManager: FileManager = .default) throws {
        self.fileURL = fileURL
        self.fileManager = fileManager
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.applySensitiveFileAttributes(to: directory, fileManager: fileManager)
        if !fileManager.fileExists(atPath: fileURL.path) {
            try Data("{}".utf8).write(to: fileURL, options: [.atomic])
        }
        try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        try discardLegacyUnscopedValues()
    }

    public static func replaceWithEmptyStore(
        fileURL: URL,
        fileManager: FileManager = .default
    ) throws -> FileSyncCursorStore {
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try applySensitiveFileAttributes(to: directory, fileManager: fileManager)
        try Data("{}".utf8).write(to: fileURL, options: [.atomic])
        try applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        return try FileSyncCursorStore(fileURL: fileURL, fileManager: fileManager)
    }

    public func cursorValue(
        receiverBindingID: String,
        sourceKey: String,
        cursorKind: String
    ) throws -> String? {
        try loadAll()[Self.key(
            receiverBindingID: receiverBindingID,
            sourceKey: sourceKey,
            cursorKind: cursorKind
        )]
    }

    public func saveCursorValue(
        _ cursorValue: String,
        receiverBindingID: String,
        sourceKey: String,
        cursorKind: String
    ) throws {
        var cursors = try loadAll()
        cursors[Self.key(
            receiverBindingID: receiverBindingID,
            sourceKey: sourceKey,
            cursorKind: cursorKind
        )] = cursorValue
        try persist(cursors)
    }

    public func validateReadableAndWritable() throws {
        _ = try loadAll()
        let probeURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".cursor-probe-\(UUID().uuidString.lowercased())")
        defer { try? fileManager.removeItem(at: probeURL) }
        try Data("{}".utf8).write(to: probeURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(to: probeURL, fileManager: fileManager)
    }

    public func resetAll() throws {
        try persist([:])
    }

    private func loadAll() throws -> [String: String] {
        let data = try Data(contentsOf: fileURL)
        guard !data.isEmpty else { throw FileSyncCursorStoreError.invalidData }
        do {
            return try JSONDecoder().decode([String: String].self, from: data)
        } catch {
            throw FileSyncCursorStoreError.invalidData
        }
    }

    private func discardLegacyUnscopedValues() throws {
        let cursors = try loadAll()
        let scoped = cursors.filter { $0.key.hasPrefix(Self.versionedKeyPrefix) }
        if scoped.count != cursors.count {
            try persist(scoped)
        }
    }

    private func persist(_ cursors: [String: String]) throws {
        let data = try JSONEncoder().encode(cursors)
        try data.write(to: fileURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
    }

    private static func key(receiverBindingID: String, sourceKey: String, cursorKind: String) -> String {
        "\(versionedKeyPrefix)\(receiverBindingID)#\(sourceKey)#\(cursorKind)"
    }

    private static func applySensitiveFileAttributes(to url: URL, fileManager: FileManager) throws {
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(resourceValues)

        #if os(iOS)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }
}

public struct SleepSyncPendingTransition: Codable, Equatable, Sendable {
    public let id: String
    public let payload: Data
    public let manifest: SleepSyncManifest
    public let receiverBindingID: String
    public let connectionGeneration: String
    public let outboxItemID: String?
    public let rejectedMinimumResetEpoch: UInt64?

    public init(
        id: String = UUID().uuidString.lowercased(),
        payload: Data,
        manifest: SleepSyncManifest,
        receiverBindingID: String,
        connectionGeneration: String,
        outboxItemID: String? = nil,
        rejectedMinimumResetEpoch: UInt64? = nil
    ) {
        self.id = id
        self.payload = payload
        self.manifest = manifest
        self.receiverBindingID = receiverBindingID
        self.connectionGeneration = connectionGeneration
        self.outboxItemID = outboxItemID
        self.rejectedMinimumResetEpoch = rejectedMinimumResetEpoch
    }

    public func assigningOutboxItemID(_ outboxItemID: String) -> SleepSyncPendingTransition {
        SleepSyncPendingTransition(
            id: id,
            payload: payload,
            manifest: manifest,
            receiverBindingID: receiverBindingID,
            connectionGeneration: connectionGeneration,
            outboxItemID: outboxItemID,
            rejectedMinimumResetEpoch: rejectedMinimumResetEpoch
        )
    }

    public func markingRejected(
        minimumResetEpoch: UInt64
    ) -> SleepSyncPendingTransition {
        SleepSyncPendingTransition(
            id: id,
            payload: payload,
            manifest: manifest,
            receiverBindingID: receiverBindingID,
            connectionGeneration: connectionGeneration,
            outboxItemID: outboxItemID,
            rejectedMinimumResetEpoch: minimumResetEpoch
        )
    }
}

public protocol SleepSyncManifestStoring {
    func loadManifest() throws -> SleepSyncManifest?
    func saveManifest(_ manifest: SleepSyncManifest) throws
    func loadPendingTransition() throws -> SleepSyncPendingTransition?
    func savePendingTransition(_ transition: SleepSyncPendingTransition) throws
    func clearPendingTransition(id: String) throws
    func resetSynchronizationState() throws
}

public final class FileSleepSyncManifestStore: SleepSyncManifestStoring {
    private let fileURL: URL
    private let pendingTransitionFileURL: URL
    private let fileManager: FileManager

    public init(fileURL: URL, fileManager: FileManager = .default) throws {
        self.fileURL = fileURL
        self.pendingTransitionFileURL = fileURL.appendingPathExtension("pending")
        self.fileManager = fileManager
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.applySensitiveFileAttributes(
            to: directory,
            permissions: 0o700,
            fileManager: fileManager
        )
        if fileManager.fileExists(atPath: fileURL.path) {
            try Self.applySensitiveFileAttributes(
                to: fileURL,
                permissions: 0o600,
                fileManager: fileManager
            )
        }
        if fileManager.fileExists(atPath: pendingTransitionFileURL.path) {
            try Self.applySensitiveFileAttributes(
                to: pendingTransitionFileURL,
                permissions: 0o600,
                fileManager: fileManager
            )
        }
    }

    public func loadManifest() throws -> SleepSyncManifest? {
        guard fileManager.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode(SleepSyncManifest.self, from: data)
    }

    public func saveManifest(_ manifest: SleepSyncManifest) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(manifest)
        try data.write(to: fileURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(
            to: fileURL,
            permissions: 0o600,
            fileManager: fileManager
        )
    }

    public func loadPendingTransition() throws -> SleepSyncPendingTransition? {
        guard fileManager.fileExists(atPath: pendingTransitionFileURL.path) else { return nil }
        let data = try Data(contentsOf: pendingTransitionFileURL)
        return try JSONDecoder().decode(SleepSyncPendingTransition.self, from: data)
    }

    public func savePendingTransition(_ transition: SleepSyncPendingTransition) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(transition)
        try data.write(to: pendingTransitionFileURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(
            to: pendingTransitionFileURL,
            permissions: 0o600,
            fileManager: fileManager
        )
    }

    public func clearPendingTransition(id: String) throws {
        guard let pending = try loadPendingTransition() else { return }
        guard pending.id == id else {
            throw CocoaError(.fileWriteFileExists)
        }
        try fileManager.removeItem(at: pendingTransitionFileURL)
    }

    public func resetSynchronizationState() throws {
        if fileManager.fileExists(atPath: fileURL.path) {
            try fileManager.removeItem(at: fileURL)
        }
        if fileManager.fileExists(atPath: pendingTransitionFileURL.path) {
            try fileManager.removeItem(at: pendingTransitionFileURL)
        }
        // A full lane reset drops retirements parked by rejected windows as well.
        // This store is not the outbox, so it names the parked-retirement file itself.
        let deferredRetirementURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".deferred-retirements")
        if fileManager.fileExists(atPath: deferredRetirementURL.path) {
            try fileManager.removeItem(at: deferredRetirementURL)
        }
    }

    private static func applySensitiveFileAttributes(
        to url: URL,
        permissions: Int,
        fileManager: FileManager
    ) throws {
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(resourceValues)
        try fileManager.setAttributes(
            [.posixPermissions: permissions],
            ofItemAtPath: url.path
        )

        #if os(iOS)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }
}

public protocol ReceiverTokenStoring {
    func loadToken() throws -> String
    func saveToken(_ token: String) throws
}

public enum SleepResetEpochStoreError: Error, Equatable {
    case invalidStoredEpoch
    case exhausted
}

public final class SleepResetEpochStore {
    private let tokenStore: ReceiverTokenStoring
    private let epochFloorProvider: @Sendable () -> UInt64

    public init(
        tokenStore: ReceiverTokenStoring = KeychainReceiverTokenStore(
            service: "dev.healthbridge.companion",
            account: "sleep-reset-epoch"
        ),
        epochFloorProvider: @escaping @Sendable () -> UInt64 = {
            UInt64(Date().timeIntervalSince1970 * 1_000)
        }
    ) {
        self.tokenStore = tokenStore
        self.epochFloorProvider = epochFloorProvider
    }

    public func reserveEpoch(after minimumEpoch: UInt64 = 0) throws -> UInt64 {
        let stored = try tokenStore.loadToken()
        let currentEpoch: UInt64
        if stored.isEmpty {
            currentEpoch = 0
        } else if let parsed = UInt64(stored) {
            currentEpoch = parsed
        } else {
            throw SleepResetEpochStoreError.invalidStoredEpoch
        }
        let durableFloor = max(currentEpoch, minimumEpoch)
        guard durableFloor < UInt64.max else {
            throw SleepResetEpochStoreError.exhausted
        }
        let next = max(durableFloor + 1, epochFloorProvider())
        try tokenStore.saveToken(String(next))
        return next
    }
}

public enum SleepBaselineRejectionRecoveryError: Error, Equatable {
    case missingPendingTransition
    case mismatchedOutboxItem
}

public enum SleepBaselineRejectionRecovery {
    public static func recover(
        itemID: String,
        minimumResetEpoch: UInt64,
        outbox: FileOutbox,
        manifestStore: SleepSyncManifestStoring,
        epochStore: SleepResetEpochStore
    ) throws {
        guard var pendingTransition = try manifestStore.loadPendingTransition() else {
            throw SleepBaselineRejectionRecoveryError.missingPendingTransition
        }
        var matchingItems = try matchingOutboxItems(
            pendingTransition,
            in: outbox
        )
        guard itemID.isEmpty
            || pendingTransition.outboxItemID == itemID
            || matchingItems.contains(where: { $0.id == itemID }) else {
            throw SleepBaselineRejectionRecoveryError.mismatchedOutboxItem
        }
        if pendingTransition.outboxItemID == nil,
           let rejectedItem = matchingItems.first(where: { $0.id == itemID }) {
            pendingTransition = pendingTransition.assigningOutboxItemID(rejectedItem.id)
        }
        let rejectedTransition = pendingTransition.markingRejected(
            minimumResetEpoch: max(
                minimumResetEpoch,
                pendingTransition.rejectedMinimumResetEpoch ?? 0
            )
        )
        try manifestStore.savePendingTransition(rejectedTransition)
        _ = try epochStore.reserveEpoch(
            after: rejectedTransition.rejectedMinimumResetEpoch ?? 0
        )
        matchingItems = try matchingOutboxItems(rejectedTransition, in: outbox)
        for item in matchingItems {
            try outbox.markUploaded(item)
            #if !HEALTH_BRIDGE_MAILBOX_QA
            outbox.noteDiagnosticDelivery(itemID: item.id, outcome: .rejected)
            #endif
        }
        try manifestStore.resetSynchronizationState()
    }

    private static func matchingOutboxItems(
        _ pendingTransition: SleepSyncPendingTransition,
        in outbox: FileOutbox
    ) throws -> [FileOutboxItem] {
        try outbox.pendingItems().filter { item in
            if item.id == pendingTransition.outboxItemID {
                return true
            }
            guard item.receiverIdentity == pendingTransition.receiverBindingID else {
                return false
            }
            return try Data(contentsOf: item.fileURL) == pendingTransition.payload
        }
    }
}

public enum KeychainReceiverTokenStoreError: Error, Equatable, LocalizedError {
    case unavailable
    case invalidData
    case unexpectedStatus(Int32)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            "Keychain is not available on this platform."
        case .invalidData:
            "Keychain item data is missing or invalid."
        case .unexpectedStatus(let status):
            "Keychain operation failed with status \(status)."
        }
    }
}

public final class KeychainReceiverTokenStore: ReceiverTokenStoring {
    private let service: String
    private let account: String

    public init(service: String = HealthBridgeAppIdentity.keychainServiceName, account: String = "bearer-token") {
        self.service = service
        self.account = account
    }

    static func decodeTokenData(_ data: Data?) throws -> String {
        guard let data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else {
            throw KeychainReceiverTokenStoreError.invalidData
        }
        return token
    }

    public func loadToken() throws -> String {
        #if canImport(Security)
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return ""
        }
        guard status == errSecSuccess else {
            throw KeychainReceiverTokenStoreError.unexpectedStatus(status)
        }
        return try Self.decodeTokenData(item as? Data)
        #else
        throw KeychainReceiverTokenStoreError.unavailable
        #endif
    }

    public func saveToken(_ token: String) throws {
        #if canImport(Security)
        let data = Data(token.utf8)
        var query = baseQuery()
        if token.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                throw KeychainReceiverTokenStoreError.unexpectedStatus(status)
            }
            return
        }

        let updateStatus = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainReceiverTokenStoreError.unexpectedStatus(updateStatus)
        }

        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(query as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainReceiverTokenStoreError.unexpectedStatus(addStatus)
        }
        #else
        throw KeychainReceiverTokenStoreError.unavailable
        #endif
    }

    #if canImport(Security)
    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
    #endif
}

public struct ReceiverPendingPairing: Codable, Equatable, Sendable {
    public let label: String
    public let receiverURLString: String
    public let redeemURLString: String
    public let invitationSecret: String?
    public let invitationCode: String?
    public let installationID: String
    public let deviceCredential: String
    public let platform: String
    public let transport: ReceiverPairingTransport
    public let destinationReviewAccepted: Bool

    public init(
        label: String,
        receiverURLString: String,
        redeemURLString: String,
        invitationSecret: String?,
        invitationCode: String?,
        installationID: String,
        deviceCredential: String,
        platform: String,
        transport: ReceiverPairingTransport = .direct,
        destinationReviewAccepted: Bool = false
    ) {
        self.label = label
        self.receiverURLString = receiverURLString
        self.redeemURLString = redeemURLString
        self.invitationSecret = invitationSecret
        self.invitationCode = invitationCode
        self.installationID = installationID
        self.deviceCredential = deviceCredential
        self.platform = platform
        self.transport = transport
        self.destinationReviewAccepted = destinationReviewAccepted
    }

    private enum CodingKeys: String, CodingKey {
        case label
        case receiverURLString
        case redeemURLString
        case invitationSecret
        case invitationCode
        case installationID
        case deviceCredential
        case platform
        case transport
        case mailboxProtocolVersion
        case destinationReviewAccepted
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        label = try container.decode(String.self, forKey: .label)
        receiverURLString = try container.decode(String.self, forKey: .receiverURLString)
        redeemURLString = try container.decode(String.self, forKey: .redeemURLString)
        invitationSecret = try container.decodeIfPresent(String.self, forKey: .invitationSecret)
        invitationCode = try container.decodeIfPresent(String.self, forKey: .invitationCode)
        installationID = try container.decode(String.self, forKey: .installationID)
        deviceCredential = try container.decode(String.self, forKey: .deviceCredential)
        platform = try container.decode(String.self, forKey: .platform)
        let decodedTransport = try container.decodeIfPresent(
            ReceiverPairingTransport.self,
            forKey: .transport
        )
        let legacyMailboxProtocolVersion = try container.decodeIfPresent(
            Int.self,
            forKey: .mailboxProtocolVersion
        )
        switch (decodedTransport, legacyMailboxProtocolVersion) {
        case (.some(.direct), nil), (nil, nil):
            transport = .direct
        case (.some(.mailbox), nil), (.some(.mailbox), 1):
            transport = .mailbox
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .transport,
                in: container,
                debugDescription: "Pending pairing transport is inconsistent."
            )
        }
        destinationReviewAccepted = try container.decodeIfPresent(
            Bool.self,
            forKey: .destinationReviewAccepted
        ) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(receiverURLString, forKey: .receiverURLString)
        try container.encode(redeemURLString, forKey: .redeemURLString)
        try container.encodeIfPresent(invitationSecret, forKey: .invitationSecret)
        try container.encodeIfPresent(invitationCode, forKey: .invitationCode)
        try container.encode(installationID, forKey: .installationID)
        try container.encode(deviceCredential, forKey: .deviceCredential)
        try container.encode(platform, forKey: .platform)
        try container.encode(transport, forKey: .transport)
        try container.encode(destinationReviewAccepted, forKey: .destinationReviewAccepted)
        if transport == .mailbox {
            try container.encode(1, forKey: .mailboxProtocolVersion)
        }
    }

    func matches(
        receiverURLString: String,
        redeemURLString: String,
        invitationSecret: String?,
        invitationCode: String?,
        transport: ReceiverPairingTransport = .direct
    ) -> Bool {
        self.receiverURLString == receiverURLString
            && self.redeemURLString == redeemURLString
            && self.invitationSecret == invitationSecret
            && self.invitationCode == invitationCode
            && self.transport == transport
            && platform == "ios"
    }
}

public enum ReceiverPairingStateError: LocalizedError, Equatable {
    case pendingPairingConflict
    case legacyCancellationRequiresRetry
    case destinationReviewRequired
    case pendingPairingChanged

    public var errorDescription: String? {
        switch self {
        case .pendingPairingConflict:
            "A different pairing is already pending. Resume or cancel it before starting another pairing."
        case .legacyCancellationRequiresRetry:
            "A cancellation from an older app version has unknown connection scope. Confirm Cancel Pending Pairing again to clear it safely."
        case .destinationReviewRequired:
            "Review the pairing destination before continuing."
        case .pendingPairingChanged:
            "The pending pairing changed. Review its destination again before continuing."
        }
    }
}

public final class ReceiverPairingStateStore {
    private static let legacyCancellationToken = "cancel-requested"
    private static let cancellationGenerationPrefix = "generation:"
    private let pendingStore: ReceiverTokenStoring
    private let installationIDStore: ReceiverTokenStoring
    private let cancellationStore: ReceiverTokenStoring
    private let installationIDGenerator: () -> String
    private let deviceCredentialGenerator: () -> String
    private let pairingStateLock = NSRecursiveLock()

    public init(
        pendingStore: ReceiverTokenStoring = KeychainReceiverTokenStore(account: "pending-pairing"),
        installationIDStore: ReceiverTokenStoring = KeychainReceiverTokenStore(account: "pairing-installation-id"),
        cancellationStore: ReceiverTokenStoring = KeychainReceiverTokenStore(account: "pairing-cancellation"),
        installationIDGenerator: @escaping () -> String = { UUID().uuidString.lowercased() },
        deviceCredentialGenerator: @escaping () -> String = {
            var generator = SystemRandomNumberGenerator()
            let suffix = (0..<32).map { _ in
                String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
            }.joined()
            return "hb_\(suffix)"
        }
    ) {
        self.pendingStore = pendingStore
        self.installationIDStore = installationIDStore
        self.cancellationStore = cancellationStore
        self.installationIDGenerator = installationIDGenerator
        self.deviceCredentialGenerator = deviceCredentialGenerator
    }

    public func stage(
        invitation: ReceiverPairingInvitation,
        destinationReviewAccepted: Bool = false
    ) throws -> ReceiverPendingPairing {
        try stage(
            label: invitation.label,
            receiverURLString: invitation.receiverURLString,
            redeemURLString: invitation.redeemURLString,
            invitationSecret: invitation.invitationSecret,
            invitationCode: nil,
            transport: invitation.transport,
            destinationReviewAccepted: destinationReviewAccepted
        )
    }

    public func stage(
        manualPairing: ReceiverManualPairing,
        destinationReviewAccepted: Bool = false
    ) throws -> ReceiverPendingPairing {
        try stage(
            label: "iOS companion",
            receiverURLString: manualPairing.receiverURL.absoluteString,
            redeemURLString: manualPairing.redeemURL.absoluteString,
            invitationSecret: nil,
            invitationCode: manualPairing.invitationCode,
            transport: .direct,
            destinationReviewAccepted: destinationReviewAccepted
        )
    }

    public func loadPending() throws -> ReceiverPendingPairing? {
        pairingStateLock.lock()
        defer { pairingStateLock.unlock() }
        let encoded = try pendingStore.loadToken()
        guard !encoded.isEmpty else { return nil }
        return try JSONDecoder().decode(ReceiverPendingPairing.self, from: Data(encoded.utf8))
    }

    public func clearPending() throws {
        pairingStateLock.lock()
        defer { pairingStateLock.unlock() }
        try pendingStore.saveToken("")
    }

    public func confirmPendingDestinationReview(
        expected: ReceiverPendingPairing
    ) throws -> ReceiverPendingPairing {
        pairingStateLock.lock()
        defer { pairingStateLock.unlock() }
        guard let current = try loadPending(), current == expected else {
            throw ReceiverPairingStateError.pendingPairingChanged
        }
        guard !current.destinationReviewAccepted else { return current }
        let reviewed = ReceiverPendingPairing(
            label: current.label,
            receiverURLString: current.receiverURLString,
            redeemURLString: current.redeemURLString,
            invitationSecret: current.invitationSecret,
            invitationCode: current.invitationCode,
            installationID: current.installationID,
            deviceCredential: current.deviceCredential,
            platform: current.platform,
            transport: current.transport,
            destinationReviewAccepted: true
        )
        let encoded = try JSONEncoder().encode(reviewed)
        guard let string = String(data: encoded, encoding: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        try pendingStore.saveToken(string)
        return reviewed
    }

    public func resetPrivatePairingState() throws {
        try clearPending()
        try finishPendingCancellation()
    }

    public func loadOrCreateInstallationID() throws -> String {
        var installationID = try installationIDStore.loadToken()
        if installationID.isEmpty {
            installationID = installationIDGenerator()
            try installationIDStore.saveToken(installationID)
        }
        return installationID
    }

    public func hasPendingCancellation() throws -> Bool {
        try !cancellationStore.loadToken().isEmpty
    }

    public func pendingCancellationExpectedGeneration() throws -> String? {
        let marker = try cancellationStore.loadToken()
        guard marker.hasPrefix(Self.cancellationGenerationPrefix) else { return nil }
        let generation = String(marker.dropFirst(Self.cancellationGenerationPrefix.count))
        return generation.isEmpty ? nil : generation
    }

    public func beginPendingCancellation(expectedGeneration: String) throws {
        try cancellationStore.saveToken(
            Self.cancellationGenerationPrefix + expectedGeneration
        )
    }

    @available(*, deprecated, message: "Use beginPendingCancellation(expectedGeneration:) so the marker cannot clear a later connection.")
    public func beginPendingCancellation() throws {
        try cancellationStore.saveToken(Self.legacyCancellationToken)
    }

    public func finishPendingCancellation() throws {
        try cancellationStore.saveToken("")
    }

    private func stage(
        label: String,
        receiverURLString: String,
        redeemURLString: String,
        invitationSecret: String?,
        invitationCode: String?,
        transport: ReceiverPairingTransport,
        destinationReviewAccepted: Bool
    ) throws -> ReceiverPendingPairing {
        pairingStateLock.lock()
        defer { pairingStateLock.unlock() }
        guard try !hasPendingCancellation() else {
            throw ReceiverPairingStateError.pendingPairingConflict
        }
        if let existing = try loadPending() {
            guard existing.matches(
                receiverURLString: receiverURLString,
                redeemURLString: redeemURLString,
                invitationSecret: invitationSecret,
                invitationCode: invitationCode,
                transport: transport
            ) else {
                throw ReceiverPairingStateError.pendingPairingConflict
            }
            return existing
        }
        let installationID = try loadOrCreateInstallationID()
        let pending = ReceiverPendingPairing(
            label: label,
            receiverURLString: receiverURLString,
            redeemURLString: redeemURLString,
            invitationSecret: invitationSecret,
            invitationCode: invitationCode,
            installationID: installationID,
            deviceCredential: deviceCredentialGenerator(),
            platform: "ios",
            transport: transport,
            destinationReviewAccepted: destinationReviewAccepted
        )
        let encoded = try JSONEncoder().encode(pending)
        guard let string = String(data: encoded, encoding: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        try pendingStore.saveToken(string)
        return pending
    }
}

public enum ReceiverSettingsGenerationError: Error, Equatable, Sendable {
    case staleGeneration
}

public enum ReceiverSettingsRecordError: Error, Equatable, Sendable {
    case invalidRecord
    case legacyRecordRequiresRepair
    case persistenceFailed
    case destructiveResetNotRequired
    case transportSwitchRequiresCommittedEmptyOutbox
}

public enum ReceiverConnectionRecordRecoveryPolicy {
    public static func requiresDestructiveRecovery(_ error: Error) -> Bool {
        if let recordError = error as? ReceiverSettingsRecordError {
            return recordError == .invalidRecord || recordError == .legacyRecordRequiresRepair
        }
        return (error as? KeychainReceiverTokenStoreError) == .invalidData
    }
}

public enum ReceiverOutboxAdmissionPolicy {
    public static func isReady(
        pendingReceiverIdentities: [String?],
        currentBindingID: String?,
        hasBearerToken: Bool
    ) -> Bool {
        if let currentBindingID, hasBearerToken {
            return pendingReceiverIdentities.allSatisfy { $0 == currentBindingID }
        }
        guard currentBindingID == nil, !hasBearerToken else {
            return false
        }
        return pendingReceiverIdentities.isEmpty
    }
}

public enum ReceiverConnectionTransitionPolicy {
    public static func pairingCommitBarrierFailure(
        outboxIdentityAdmissionReady: Bool,
        pendingItemCount: Int,
        clearIntentIsActive: Bool
    ) -> ReceiverPairingCommitBarrierError? {
        if !outboxIdentityAdmissionReady { return .outboxIdentityAdmissionNotReady }
        if pendingItemCount != 0 { return .outboxNotEmpty }
        if clearIntentIsActive { return .outboxClearIntentActive }
        return nil
    }

    public static func canBegin(
        outboxIdentityAdmissionReady: Bool,
        pendingItemCount: Int,
        clearIntentIsActive: Bool
    ) -> Bool {
        pairingCommitBarrierFailure(
            outboxIdentityAdmissionReady: outboxIdentityAdmissionReady,
            pendingItemCount: pendingItemCount,
            clearIntentIsActive: clearIntentIsActive
        ) == nil
    }
}

public struct ReceiverLocalConnectionScopeV1: Codable, Equatable, Sendable {
    public let generation: UInt64
    public let bindingID: String

    public init(generation: UInt64, bindingID: String) {
        self.generation = generation
        self.bindingID = bindingID
    }
}

public enum MailboxConnectionIdentityUnavailableReason: String, Codable, Equatable, Sendable {
    case notProvisionedByLegacyHTTPPairing
}

public struct MailboxConnectionIdentityV1: Codable, Equatable, Sendable {
    public let receiverID: String
    public let deviceID: String
    public let devicePrincipal: String
    public let deviceSigningKeyID: String
    public let deviceAgreementKeyID: String
    public let receiverSigningKeyID: String
    public let receiverAgreementKeyID: String
    public let receiverSigningPublicKey: String
    public let receiverAgreementPublicKey: String
    public let opaqueBinding: String
    public let connectionGeneration: UInt64

    public init(
        receiverID: String,
        deviceID: String,
        devicePrincipal: String,
        deviceSigningKeyID: String,
        deviceAgreementKeyID: String,
        receiverSigningKeyID: String,
        receiverAgreementKeyID: String,
        receiverSigningPublicKey: String,
        receiverAgreementPublicKey: String,
        opaqueBinding: String,
        connectionGeneration: UInt64
    ) {
        self.receiverID = receiverID
        self.deviceID = deviceID
        self.devicePrincipal = devicePrincipal
        self.deviceSigningKeyID = deviceSigningKeyID
        self.deviceAgreementKeyID = deviceAgreementKeyID
        self.receiverSigningKeyID = receiverSigningKeyID
        self.receiverAgreementKeyID = receiverAgreementKeyID
        self.receiverSigningPublicKey = receiverSigningPublicKey
        self.receiverAgreementPublicKey = receiverAgreementPublicKey
        self.opaqueBinding = opaqueBinding
        self.connectionGeneration = connectionGeneration
    }
}

public enum MailboxConnectionIdentityAvailability: Codable, Equatable, Sendable {
    case unavailable(MailboxConnectionIdentityUnavailableReason)
    case available(MailboxConnectionIdentityV1)

    private enum CodingKeys: String, CodingKey {
        case availability
        case reason
        case identity
    }

    private enum Availability: String, Codable {
        case unavailable
        case available
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Availability.self, forKey: .availability) {
        case .unavailable:
            guard !container.contains(.identity) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .identity,
                    in: container,
                    debugDescription: "Unavailable mailbox identity cannot contain identity data."
                )
            }
            self = .unavailable(
                try container.decode(
                    MailboxConnectionIdentityUnavailableReason.self,
                    forKey: .reason
                )
            )
        case .available:
            guard !container.contains(.reason) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .reason,
                    in: container,
                    debugDescription: "Available mailbox identity cannot contain an unavailable reason."
                )
            }
            self = .available(
                try container.decode(MailboxConnectionIdentityV1.self, forKey: .identity)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .unavailable(let reason):
            try container.encode(Availability.unavailable, forKey: .availability)
            try container.encode(reason, forKey: .reason)
        case .available(let identity):
            try container.encode(Availability.available, forKey: .availability)
            try container.encode(identity, forKey: .identity)
        }
    }
}

public enum ReceiverTransportKind: String, Codable, Equatable, Hashable, Sendable {
    case directHTTP
    case mailbox
}

public enum ReceiverTransportActivation: String, Codable, Equatable, Sendable {
    case active
    case inactive
}

public struct DirectHTTPConnectionConfigurationV1: Codable, Equatable, Sendable {
    public let receiverURLString: String
    public let bearerToken: String

    public init(receiverURLString: String, bearerToken: String) {
        self.receiverURLString = receiverURLString
        self.bearerToken = bearerToken
    }
}

public struct MailboxConnectionConfigurationV1: Codable, Equatable, Sendable {
    public let protocolVersion: Int

    public init(protocolVersion: Int = 1) {
        self.protocolVersion = protocolVersion
    }
}

public enum ReceiverTransportConfigurationV1: Codable, Equatable, Sendable {
    case directHTTP(
        activation: ReceiverTransportActivation,
        configuration: DirectHTTPConnectionConfigurationV1
    )
    case mailbox(
        activation: ReceiverTransportActivation,
        configuration: MailboxConnectionConfigurationV1
    )

    public var transport: ReceiverTransportKind {
        switch self {
        case .directHTTP: .directHTTP
        case .mailbox: .mailbox
        }
    }

    public var activation: ReceiverTransportActivation {
        switch self {
        case .directHTTP(let activation, _), .mailbox(let activation, _): activation
        }
    }
}

public enum ReceiverConnectionActivationV2: Codable, Equatable, Sendable {
    case unpaired
    case paired(activeTransport: ReceiverTransportKind)

    private enum CodingKeys: String, CodingKey {
        case state
        case activeTransport
    }

    private enum State: String, Codable {
        case unpaired
        case paired
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(State.self, forKey: .state) {
        case .unpaired:
            guard !container.contains(.activeTransport) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .activeTransport,
                    in: container,
                    debugDescription: "Unpaired state cannot name an active transport."
                )
            }
            self = .unpaired
        case .paired:
            self = .paired(
                activeTransport: try container.decode(
                    ReceiverTransportKind.self,
                    forKey: .activeTransport
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .unpaired:
            try container.encode(State.unpaired, forKey: .state)
        case .paired(let activeTransport):
            try container.encode(State.paired, forKey: .state)
            try container.encode(activeTransport, forKey: .activeTransport)
        }
    }
}

public struct ReceiverConnectionRecordV2: Codable, Equatable, Sendable {
    public let version: Int
    public let localScope: ReceiverLocalConnectionScopeV1
    public let mailboxIdentity: MailboxConnectionIdentityAvailability
    public let activation: ReceiverConnectionActivationV2
    public let transportConfigurations: [ReceiverTransportConfigurationV1]

    public init(
        localScope: ReceiverLocalConnectionScopeV1,
        mailboxIdentity: MailboxConnectionIdentityAvailability,
        activation: ReceiverConnectionActivationV2,
        transportConfigurations: [ReceiverTransportConfigurationV1]
    ) {
        version = 2
        self.localScope = localScope
        self.mailboxIdentity = mailboxIdentity
        self.activation = activation
        self.transportConfigurations = transportConfigurations
    }
}

public final class ReceiverSettingsStore {
    public static let defaultReceiverURLString = "http://127.0.0.1:8765/v1/batches"

    private struct ConnectionRecordV1: Codable {
        let version: Int
        let receiverURLString: String
        let bearerToken: String
        let generation: UInt64
        let bindingID: String
    }

    private struct StrictConnectionRecordV1JSONParser {
        private let bytes: [UInt8]
        private var index = 0

        init(data: Data) {
            bytes = Array(data)
        }

        mutating func parse() throws -> ConnectionRecordV1 {
            try consume(0x7B)
            var seen = Set<String>()
            var version: UInt64?
            var receiverURLString: String?
            var bearerToken: String?
            var generation: UInt64?
            var bindingID: String?

            for memberIndex in 0 ..< 5 {
                if memberIndex > 0 {
                    try consume(0x2C)
                }
                skipWhitespace()
                let key = try parseString()
                guard seen.insert(key).inserted else {
                    throw ReceiverSettingsRecordError.invalidRecord
                }
                try consume(0x3A)
                skipWhitespace()
                switch key {
                case "version":
                    version = try parseUnsignedInteger()
                case "receiverURLString":
                    receiverURLString = try parseString()
                case "bearerToken":
                    bearerToken = try parseString()
                case "generation":
                    generation = try parseUnsignedInteger()
                case "bindingID":
                    bindingID = try parseString()
                default:
                    throw ReceiverSettingsRecordError.invalidRecord
                }
            }

            try consume(0x7D)
            skipWhitespace()
            guard index == bytes.count,
                  version == 1,
                  let receiverURLString,
                  let bearerToken,
                  let generation,
                  let bindingID else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            return ConnectionRecordV1(
                version: 1,
                receiverURLString: receiverURLString,
                bearerToken: bearerToken,
                generation: generation,
                bindingID: bindingID
            )
        }

        private mutating func parseString() throws -> String {
            guard index < bytes.count, bytes[index] == 0x22 else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            let start = index
            index += 1
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                switch byte {
                case 0x22:
                    let encoded = Data(bytes[start ..< index])
                    guard let value = try? JSONDecoder().decode(String.self, from: encoded) else {
                        throw ReceiverSettingsRecordError.invalidRecord
                    }
                    return value
                case 0x5C:
                    try consumeStringEscape()
                case 0x00 ..< 0x20:
                    throw ReceiverSettingsRecordError.invalidRecord
                default:
                    continue
                }
            }
            throw ReceiverSettingsRecordError.invalidRecord
        }

        private mutating func consumeStringEscape() throws {
            guard index < bytes.count else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            let escaped = bytes[index]
            index += 1
            if escaped == 0x75 {
                for _ in 0 ..< 4 {
                    guard index < bytes.count, Self.isHexDigit(bytes[index]) else {
                        throw ReceiverSettingsRecordError.invalidRecord
                    }
                    index += 1
                }
                return
            }
            guard [0x22, 0x2F, 0x5C, 0x62, 0x66, 0x6E, 0x72, 0x74].contains(escaped) else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
        }

        private mutating func parseUnsignedInteger() throws -> UInt64 {
            guard index < bytes.count, Self.isDigit(bytes[index]) else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            if bytes[index] == 0x30 {
                index += 1
                guard index == bytes.count || !Self.isDigit(bytes[index]) else {
                    throw ReceiverSettingsRecordError.invalidRecord
                }
                return 0
            }
            var value: UInt64 = 0
            while index < bytes.count, Self.isDigit(bytes[index]) {
                let digit = UInt64(bytes[index] - 0x30)
                let multiplied = value.multipliedReportingOverflow(by: 10)
                let added = multiplied.partialValue.addingReportingOverflow(digit)
                guard !multiplied.overflow, !added.overflow else {
                    throw ReceiverSettingsRecordError.invalidRecord
                }
                value = added.partialValue
                index += 1
            }
            return value
        }

        private mutating func consume(_ expected: UInt8) throws {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == expected else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            index += 1
        }

        private mutating func skipWhitespace() {
            while index < bytes.count,
                  bytes[index] == 0x20 || bytes[index] == 0x09
                    || bytes[index] == 0x0A || bytes[index] == 0x0D {
                index += 1
            }
        }

        private static func isDigit(_ byte: UInt8) -> Bool {
            byte >= 0x30 && byte <= 0x39
        }

        private static func isHexDigit(_ byte: UInt8) -> Bool {
            isDigit(byte)
                || (byte >= 0x41 && byte <= 0x46)
                || (byte >= 0x61 && byte <= 0x66)
        }
    }

    private enum StoredConnectionRecord {
        case v1(record: ConnectionRecordV1, raw: String)
        case v2(ReceiverConnectionRecordV2)
    }

    private static let recordPrefixV1 = "health-bridge-connection-v1:"
    private static let recordPrefixV2 = "health-bridge-connection-v2:"
    private let userDefaults: UserDefaults
    private let tokenStore: ReceiverTokenStoring
    private let preCutoverBackupStore: ReceiverTokenStoring
    private let synchronizeUserDefaults: () -> Bool
    private let receiverURLKey = "receiverURLString"
    private let receiverSettingsGenerationKey = "receiverSettingsGeneration"
    private let terminalCancellationGenerationKey = "receiverTerminalCancellationGeneration"

    public init(
        userDefaults: UserDefaults = .standard,
        tokenStore: ReceiverTokenStoring = KeychainReceiverTokenStore(),
        preCutoverBackupStore: ReceiverTokenStoring = KeychainReceiverTokenStore(
            account: "pre-v2-connection-record-backup"
        ),
        synchronize: (() -> Bool)? = nil
    ) {
        self.userDefaults = userDefaults
        self.tokenStore = tokenStore
        self.preCutoverBackupStore = preCutoverBackupStore
        self.synchronizeUserDefaults = synchronize ?? { userDefaults.synchronize() }
    }

    public var receiverURLString: String {
        if let stored = try? loadStoredConnectionRecord() {
            return directHTTPConfiguration(in: stored)?.receiverURLString
                ?? Self.defaultReceiverURLString
        }
        return userDefaults.string(forKey: receiverURLKey) ?? Self.defaultReceiverURLString
    }

    public var receiverSettingsGeneration: UInt64 {
        if let stored = try? loadStoredConnectionRecord() {
            return localScope(in: stored).generation
        }
        return UInt64(max(0, userDefaults.integer(forKey: receiverSettingsGenerationKey)))
    }

    public var receiverSettingsGenerationToken: String {
        "g\(receiverSettingsGeneration)"
    }

    public var receiverBindingID: String? {
        guard let stored = try? loadStoredConnectionRecord(),
              let direct = directHTTPConfiguration(in: stored),
              !direct.bearerToken.isEmpty,
              !localScope(in: stored).bindingID.isEmpty else {
            return nil
        }
        return localScope(in: stored).bindingID
    }

    public var activeTransport: ReceiverTransportKind? {
        guard let record = try? currentConnectionRecordV2() else { return nil }
        guard case .paired(let activeTransport) = record.activation else { return nil }
        return activeTransport
    }

    @discardableResult
    public func ensureAtomicConnectionRecord() throws -> String? {
        if let stored = try loadStoredConnectionRecord() {
            let record: ReceiverConnectionRecordV2
            switch stored {
            case .v1(let legacy, _):
                record = projectedV2(from: legacy)
            case .v2(let current):
                try restorePreCutoverV1IfExactMatch(current)
                record = current
            }
            return directHTTPConfiguration(in: record)?.bearerToken.isEmpty == false
                ? record.localScope.bindingID
                : nil
        }
        let legacyToken = try tokenStore.loadToken()
        let explicitLegacyURL = userDefaults.string(forKey: receiverURLKey)
        if legacyToken.isEmpty, explicitLegacyURL == nil {
            return nil
        }
        guard !legacyToken.isEmpty,
              let explicitLegacyURL,
              !explicitLegacyURL.isEmpty else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
        // Older app versions wrote URL and token separately. Even when both values
        // are present, there is no durable proof that they belong together. Never
        // send a legacy token to an unverifiable URL; require an explicit reset and
        // re-pair instead.
        throw ReceiverSettingsRecordError.legacyRecordRequiresRepair
    }

    public func currentConnectionRecordV2() throws -> ReceiverConnectionRecordV2? {
        _ = try ensureAtomicConnectionRecord()
        guard let stored = try loadStoredConnectionRecord() else { return nil }
        switch stored {
        case .v1(let legacy, _):
            return projectedV2(from: legacy)
        case .v2(let record):
            return record
        }
    }

    @discardableResult
    public func invalidateReceiverSettingsGeneration() throws -> String {
        let current = try authoritativeRecordForMutation()
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: try Self.nextGeneration(after: current.localScope.generation),
                bindingID: current.localScope.bindingID
            ),
            mailboxIdentity: current.mailboxIdentity,
            activation: current.activation,
            transportConfigurations: current.transportConfigurations
        )
        try persist(record)
        return "g\(record.localScope.generation)"
    }

    public func loadBearerToken() throws -> String {
        if let stored = try loadStoredConnectionRecord() {
            return directHTTPConfiguration(in: stored)?.bearerToken ?? ""
        }
        return try tokenStore.loadToken()
    }

    public func receiverSettingsAreCleared() throws -> Bool {
        if let stored = try loadStoredConnectionRecord() {
            switch stored {
            case .v1(let record, _):
                return record.receiverURLString == Self.defaultReceiverURLString
                    && record.bearerToken.isEmpty
                    && record.bindingID.isEmpty
            case .v2(let record):
                return record.activation == .unpaired
                    && record.transportConfigurations.isEmpty
                    && record.localScope.bindingID.isEmpty
            }
        }
        let legacyToken = try tokenStore.loadToken()
        let explicitLegacyURL = userDefaults.string(forKey: receiverURLKey)
        return legacyToken.isEmpty
            && (explicitLegacyURL == nil || explicitLegacyURL == Self.defaultReceiverURLString)
    }

    public func save(
        receiverURLString newReceiverURLString: String,
        bearerToken newBearerToken: String,
        rotateBindingID: Bool = false
    ) throws {
        let previous = try authoritativeRecordForMutation()
        if case .paired(activeTransport: .mailbox) = previous.activation {
            throw ReceiverSettingsRecordError.transportSwitchRequiresCommittedEmptyOutbox
        }
        let previousDirect = directHTTPConfiguration(in: previous)
        let settingsChanged = rotateBindingID
            || previousDirect?.receiverURLString != newReceiverURLString
            || previousDirect?.bearerToken != newBearerToken
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: settingsChanged
                    ? try Self.nextGeneration(after: previous.localScope.generation)
                    : previous.localScope.generation,
                bindingID: settingsChanged || previous.localScope.bindingID.isEmpty
                ? UUID().uuidString.lowercased()
                : previous.localScope.bindingID
            ),
            mailboxIdentity: .unavailable(.notProvisionedByLegacyHTTPPairing),
            activation: .paired(activeTransport: .directHTTP),
            transportConfigurations: [
                .directHTTP(
                    activation: .active,
                    configuration: DirectHTTPConnectionConfigurationV1(
                        receiverURLString: newReceiverURLString,
                        bearerToken: newBearerToken
                    )
                ),
            ]
        )
        try persist(record)
    }

    public func saveMailboxPairing(
        receiverURLString: String,
        bearerToken: String,
        mailboxIdentity: MailboxConnectionIdentityV1,
        expectedGeneration: String
    ) throws {
        let previous = try authoritativeRecordForMutation()
        guard "g\(previous.localScope.generation)" == expectedGeneration else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
        let direct = DirectHTTPConnectionConfigurationV1(
            receiverURLString: receiverURLString,
            bearerToken: bearerToken
        )
        if case .paired(activeTransport: .mailbox) = previous.activation {
            let expected = ReceiverConnectionRecordV2(
                localScope: previous.localScope,
                mailboxIdentity: .available(mailboxIdentity),
                activation: .paired(activeTransport: .mailbox),
                transportConfigurations: [
                    .directHTTP(activation: .inactive, configuration: direct),
                    .mailbox(
                        activation: .active,
                        configuration: MailboxConnectionConfigurationV1()
                    ),
                ]
            )
            guard previous == expected else {
                throw ReceiverSettingsRecordError
                    .transportSwitchRequiresCommittedEmptyOutbox
            }
            return
        }
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: try Self.nextGeneration(after: previous.localScope.generation),
                bindingID: mailboxIdentity.opaqueBinding
            ),
            mailboxIdentity: .available(mailboxIdentity),
            activation: .paired(activeTransport: .mailbox),
            transportConfigurations: [
                .directHTTP(activation: .inactive, configuration: direct),
                .mailbox(
                    activation: .active,
                    configuration: MailboxConnectionConfigurationV1()
                ),
            ]
        )
        try persist(record)
    }

    public func save(
        receiverURLString newReceiverURLString: String,
        bearerToken newBearerToken: String,
        expectedGeneration: String,
        rotateBindingID: Bool = false
    ) throws {
        try requireCurrentGeneration(expectedGeneration)
        try save(
            receiverURLString: newReceiverURLString,
            bearerToken: newBearerToken,
            rotateBindingID: rotateBindingID
        )
    }

    public func clearReceiverSettings() throws {
        let previous = try authoritativeRecordForMutation()
        if case .paired(activeTransport: .mailbox) = previous.activation {
            throw ReceiverSettingsRecordError.transportSwitchRequiresCommittedEmptyOutbox
        }
        let settingsChanged = previous.activation != .unpaired
            || !previous.transportConfigurations.isEmpty
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: settingsChanged
                    ? try Self.nextGeneration(after: previous.localScope.generation)
                    : previous.localScope.generation,
                bindingID: ""
            ),
            mailboxIdentity: .unavailable(.notProvisionedByLegacyHTTPPairing),
            activation: .unpaired,
            transportConfigurations: []
        )
        try persist(record)
    }

    public func clearReceiverSettings(expectedGeneration: String) throws {
        try requireCurrentGeneration(expectedGeneration)
        try clearReceiverSettings()
    }

    public func committedReceiverRemovalCancellationGeneration() throws -> UInt64? {
        guard let cancellationGeneration = terminalCancellationExpectedGeneration else {
            return nil
        }
        if let stored = try loadStoredConnectionRecord() {
            guard case .v2(let record) = stored,
                  case .paired(activeTransport: .mailbox) = record.activation,
                  record.transportConfigurations.contains(where: {
                      $0.transport == .mailbox && $0.activation == .active
                  }),
                  record.transportConfigurations.allSatisfy({
                      $0.transport == .mailbox || $0.activation == .inactive
                  }),
                  cancellationGeneration == "g\(record.localScope.generation)" else {
                return nil
            }
            return record.localScope.generation
        }

        let legacyToken = try tokenStore.loadToken()
        guard legacyToken.isEmpty,
              let explicitLegacyURL = userDefaults.string(forKey: receiverURLKey),
              explicitLegacyURL != Self.defaultReceiverURLString else {
            return nil
        }
        let generation = UInt64(
            max(0, userDefaults.integer(forKey: receiverSettingsGenerationKey))
        )
        return cancellationGeneration == "g\(generation)" ? generation : nil
    }

    public func resetInvalidConnectionRecord() throws {
        var committedMailboxRemovalGeneration: UInt64?
        do {
            committedMailboxRemovalGeneration = try committedReceiverRemovalCancellationGeneration()
            if committedMailboxRemovalGeneration == nil {
                if try loadStoredConnectionRecord() != nil {
                    throw ReceiverSettingsRecordError.destructiveResetNotRequired
                }
                let legacyToken = try tokenStore.loadToken()
                let explicitLegacyURL = userDefaults.string(forKey: receiverURLKey)
                if legacyToken.isEmpty, explicitLegacyURL == nil {
                    throw ReceiverSettingsRecordError.destructiveResetNotRequired
                }
                // Any legacy tuple is unverifiable because older app versions wrote
                // URL and token separately. It is safe to reset only after the caller
                // has put the app into explicit private-state recovery.
            }
        } catch ReceiverSettingsRecordError.invalidRecord {
            // A malformed prefixed atomic record is also confirmed invalid.
        } catch KeychainReceiverTokenStoreError.invalidData {
            // Empty or non-UTF8 Keychain data cannot be interpreted, but can be
            // overwritten by the explicit recovery action.
        }
        let mirroredGeneration = UInt64(max(0, userDefaults.integer(forKey: receiverSettingsGenerationKey)))
        let replacementGeneration: UInt64
        if let committedMailboxRemovalGeneration {
            replacementGeneration = committedMailboxRemovalGeneration
        } else {
            var randomGeneration = UInt64.random(in: 1 ... UInt64(Int.max))
            while randomGeneration == mirroredGeneration {
                randomGeneration = UInt64.random(in: 1 ... UInt64(Int.max))
            }
            replacementGeneration = randomGeneration
        }
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: replacementGeneration,
                bindingID: ""
            ),
            mailboxIdentity: .unavailable(.notProvisionedByLegacyHTTPPairing),
            activation: .unpaired,
            transportConfigurations: []
        )
        try persist(record, preservingCurrentV1: false)
        userDefaults.removeObject(forKey: terminalCancellationGenerationKey)
        guard synchronizeUserDefaults() else {
            throw ReceiverSettingsRecordError.persistenceFailed
        }
    }

    public func beginTerminalCancellationIntent(expectedGeneration: String) throws {
        userDefaults.set(expectedGeneration, forKey: terminalCancellationGenerationKey)
        guard synchronizeUserDefaults() else {
            throw ReceiverSettingsRecordError.persistenceFailed
        }
    }

    public var terminalCancellationExpectedGeneration: String? {
        userDefaults.string(forKey: terminalCancellationGenerationKey)
    }

    public func finishTerminalCancellationIntent() throws {
        let pendingGeneration = userDefaults.string(
            forKey: terminalCancellationGenerationKey
        )
        userDefaults.removeObject(forKey: terminalCancellationGenerationKey)
        guard synchronizeUserDefaults() else {
            if let pendingGeneration {
                userDefaults.set(
                    pendingGeneration,
                    forKey: terminalCancellationGenerationKey
                )
            }
            throw ReceiverSettingsRecordError.persistenceFailed
        }
    }

    func finishTerminalCancellationIntentAfterCommittedReceiverClear() throws {
        guard try receiverSettingsAreCleared() else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
        userDefaults.removeObject(forKey: terminalCancellationGenerationKey)
        _ = synchronizeUserDefaults()
    }

    public func resolveTerminalCancellationForPrivateReset() throws {
        guard let cancellationGeneration = terminalCancellationExpectedGeneration else {
            return
        }
        if cancellationGeneration == receiverSettingsGenerationToken {
            try clearReceiverSettingsForTerminalCancellation(
                expectedGeneration: cancellationGeneration
            )
        }
        try finishTerminalCancellationIntent()
    }

    private func clearReceiverSettingsForTerminalCancellation(
        expectedGeneration: String
    ) throws {
        let previous = try authoritativeRecordForMutation()
        guard "g\(previous.localScope.generation)" == expectedGeneration else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
        guard case .paired(activeTransport: .mailbox) = previous.activation else {
            try clearReceiverSettings(expectedGeneration: expectedGeneration)
            return
        }
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: try Self.nextGeneration(after: previous.localScope.generation),
                bindingID: ""
            ),
            mailboxIdentity: .unavailable(.notProvisionedByLegacyHTTPPairing),
            activation: .unpaired,
            transportConfigurations: []
        )
        try Self.validate(record)
        try persistV2(record, preservingCurrentV1: true)
    }

    private func loadStoredConnectionRecord() throws -> StoredConnectionRecord? {
        let raw = try tokenStore.loadToken()
        if raw.hasPrefix(Self.recordPrefixV2) {
            let encoded = String(raw.dropFirst(Self.recordPrefixV2.count))
            guard let data = Data(base64Encoded: encoded),
                  data.base64EncodedString() == encoded,
                  let record = try? JSONDecoder().decode(
                      ReceiverConnectionRecordV2.self,
                      from: data
                  ) else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            try Self.validate(record)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let canonical = try? encoder.encode(record), canonical == data else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            return .v2(record)
        }
        if raw.hasPrefix(Self.recordPrefixV1) {
            let record = try decodeStrictV1(raw)
            return .v1(record: record, raw: raw)
        }
        return nil
    }

    private func authoritativeRecordForMutation() throws -> ReceiverConnectionRecordV2 {
        if let stored = try loadStoredConnectionRecord() {
            switch stored {
            case .v1(let legacy, _):
                return projectedV2(from: legacy)
            case .v2(let record):
                return record
            }
        }
        let legacyToken = try tokenStore.loadToken()
        let explicitLegacyURL = userDefaults.string(forKey: receiverURLKey)
        if !legacyToken.isEmpty,
           let explicitLegacyURL,
           !explicitLegacyURL.isEmpty {
            throw ReceiverSettingsRecordError.legacyRecordRequiresRepair
        }
        guard legacyToken.isEmpty, explicitLegacyURL == nil else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
        return ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: UInt64(
                    max(0, userDefaults.integer(forKey: receiverSettingsGenerationKey))
                ),
                bindingID: ""
            ),
            mailboxIdentity: .unavailable(.notProvisionedByLegacyHTTPPairing),
            activation: .unpaired,
            transportConfigurations: []
        )
    }

    private func projectedV2(from legacy: ConnectionRecordV1) -> ReceiverConnectionRecordV2 {
        let isUnpaired = legacy.receiverURLString == Self.defaultReceiverURLString
            && legacy.bearerToken.isEmpty
            && legacy.bindingID.isEmpty
        return ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: legacy.generation,
                bindingID: legacy.bindingID
            ),
            mailboxIdentity: .unavailable(.notProvisionedByLegacyHTTPPairing),
            activation: isUnpaired ? .unpaired : .paired(activeTransport: .directHTTP),
            transportConfigurations: isUnpaired
                ? []
                : [
                    .directHTTP(
                        activation: .active,
                        configuration: DirectHTTPConnectionConfigurationV1(
                            receiverURLString: legacy.receiverURLString,
                            bearerToken: legacy.bearerToken
                        )
                    ),
                ]
        )
    }

    private func restorePreCutoverV1IfExactMatch(
        _ current: ReceiverConnectionRecordV2
    ) throws {
        guard legacyV1Representation(of: current) != nil else {
            return
        }
        let raw = try preCutoverBackupStore.loadToken()
        guard !raw.isEmpty else { return }
        let legacy = try decodeStrictV1(raw)
        guard current == projectedV2(from: legacy) else { return }
        try tokenStore.saveToken(raw)
        mirror(current)
    }

    private func decodeStrictV1(_ raw: String) throws -> ConnectionRecordV1 {
        guard raw.hasPrefix(Self.recordPrefixV1) else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
        let encoded = String(raw.dropFirst(Self.recordPrefixV1.count))
        guard let data = Data(base64Encoded: encoded),
              data.base64EncodedString() == encoded else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
        var parser = StrictConnectionRecordV1JSONParser(data: data)
        let record = try parser.parse()
        try Self.validate(record)
        return record
    }

    private func persist(
        _ record: ReceiverConnectionRecordV2,
        preservingCurrentV1: Bool = true
    ) throws {
        try Self.validate(record)
        if let legacy = legacyV1Representation(of: record) {
            try persistV1(
                legacy,
                projection: record,
                inspectCurrent: preservingCurrentV1
            )
            return
        }
        try persistV2(record, preservingCurrentV1: preservingCurrentV1)
    }

    private func persistV1(
        _ legacy: ConnectionRecordV1,
        projection: ReceiverConnectionRecordV2,
        inspectCurrent: Bool
    ) throws {
        try Self.validate(legacy)
        let current = inspectCurrent ? try loadStoredConnectionRecord() : nil
        let existingBackup = try preCutoverBackupStore.loadToken()
        let currentRaw: String?
        if let current, case .v1(_, let raw) = current {
            currentRaw = raw
        } else {
            currentRaw = nil
        }

        let targetRaw: String
        if let current,
           case .v1(let currentLegacy, let raw) = current,
           projectedV2(from: currentLegacy) == projection {
            targetRaw = raw
        } else if !existingBackup.isEmpty,
                  let backupLegacy = try? decodeStrictV1(existingBackup),
                  projectedV2(from: backupLegacy) == projection {
            targetRaw = existingBackup
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(legacy)
            targetRaw = Self.recordPrefixV1 + data.base64EncodedString()
        }

        let primaryChanged = currentRaw != targetRaw
        let backupIsStale = !existingBackup.isEmpty && existingBackup != targetRaw
        if backupIsStale {
            try preCutoverBackupStore.saveToken("")
        }
        if primaryChanged {
            try tokenStore.saveToken(targetRaw)
        }
        guard primaryChanged || backupIsStale else { return }
        mirror(projection)
    }

    private func persistV2(
        _ record: ReceiverConnectionRecordV2,
        preservingCurrentV1: Bool
    ) throws {
        if preservingCurrentV1,
           case .v1(_, let raw) = try loadStoredConnectionRecord() {
            let existingBackup = try preCutoverBackupStore.loadToken()
            if existingBackup.isEmpty {
                try preCutoverBackupStore.saveToken(raw)
            } else if existingBackup != raw {
                throw ReceiverSettingsRecordError.persistenceFailed
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        try tokenStore.saveToken(Self.recordPrefixV2 + data.base64EncodedString())
        mirror(record)
    }

    private func legacyV1Representation(
        of record: ReceiverConnectionRecordV2
    ) -> ConnectionRecordV1? {
        guard record.mailboxIdentity
                == .unavailable(.notProvisionedByLegacyHTTPPairing) else {
            return nil
        }
        switch record.activation {
        case .unpaired:
            guard record.transportConfigurations.isEmpty else { return nil }
            return ConnectionRecordV1(
                version: 1,
                receiverURLString: Self.defaultReceiverURLString,
                bearerToken: "",
                generation: record.localScope.generation,
                bindingID: ""
            )
        case .paired(activeTransport: .directHTTP):
            guard record.transportConfigurations.count == 1,
                  case .directHTTP(.active, let direct)
                    = record.transportConfigurations[0] else {
                return nil
            }
            return ConnectionRecordV1(
                version: 1,
                receiverURLString: direct.receiverURLString,
                bearerToken: direct.bearerToken,
                generation: record.localScope.generation,
                bindingID: record.localScope.bindingID
            )
        case .paired(activeTransport: .mailbox):
            return nil
        }
    }

    private func mirror(_ record: ReceiverConnectionRecordV2) {
        let direct = directHTTPConfiguration(in: record)
        if direct?.receiverURLString == nil
            || direct?.receiverURLString == Self.defaultReceiverURLString {
            userDefaults.removeObject(forKey: receiverURLKey)
        } else {
            userDefaults.set(direct?.receiverURLString, forKey: receiverURLKey)
        }
        userDefaults.set(Int(record.localScope.generation), forKey: receiverSettingsGenerationKey)
    }

    private static func validate(_ record: ConnectionRecordV1) throws {
        let isUnpaired = record.receiverURLString == defaultReceiverURLString
            && record.bearerToken.isEmpty
            && record.bindingID.isEmpty
        let isPaired = !record.receiverURLString.isEmpty
            && !record.bearerToken.isEmpty
            && !record.bindingID.isEmpty
        guard record.version == 1,
              record.generation <= UInt64(Int.max),
              isUnpaired || isPaired else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
    }

    private static func validate(_ record: ReceiverConnectionRecordV2) throws {
        guard record.version == 2,
              record.localScope.generation <= UInt64(Int.max),
              Set(record.transportConfigurations.map(\.transport)).count
                == record.transportConfigurations.count else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
        for configuration in record.transportConfigurations {
            switch configuration {
            case .directHTTP(_, let direct):
                guard !direct.receiverURLString.isEmpty, !direct.bearerToken.isEmpty else {
                    throw ReceiverSettingsRecordError.invalidRecord
                }
            case .mailbox(_, let mailbox):
                guard mailbox.protocolVersion == 1 else {
                    throw ReceiverSettingsRecordError.invalidRecord
                }
                guard case .available = record.mailboxIdentity else {
                    throw ReceiverSettingsRecordError.invalidRecord
                }
            }
        }
        if case .available(let identity) = record.mailboxIdentity {
            let identifiers = [
                identity.receiverID,
                identity.deviceID,
                identity.devicePrincipal,
                identity.deviceSigningKeyID,
                identity.deviceAgreementKeyID,
                identity.receiverSigningKeyID,
                identity.receiverAgreementKeyID,
                identity.receiverSigningPublicKey,
                identity.receiverAgreementPublicKey,
                identity.opaqueBinding,
            ]
            guard identity.connectionGeneration > 0,
                  identifiers.allSatisfy({ !$0.isEmpty }),
                  Data(hexV1: identity.receiverID)?.count == 16,
                  Data(hexV1: identity.deviceID)?.count == 16,
                  let receiverSigning = Data(
                      strictBase64URL: identity.receiverSigningPublicKey,
                      count: 32
                  ),
                  let receiverAgreement = Data(
                      strictBase64URL: identity.receiverAgreementPublicKey,
                      count: 32
                  ),
                  Data(strictBase64URL: identity.opaqueBinding, count: 32) != nil,
                  mailboxKeyIdentifier(
                      algorithm: "ed25519",
                      publicKey: receiverSigning
                  ) == identity.receiverSigningKeyID,
                  mailboxKeyIdentifier(
                      algorithm: "x25519",
                      publicKey: receiverAgreement
                  ) == identity.receiverAgreementKeyID else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
        }
        switch record.activation {
        case .unpaired:
            guard record.localScope.bindingID.isEmpty,
                  record.transportConfigurations.isEmpty else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
        case .paired(let activeTransport):
            guard !record.localScope.bindingID.isEmpty,
                  record.transportConfigurations.filter({ $0.activation == .active }).count == 1,
                  record.transportConfigurations.contains(where: {
                      $0.transport == activeTransport && $0.activation == .active
                  }) else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
        }
    }

    private func localScope(in stored: StoredConnectionRecord) -> ReceiverLocalConnectionScopeV1 {
        switch stored {
        case .v1(let record, _):
            ReceiverLocalConnectionScopeV1(
                generation: record.generation,
                bindingID: record.bindingID
            )
        case .v2(let record): record.localScope
        }
    }

    private func directHTTPConfiguration(
        in stored: StoredConnectionRecord
    ) -> DirectHTTPConnectionConfigurationV1? {
        switch stored {
        case .v1(let record, _):
            guard !record.bearerToken.isEmpty else { return nil }
            return DirectHTTPConnectionConfigurationV1(
                receiverURLString: record.receiverURLString,
                bearerToken: record.bearerToken
            )
        case .v2(let record):
            return directHTTPConfiguration(in: record)
        }
    }

    private func directHTTPConfiguration(
        in record: ReceiverConnectionRecordV2
    ) -> DirectHTTPConnectionConfigurationV1? {
        for configuration in record.transportConfigurations {
            if case .directHTTP(_, let direct) = configuration {
                return direct
            }
        }
        return nil
    }

    private static func nextGeneration(after generation: UInt64) throws -> UInt64 {
        guard generation < UInt64(Int.max) else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
        return generation + 1
    }

    private func requireCurrentGeneration(_ expectedGeneration: String) throws {
        guard receiverSettingsGenerationToken == expectedGeneration else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
    }
}
#endif

#if !HEALTH_BRIDGE_MAILBOX_QA
/// Thrown when an enqueue payload carries a daily-projection cursor that cannot be decoded.
enum MalformedProjectionCursorError: Error { case malformed }

/// Rejects a payload whose daily-projection cursor cannot be decoded, so a malformed cursor
/// never reaches the outbox. Payloads that are not batches are not checked here.
func requireWellFormedProjectionCursors(_ payloads: [Data]) throws {
    for payload in payloads {
        guard let batch = try? JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload) else { continue }
        for cursor in batch.sync.cursors where cursor.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) {
            guard (try? JSONDecoder().decode(DailyProjectionObservation.self, from: Data(cursor.cursorValue.utf8))) != nil else {
                throw MalformedProjectionCursorError.malformed
            }
        }
    }
}
#endif
