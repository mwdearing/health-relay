import Foundation

public struct CompanionOnboardingSnapshot: Equatable, Sendable {
    public let hasReceiverSettings: Bool
    public let healthAccessRequested: Bool
    public let hasCompletedFirstSync: Bool
    public let isSyncActive: Bool
    public let hasCurrentError: Bool
    public let pendingOutboxCount: Int
    public let hasPendingRecovery: Bool

    public init(
        hasReceiverSettings: Bool,
        healthAccessRequested: Bool,
        hasCompletedFirstSync: Bool,
        isSyncActive: Bool,
        hasCurrentError: Bool,
        pendingOutboxCount: Int,
        hasPendingRecovery: Bool
    ) {
        self.hasReceiverSettings = hasReceiverSettings
        self.healthAccessRequested = healthAccessRequested
        self.hasCompletedFirstSync = hasCompletedFirstSync
        self.isSyncActive = isSyncActive
        self.hasCurrentError = hasCurrentError
        self.pendingOutboxCount = pendingOutboxCount
        self.hasPendingRecovery = hasPendingRecovery
    }
}

public enum CompanionOnboardingStep: Equatable, Sendable {
    case connectReceiver, requestHealthAccess, reviewSyncPreferences, firstSync
}

public enum CompanionOnboardingStepState: Equatable, Sendable {
    case complete, current, upcoming, optional, inProgress, needsAttention
}

public extension CompanionOnboardingStepState {
    /// Spoken state for VoiceOver; the icon alone does not convey it.
    var accessibilityDescription: String {
        switch self {
        case .complete: "Complete"
        case .current: "Next step"
        case .upcoming: "Not started"
        case .optional: "Optional"
        case .inProgress: "In progress"
        case .needsAttention: "Needs attention"
        }
    }
}

public struct CompanionOnboardingStepPresentation: Equatable, Sendable {
    public let step: CompanionOnboardingStep
    public let state: CompanionOnboardingStepState
    public let title: String
    public let detail: String

    public init(step: CompanionOnboardingStep, state: CompanionOnboardingStepState, title: String, detail: String) {
        self.step = step
        self.state = state
        self.title = title
        self.detail = detail
    }
}

public enum CompanionOnboardingPresentation {
    public static func steps(from snapshot: CompanionOnboardingSnapshot) -> [CompanionOnboardingStepPresentation] {
        let unfinished: CompanionOnboardingStep = !snapshot.hasReceiverSettings
            ? .connectReceiver
            : (!snapshot.healthAccessRequested ? .requestHealthAccess : .firstSync)
        // Uploads queued while a sync is running are normal progress; they only need attention once the sync has stopped.
        let queuedUploadsNeedAttention = snapshot.pendingOutboxCount > 0 && !snapshot.isSyncActive
        let needsAttention = snapshot.hasPendingRecovery || snapshot.hasCurrentError || queuedUploadsNeedAttention
        func state(_ step: CompanionOnboardingStep, completed: Bool) -> CompanionOnboardingStepState {
            if step == .reviewSyncPreferences { return .optional }
            if step == .firstSync, snapshot.hasCompletedFirstSync, needsAttention {
                return .needsAttention
            }
            if completed { return .complete }
            if step == unfinished {
                if needsAttention { return .needsAttention }
                return snapshot.isSyncActive && step == .firstSync ? .inProgress : .current
            }
            return .upcoming
        }
        let firstSyncState = state(.firstSync, completed: snapshot.hasCompletedFirstSync)
        return [
            CompanionOnboardingStepPresentation(step: .connectReceiver, state: state(.connectReceiver, completed: snapshot.hasReceiverSettings), title: "Connect your receiver", detail: "Choose the server that receives this iPhone’s sync."),
            CompanionOnboardingStepPresentation(step: .requestHealthAccess, state: state(.requestHealthAccess, completed: snapshot.healthAccessRequested), title: "Choose Health access", detail: snapshot.healthAccessRequested ? "The read-only access request was made. Review allowed data in Apple Health." : "Request read-only access and choose what to share."),
            CompanionOnboardingStepPresentation(step: .reviewSyncPreferences, state: .optional, title: "Review sync preferences", detail: "Optional: adjust background delivery and sync preferences."),
            CompanionOnboardingStepPresentation(
                step: .firstSync,
                state: firstSyncState,
                title: firstSyncState == .needsAttention ? "Sync needs attention" : "Run your first sync",
                detail: firstSyncState == .needsAttention
                    ? "Review the current error or pending uploads before continuing."
                    : "Use Sync Now to send allowed data to your receiver."
            ),
        ]
    }
}

public extension CompanionOnboardingPresentation {
    /// True once every required step is complete. Optional steps never hold the getting-started card open,
    /// and a step that needs attention keeps it visible.
    static func setupIsComplete(_ steps: [CompanionOnboardingStepPresentation]) -> Bool {
        !steps.isEmpty && steps.allSatisfy { $0.state == .complete || $0.state == .optional }
    }
}

public enum CompanionSyncProgressPresentation {
    private static let allowedLanes: Set<String> = ["Steps", "Daily activity", "Workouts", "Sleep", "ECG", "Medications", "Other metrics"]

    public static func label(activeLane: String?) -> String {
        guard let activeLane, allowedLanes.contains(activeLane) else { return "Syncing…" }
        return "Syncing · \(activeLane)"
    }
}

public struct CompanionSetupSnapshot: Equatable, Sendable {
    public let receiverURLString: String
    public let hasBearerToken: Bool
    public let healthPermissionsRequested: Bool
    public let isSyncing: Bool
    public let statusIsError: Bool
    public let pendingOutboxCount: Int

    public init(
        receiverURLString: String,
        hasBearerToken: Bool,
        healthPermissionsRequested: Bool,
        isSyncing: Bool,
        statusIsError: Bool,
        pendingOutboxCount: Int
    ) {
        self.receiverURLString = receiverURLString
        self.hasBearerToken = hasBearerToken
        self.healthPermissionsRequested = healthPermissionsRequested
        self.isSyncing = isSyncing
        self.statusIsError = statusIsError
        self.pendingOutboxCount = pendingOutboxCount
    }

    public var hasCompleteReceiverSettings: Bool {
        URL(string: receiverURLString) != nil && hasBearerToken
    }
}

public enum CompanionSetupState: Equatable, Sendable {
    case unpaired
    case pairedNeedsHealthPermission
    case ready
    case syncing
    case degraded

    public static func evaluate(_ snapshot: CompanionSetupSnapshot) -> CompanionSetupState {
        guard snapshot.hasCompleteReceiverSettings else {
            return .unpaired
        }
        if snapshot.isSyncing {
            return .syncing
        }
        guard snapshot.healthPermissionsRequested else {
            return .pairedNeedsHealthPermission
        }
        if snapshot.statusIsError || snapshot.pendingOutboxCount > 0 {
            return .degraded
        }
        return .ready
    }

    public var title: String {
        switch self {
        case .unpaired:
            return "Connect Your Server"
        case .pairedNeedsHealthPermission:
            return "Allow Apple Health access"
        case .ready:
            return "Ready to sync"
        case .syncing:
            return "Syncing"
        case .degraded:
            return "Sync failed"
        }
    }

    public var primaryActionTitle: String {
        switch self {
        case .unpaired:
            return "Connect Your Server"
        case .pairedNeedsHealthPermission:
            return "Allow Health access"
        case .ready:
            return "Sync Now"
        case .syncing:
            return "Syncing..."
        case .degraded:
            return "Sync Now"
        }
    }
}

public struct CompanionSyncNowCompletionSummary: Equatable, Sendable {
    public let message: String
    public let isError: Bool

    public init(message: String, isError: Bool) {
        self.message = message
        self.isError = isError
    }
}

public enum CompanionSyncNowCompletion {
    /// Shown when iOS ended the app's background time and cancelled a Sync Now run. Nothing
    /// failed: queued uploads are kept and the next Sync Now continues.
    public static let pausedByIOSMessage =
        "Sync paused because iOS stopped background time. Open HealthRelay and tap Sync Now to continue; queued uploads are kept."

    /// Shown when a manual Sync Now run is cancelled. Only the automatic owner is reached by the
    /// iOS expiry handler, so a manual cancel is never described as an iOS pause.
    public static let manualCancelledMessage = "Sync was cancelled before it finished. Tap Sync Now to try again."

    /// Shown when Sync Now cannot start because a background upload is still finishing.
    public static let backgroundUploadStillFinishingMessage =
        "A background upload is still finishing. Try again in a moment."

    /// True when a delivery failure description carries an HTTP status from the receiver, so the
    /// server was reached and refused the upload. A transport failure has no such status.
    /// A permanent server rejection is an HTTP 4xx other than 408 and 429, which are retryable.
    /// A 5xx or a transient 429/408 leaves the uploads queued.
    public static func isServerRejection(_ failureDescription: String) -> Bool {
        guard let range = failureDescription.range(of: "code=http_") else { return false }
        let digits = failureDescription[range.upperBound...].prefix(3)
        guard digits.count == 3, let status = Int(digits) else { return false }
        return (400...499).contains(status) && status != 408 && status != 429
    }

    public static func summary(
        pendingOutboxCount: Int,
        firstDeliveryFailure: String? = nil
    ) -> CompanionSyncNowCompletionSummary {
        if let failure = firstDeliveryFailure, isServerRejection(failure) {
            return CompanionSyncNowCompletionSummary(
                message: "Sync stopped: \(failure)",
                isError: true
            )
        }
        return CompanionSyncNowCompletionSummary(
            message: "Sync complete. Queued uploads: \(pendingOutboxCount).",
            isError: false
        )
    }
}

public enum CompanionPrimaryStatusMessage {
    public static func sanitized(from rawMessage: String, isError: Bool) -> String {
        let trimmed = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // Export lane messages are already written for people; only the internal lane
        // prefix and any trailing "| domain=... | code=..." diagnostics are removed.
        if trimmed.hasPrefix("[Export]") {
            return CompanionCopy.exportDisplayMessage(trimmed)
        }

        let message = trimmed.lowercased()
        // Consent refusals are written for people; keep them out of every substring heuristic below.
        if message.contains("data-sharing disclosure") {
            if message.contains("testing the connection") {
                return "Data sharing is off. Open Settings > Data Sharing to agree before testing the connection."
            }
            if message.contains("queued uploads") {
                return "Data sharing is off. Queued uploads stay on this iPhone until you agree in Settings > Data Sharing."
            }
            return "Data sharing is off. Open Settings > Data Sharing to agree before syncing."
        }
        // Pairing input that failed local validation never reached a server. Classify it by the
        // typed error's name (the NSError domain), before any text heuristic can read the
        // module name or the description.
        if let pairingInputMessage = pairingInputMessage(from: message) {
            return pairingInputMessage
        }
        let mailboxPreflightMessages = [
            "mailbox_key_lost": "Mailbox connection key lifecycle: lost. Pairing stopped before contacting your server.",
            "mailbox_key_revoked": "Mailbox connection key lifecycle: revoked. Pairing stopped before contacting your server.",
            "mailbox_key_locked": "Mailbox connection key lifecycle is unavailable while this iPhone is locked. Pairing stopped before contacting your server.",
            "mailbox_key_access_denied": "Mailbox connection key access was denied. Pairing stopped before contacting your server.",
            "mailbox_key_unavailable": "Mailbox connection key storage is unavailable. Pairing stopped before contacting your server.",
            "mailbox_key_malformed": "Mailbox connection key state is malformed. Pairing stopped before contacting your server.",
            "mailbox_key_stale_identity": "Mailbox connection key identity is stale. Pairing stopped before contacting your server.",
            "mailbox_key_rollback_detected": "Mailbox connection key rollback protection stopped pairing before contacting your server.",
        ]
        for (code, copy) in mailboxPreflightMessages where message.contains(code) {
            return copy
        }
        if message.contains("mailbox_key_reset_not_initialized") {
            return "Mailbox connection key lifecycle: not initialized. Pending and saved pairing state are clear."
        }
        let pairingCommitBarrierMessages = [
            "pairing_commit_cancelled": "Pairing commit was cancelled before contacting your server. Retry pairing.",
            "pairing_commit_generation_failed": "Saved connection generation could not be advanced. Pairing stopped before contacting your server.",
            "pairing_commit_background_cleanup_pending": "Background upload cleanup is incomplete. Pairing stopped before contacting your server; retry after cleanup finishes.",
            "pairing_commit_outbox_unavailable": "Queued-upload storage is unavailable. Pairing stopped before contacting your server.",
            "pairing_commit_outbox_unreadable": "Queued-upload storage could not be read. Pairing stopped before contacting your server.",
            "pairing_commit_outbox_identity_not_ready": "Queued-upload identity admission is not ready. Pairing stopped before contacting your server.",
            "pairing_commit_outbox_not_empty": "Queued uploads must be sent or cleared before pairing can contact your server.",
            "pairing_commit_outbox_clear_pending": "Queued-upload deletion is still pending. Pairing stopped before contacting your server.",
        ]
        for (code, copy) in pairingCommitBarrierMessages where message.contains(code) {
            return copy
        }
        if let statusCode = pairingRedeemHTTPStatus(from: message) {
            return "Pairing server rejected the redemption request (HTTP \(statusCode))."
        }
        let pairingRedeemMessages = [
            "pairing_redeem_non_http_response": "Pairing server returned a non-HTTP response before redemption completed.",
            "pairing_redeem_invitation_invalid": "Pairing invitation is invalid, expired, or already used.",
            "pairing_redeem_http_error": "Pairing server rejected the redemption request.",
            "pairing_redeem_invalid_response": "Pairing server returned an invalid credential response.",
            "pairing_redeem_receiver_url_mismatch": "Pairing server returned credentials for a different receiver.",
            "pairing_redeem_empty_device_credential": "Pairing completed without a usable device credential.",
        ]
        for (code, copy) in pairingRedeemMessages where message.contains(code) {
            return copy
        }
        // iOS ended background time: not a failure, and never pairing related.
        if message.contains("ios stopped background time") {
            return CompanionSyncNowCompletion.pausedByIOSMessage
        }
        if message.contains("sync complete") {
            return "Sync complete"
        }
        if message.contains("starting sync") || message.contains("starting apple health") {
            return "Sync started"
        }
        if message.contains("reading ") || message.contains("uploading ") || message.contains("running best-effort background") {
            return "Sync in progress"
        }
        if message.contains("recorded") && message.contains("anchor cursor") {
            return "Sync progress saved"
        }
        if message.contains("returned no") || message.contains("nothing sent") {
            return "No new data to send"
        }
        if message.contains("checking local bridge") || message.contains("checking connection") || message.contains("sending receiver test") {
            return "Checking connection"
        }
        if message.contains("connection check passed")
            || message.contains("connection verified")
            || message.contains("local bridge verified")
            || message.contains("connected to local bridge")
            || message.contains("saved local bridge")
            || message.contains("receiver accepted test")
        {
            return "Server connected"
        }
        if message.contains("opening apple health permissions") {
            return "Opening Apple Health permissions"
        }
        if message.contains("apple health reports these permissions were already reviewed")
            || message.contains("permissions already reviewed")
        {
            return "Permissions already reviewed. Change them in Health > profile picture > Privacy > Apps > HealthRelay."
        }
        if message.contains("apple health permission request completed") || message.contains("apple health read permission request completed") || message.contains("apple health permission screen completed") {
            return "Apple Health access updated"
        }
        if message.contains("health_data_unavailable") || message.contains("healthdataunavailable") {
            return "Apple Health data is not available on this device. Use a real iPhone with Health enabled."
        }
        if message.contains("permission_denied") || message.contains("authorization_denied") || message.contains("not authorized") {
            return "Apple Health access was denied. Review permissions in the Health app, then retry."
        }
        if message.contains("protected_data_unavailable") || message.contains("device_locked") || message.contains("protected data") {
            return "Apple Health data is locked. Unlock this iPhone, then retry."
        }
        if message.contains("empty_read_type_set") {
            return "No supported Apple Health data types are available to request on this device."
        }
        if message.contains("receiverclienterror") || message.contains("http ") || message.contains("http_") || message.contains("status code") {
            if message.contains("queued upload") {
                let diagnostic = diagnosticCode(from: trimmed)
                return "Queued upload failed\(diagnostic). Reconnect from setup link or retry after the server is back."
            }
            if message.contains("missing_key") || message.contains("empty bearer") || message.contains("code=0") || message.contains("receiverclienterror 0") {
                return "Connection key missing. Reconnect from setup link."
            }
            if message.contains("http_401") || message.contains("http 401") {
                return "Connection key was rejected (HTTP 401). Reconnect from a fresh setup link."
            }
            if message.contains("http_403") || message.contains("http 403") {
                return "Connection was refused (HTTP 403). Reconnect from setup link or check server access."
            }
            if message.contains("non_http_response") || message.contains("non-http") || message.contains("code=1") {
                return "Server response was not valid HTTP. Check your server, then retry."
            }
            if message.contains("http_") || message.contains("code=2") {
                let diagnostic = diagnosticCode(from: trimmed)
                return "Sync failed: your server returned an error\(diagnostic). Check the server, then retry."
            }
        }
        if message.contains("bridge url is invalid") || message.contains("unsupported url") || message.contains("code=-1002") {
            let diagnostic = diagnosticCode(from: trimmed)
            return "Bridge URL is invalid\(diagnostic). Reconnect from setup link or check manual URL."
        }
        if isAppTransportSecurityFailure(message) {
            let diagnostic = diagnosticCode(from: trimmed)
            return "\(appTransportSecurityMessagePrefix)\(diagnostic). Use an HTTPS receiver URL or the receiver's private LAN IP address, then retry."
        }
        if isLocalNetworkPairingFailure(message) {
            let diagnostic = diagnosticCode(from: trimmed)
            return "Pairing could not reach your server\(diagnostic). Allow Local Network access, check Wi-Fi or VPN routing, make sure the server is running, then retry."
        }
        if isServerReachabilityFailure(message) {
            let diagnostic = diagnosticCode(from: trimmed)
            if message.contains("queued upload") || message.contains("outbox") {
                return "Queued upload failed: your server is not reachable\(diagnostic). Start the server, then retry."
            }
            return "Sync failed: your server is not reachable\(diagnostic). Start the server, then retry."
        }
        if message.contains("status code") || message.contains("bad gateway") || message.contains("http 5") || message.contains("http 4") {
            let diagnostic = diagnosticCode(from: trimmed)
            return "Sync failed: your server returned an error\(diagnostic). Check the server, then retry."
        }
        if message.contains("queued upload") && (message.contains("failed") || message.contains("did not finish")) {
            let diagnostic = diagnosticCode(from: trimmed)
            return "Queued upload failed\(diagnostic). Reconnect from setup link or retry after the server is back."
        }
        if message.contains("cleared") && message.contains("queued upload") {
            return "Cleared queued uploads. Only unsent local retry data was removed."
        }
        if message.contains("queued uploads sent") {
            return trimmed
        }
        if message.contains("cancelled") && message.contains("queued uploads") {
            return "Sync cancelled. Already queued uploads are kept for retry."
        }
        if message.contains("disconnected") {
            if message.contains("queued uploads: 0") {
                return "Disconnected from server. Reconnect before syncing again."
            }
            if message.contains("queued uploads:") {
                return "Disconnected from server. Queued uploads remain on this iPhone; reconnect from setup link to retry them."
            }
            return "Disconnected"
        }
        // Only the explicit Swift cancellation domain means iOS paused us, not a bare word match.
        if message.contains("domain=swift.cancellationerror") {
            return CompanionSyncNowCompletion.pausedByIOSMessage
        }
        if isError {
            if message.contains("healthkit") || message.contains("apple health") {
                let category = syncCategory(from: message)
                return "Apple Health \(category) sync failed. Review permissions or unlock this iPhone, then retry."
            }
            if message.contains("bridge") || message.contains("server") || message.contains("receiver") || message.contains("url") || message.contains("setup link") {
                return "Connection needs attention"
            }
            return "Something needs attention"
        }
        return "Ready"
    }

    private static func pairingInputMessage(from lowercasedMessage: String) -> String? {
        guard lowercasedMessage.contains("domain=healthbridgecompanion.receiverpairingbundleerror")
            || lowercasedMessage.contains("domain=healthbridgecompanioncore.receiverpairingbundleerror")
            || lowercasedMessage.contains("domain=receiverpairingbundleerror")
        else { return nil }
        // The diagnostic suffix repeats the description; match the description before it.
        let body = lowercasedMessage.components(separatedBy: " | domain=").first ?? lowercasedMessage
        if let match = ReceiverPairingBundleError.allCases.first(where: {
            let description = ($0.errorDescription ?? "").lowercased()
            // Exact match on the whole message or on its tail after ": ", so one
            // description that happens to appear inside another cannot match.
            guard !description.isEmpty else { return false }
            return body == description || body.hasSuffix(": " + description)
        }) {
            return match.userMessage
        }
        return "This setup information could not be used. Check it and try again."
    }

    private static func diagnosticCode(from rawMessage: String) -> String {
        let nsRange = NSRange(rawMessage.startIndex..<rawMessage.endIndex, in: rawMessage)
        let patterns = [
            #"domain=([^|]+)\|\s*code=(-?\d+)"#,
            #"([A-Za-z]+ErrorDomain)\s*[/ ]\s*(-?\d+)"#,
            #"HTTP\s*(\d{3})"#,
            #"status code\s*(\d{3})"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: rawMessage, options: [], range: nsRange)
            else { continue }
            if match.numberOfRanges >= 3,
               let domainRange = Range(match.range(at: 1), in: rawMessage),
               let codeRange = Range(match.range(at: 2), in: rawMessage) {
                let domain = rawMessage[domainRange].trimmingCharacters(in: .whitespacesAndNewlines)
                let code = rawMessage[codeRange].trimmingCharacters(in: .whitespacesAndNewlines)
                return " (\(domain) \(code))"
            }
            if match.numberOfRanges >= 2,
               let codeRange = Range(match.range(at: 1), in: rawMessage) {
                let code = rawMessage[codeRange].trimmingCharacters(in: .whitespacesAndNewlines)
                return " (HTTP \(code))"
            }
        }
        return ""
    }

    private static func pairingRedeemHTTPStatus(from message: String) -> Int? {
        let nsRange = NSRange(message.startIndex..<message.endIndex, in: message)
        guard let regex = try? NSRegularExpression(
            pattern: #"pairing_redeem_http_(\d{3})\b"#
        ),
        let match = regex.firstMatch(in: message, range: nsRange),
        let statusRange = Range(match.range(at: 1), in: message),
        let statusCode = Int(message[statusRange]),
        (100...599).contains(statusCode)
        else { return nil }
        return statusCode
    }

    private static func isServerReachabilityFailure(_ message: String) -> Bool {
        let failureMarkers = [
            "could not connect to the server",
            "connection refused",
            "connection reset",
            "network connection was lost",
            "request timed out",
            "timed out",
            "not connected to the internet",
            "cannot find host",
            "cannot connect",
            "nsurlerrordomain",
            "code=-1004",
            "code=-1001",
            "code=-1005",
            "code=-1009",
            "offline",
        ]
        return failureMarkers.contains { message.contains($0) }
    }

    static let appTransportSecurityMessagePrefix =
        "This build only allows unencrypted HTTP to private LAN IP addresses, single-label names or .local names"

    /// NSURLErrorAppTransportSecurityRequiresSecureConnection (-1022): plain HTTP to a
    /// qualified hostname, which is not a reachability problem.
    private static func isAppTransportSecurityFailure(_ message: String) -> Bool {
        message.contains("code=-1022")
            || message.contains("errordomain -1022")
            || message.contains("app transport security")
    }

    private static func isLocalNetworkPairingFailure(_ message: String) -> Bool {
        let isPairingMessage = message.contains("pairing")
            || message.contains("setup link")
            || message.contains("invitation")
        return isPairingMessage && isServerReachabilityFailure(message)
    }

    private static func syncCategory(from message: String) -> String {
        if message.contains("step") { return "Step Count" }
        if message.contains("workout") { return "Workout" }
        if message.contains("sleep") { return "Sleep" }
        if message.contains("optional") || message.contains("quantity") || message.contains("sample") { return "data" }
        return "Health data"
    }
}

public struct CompanionPairingFailurePresentationState: Equatable, Sendable {
    public let message: String

    public init(rawFailure: String) {
        let normalized = rawFailure.lowercased()
        let preciseFailureCodes = [
            "mailbox_key_lost",
            "mailbox_key_revoked",
            "mailbox_key_locked",
            "mailbox_key_access_denied",
            "mailbox_key_unavailable",
            "mailbox_key_malformed",
            "mailbox_key_stale_identity",
            "mailbox_key_rollback_detected",
            "pairing_commit_cancelled",
            "pairing_commit_generation_failed",
            "pairing_commit_background_cleanup_pending",
            "pairing_commit_outbox_unavailable",
            "pairing_commit_outbox_unreadable",
            "pairing_commit_outbox_identity_not_ready",
            "pairing_commit_outbox_not_empty",
            "pairing_commit_outbox_clear_pending",
            "pairing_redeem_non_http_response",
            "pairing_redeem_invitation_invalid",
            "pairing_redeem_http_",
            "pairing_redeem_invalid_response",
            "pairing_redeem_receiver_url_mismatch",
            "pairing_redeem_empty_device_credential",
            "receiverpairingbundleerror",
        ]
        if preciseFailureCodes.contains(where: normalized.contains) {
            message = CompanionPrimaryStatusMessage.sanitized(
                from: rawFailure,
                isError: true
            )
            return
        }

        let sanitized = CompanionPrimaryStatusMessage.sanitized(
            from: rawFailure,
            isError: true
        )
        if sanitized.hasPrefix(CompanionPrimaryStatusMessage.appTransportSecurityMessagePrefix) {
            message = "Pairing is blocked because this build only allows unencrypted HTTP to private LAN IP addresses, single-label names or .local names. Use an HTTPS receiver URL or the receiver's private LAN IP address, then retry."
        } else if sanitized.hasPrefix("Pairing could not reach your server")
            || sanitized.hasPrefix("Sync failed: your server is not reachable")
        {
            message = "Pairing could not reach your server. Check Local Network access, Wi-Fi or VPN routing, and the server, then retry."
        } else if sanitized.hasPrefix("Bridge URL is invalid") {
            message = "The pairing server address is invalid. Retry with a fresh setup link."
        } else if sanitized == "Connection key missing. Reconnect from setup link." {
            message = "Pairing could not use the connection key. Retry with a fresh setup link."
        } else if sanitized.hasPrefix("Connection key was rejected")
            || sanitized.hasPrefix("Connection was refused")
        {
            message = "The pairing invitation was rejected. Retry with a fresh setup link."
        } else if sanitized == "Server response was not valid HTTP. Check your server, then retry."
            || sanitized.hasPrefix("Sync failed: your server returned an error")
        {
            message = "Pairing could not finish because your server returned an invalid response. Check the server, then retry."
        } else {
            message = "Pairing failed. Retry the pending attempt or clear it before starting again."
        }
    }
}

public enum CompanionAutomaticSyncCoveragePresentation {
    public static let primarySummary =
        "Supported Apple Health data. iOS decides background timing."

    public static func detail(
        runtimeAvailableQuantityTypeCount: Int,
        activeObserverQueryCount: Int,
        backgroundDeliveryEnabledCount: Int,
        backgroundDeliveryFailureCount: Int
    ) -> String {
        let querySentence = activeObserverQueryCount > 0
            ? "\(activeObserverQueryCount) observer queries are active"
            : "Observer queries start with Automatic Sync"
        let registrationSentence: String
        if backgroundDeliveryEnabledCount + backgroundDeliveryFailureCount > 0 {
            registrationSentence = "background delivery enabled for \(backgroundDeliveryEnabledCount) type(s), \(backgroundDeliveryFailureCount) failed"
        } else {
            registrationSentence = "background delivery registration is pending"
        }
        return "Steps, workouts, sleep, and \(runtimeAvailableQuantityTypeCount) runtime-available supported quantity types are in scope. \(querySentence); \(registrationSentence). Apple Health does not reveal read-permission status."
    }
}

public struct CompanionStatusLane: Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let state: String
    public let detail: String
    public let needsAttention: Bool

    public init(
        id: String,
        title: String,
        state: String,
        detail: String,
        needsAttention: Bool
    ) {
        self.id = id
        self.title = title
        self.state = state
        self.detail = detail
        self.needsAttention = needsAttention
    }
}

public enum CompanionStatusLaneBuilder {
    public static func lanes(
        snapshot: CompanionSetupSnapshot,
        backgroundSyncEnabled: Bool
    ) -> [CompanionStatusLane] {
        [
            receiverLane(snapshot: snapshot),
            healthAccessLane(snapshot: snapshot),
            outboxLane(snapshot: snapshot),
            automaticSyncLane(backgroundSyncEnabled: backgroundSyncEnabled),
        ]
    }

    private static func receiverLane(snapshot: CompanionSetupSnapshot) -> CompanionStatusLane {
        CompanionStatusLane(
            id: "receiver",
            title: "Connection",
            state: snapshot.hasCompleteReceiverSettings ? "Connected" : "Setup needed",
            detail: snapshot.hasCompleteReceiverSettings
                ? "Server connection is saved on this iPhone."
                : "Open or paste a private setup link before syncing.",
            needsAttention: !snapshot.hasCompleteReceiverSettings
        )
    }

    private static func healthAccessLane(snapshot: CompanionSetupSnapshot) -> CompanionStatusLane {
        CompanionStatusLane(
            id: "healthAccess",
            title: "Health access",
            state: snapshot.healthPermissionsRequested ? "Requested" : "Not requested",
            detail: snapshot.healthPermissionsRequested
                ? "Read-only access was requested for every supported Apple Health type currently available on this iPhone."
                : "Request read-only access for every supported Apple Health type currently available after pairing.",
            needsAttention: snapshot.hasCompleteReceiverSettings && !snapshot.healthPermissionsRequested
        )
    }

    private static func outboxLane(snapshot: CompanionSetupSnapshot) -> CompanionStatusLane {
        CompanionStatusLane(
            id: "outbox",
            title: "Queued uploads",
            state: snapshot.pendingOutboxCount == 0 ? "Clear" : "Pending",
            detail: snapshot.pendingOutboxCount == 0
                ? "No unsent uploads are waiting."
                : "\(CompanionCopy.count(snapshot.pendingOutboxCount, "queued upload")) \(snapshot.pendingOutboxCount == 1 ? "is" : "are") waiting.",
            needsAttention: snapshot.pendingOutboxCount > 0
        )
    }

    private static func automaticSyncLane(backgroundSyncEnabled: Bool) -> CompanionStatusLane {
        CompanionStatusLane(
            id: "automaticSync",
            title: "Automatic sync",
            state: backgroundSyncEnabled ? "Best-effort on" : "Manual",
            detail: backgroundSyncEnabled
                ? "Every supported Apple Health type currently available on this iPhone is included. iOS decides background timing; Sync Now performs an immediate catch-up."
                : "Use Sync Now whenever you want to update; background sync is optional.",
            needsAttention: false
        )
    }
}

public final class CompanionHealthPermissionRequestStore {
    private enum Key {
        static let completedRuntimeTypeCodes =
            "healthBridge.companion.completedRuntimeHealthTypeCodes.v2"
    }

    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public var wasRequested: Bool {
        !requestedRuntimeTypeCodes.isEmpty
    }

    public var requestedRuntimeTypeCodes: [String] {
        Self.normalizedTypeCodes(
            userDefaults.stringArray(forKey: Key.completedRuntimeTypeCodes) ?? []
        )
    }

    @discardableResult
    public func invalidateIfRuntimeCoverageChanged(
        currentRuntimeTypeCodes: [String]
    ) -> Bool {
        guard wasRequested else { return false }
        guard requestedRuntimeTypeCodes
            != Self.normalizedTypeCodes(currentRuntimeTypeCodes) else {
            return false
        }
        userDefaults.removeObject(forKey: Key.completedRuntimeTypeCodes)
        return true
    }

    public func recordCompletedRequest(runtimeTypeCodes: [String]) {
        let normalizedTypeCodes = Self.normalizedTypeCodes(runtimeTypeCodes)
        guard !normalizedTypeCodes.isEmpty else {
            userDefaults.removeObject(forKey: Key.completedRuntimeTypeCodes)
            return
        }
        userDefaults.set(
            normalizedTypeCodes,
            forKey: Key.completedRuntimeTypeCodes
        )
    }

    private static func normalizedTypeCodes(_ typeCodes: [String]) -> [String] {
        Array(Set(typeCodes)).sorted()
    }
}

/// Plain-language copy helpers shared by the views and the view model.
public enum CompanionCopy {
    /// "1 lab result", "2 lab results".
    public static func count(_ value: Int, _ singular: String, plural: String? = nil) -> String {
        "\(value) \(value == 1 ? singular : (plural ?? singular + "s"))"
    }

    /// The status-card sentence for uploads that are waiting to leave this iPhone.
    public static func pendingUploadsSentence(count: Int, usesMailbox: Bool) -> String {
        if usesMailbox {
            let subject = count == 1 ? "1 secure delivery is" : "\(count) secure deliveries are"
            return "\(subject) waiting for receiver confirmation."
        }
        let subject = count == 1 ? "1 upload is" : "\(count) uploads are"
        return "\(subject) waiting and will send when your server is reachable."
    }

    /// Export-sheet messages carry an internal "[Export]" lane prefix for the activity log.
    /// It must never be shown to a person.
    public static func withoutExportLanePrefix(_ message: String) -> String {
        var text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "[Export]"
        while text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    /// Person-facing text for an export-lane message: no lane prefix, no diagnostics suffix.
    public static func exportDisplayMessage(_ message: String) -> String {
        let text = withoutExportLanePrefix(message)
        if let range = text.range(of: " | ") {
            return String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    /// Version line for Settings; never invents a version when the bundle has none.
    public static func versionLine(shortVersion: String?, build: String?) -> String {
        guard let version = shortVersion, !version.isEmpty else { return "Unknown" }
        guard let build, !build.isEmpty else { return version }
        return "\(version) (\(build))"
    }
}

/// Persists the time of the last successful sync so the status card can show it after a
/// relaunch. Presentation only: nothing here influences what or when anything is sent.
public struct LastSyncedStore {
    private static let key = "healthRelay.lastSuccessfulSyncAt"
    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public var lastSyncedAt: Date? {
        guard let seconds = userDefaults.object(forKey: Self.key) as? Double else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    public func record(_ date: Date) {
        userDefaults.set(date.timeIntervalSince1970, forKey: Self.key)
    }

    public func clear() {
        userDefaults.removeObject(forKey: Self.key)
    }
}

public enum LastSyncedFormatter {
    /// "Last synced 5 minutes ago", or nil when nothing has synced yet.
    public static func line(lastSyncedAt: Date?, now: Date) -> String? {
        guard let lastSyncedAt else { return nil }
        return "Last synced \(relative(from: lastSyncedAt, to: now))"
    }

    static func relative(from date: Date, to now: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        // A clock that moved backwards must never produce a negative age.
        if seconds < 60 { return "just now" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(CompanionCopy.count(minutes, "minute")) ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(CompanionCopy.count(hours, "hour")) ago" }
        let days = hours / 24
        if days == 1 { return "yesterday" }
        return "\(days) days ago"
    }
}

public enum CompanionSyncArea: Equatable, Sendable {
    case steps, dailyActivity, workouts, sleep, otherMetrics
}

/// The kind of the current status, set by the writers of sync and connection outcomes.
/// `.notice` is every status that is not one of these: it carries no meaning of its own
/// and is judged by its text (see `CompanionStatusPresentation`'s legacy rules).
public enum CompanionStatus: Equatable, Sendable {
    case notice
    case connectionVerified
    case mailboxFolderReady
    case connectionFailed
    case syncFailed(CompanionSyncArea)
    /// A send was refused because the data-sharing disclosure has not been accepted.
    case consentRequired
    /// Pairing input (setup link, QR code, server address or invitation code) failed local
    /// validation. No server was contacted.
    case pairingInputInvalid
}

/// The status card's and connection card's decisions about the current status text.
/// These are the original substring rules, moved out of the views unchanged.
public enum CompanionStatusPresentation {
    public static func syncErrorTitle(message rawMessage: String) -> String {
        let message = rawMessage.lowercased()
        if message.contains("sync") || message.contains("queued upload") || message.contains("outbox") {
            return "Sync Failed"
        }
        if message.contains("connection") || message.contains("bridge") || message.contains("server") || message.contains("receiver") {
            return "Connection Failed"
        }
        return "Needs Attention"
    }

    public static func connectionIsReachable(message rawMessage: String, isError: Bool) -> Bool {
        let message = rawMessage.lowercased()
        return !isError
            && (message.contains("connection check passed")
                || message.contains("server connected")
                || message.contains("local bridge verified")
                || message.contains("connected to local bridge"))
    }

    public static func mailboxFolderIsReady(message: String, isError: Bool, usesMailbox: Bool) -> Bool {
        !isError && usesMailbox && message.contains("Mailbox folder is ready")
    }

    public static func connectionNotice(message: String, isError: Bool) -> String {
        let rawMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = rawMessage.lowercased()
        guard !rawMessage.isEmpty else { return "" }
        guard !message.contains("permission"), !message.contains("apple health") else { return "" }
        guard message.contains("connection")
            || message.contains("receiver")
            || message.contains("bridge url")
            || message.contains("local bridge")
            || message.contains("your server")
            || message.contains("setup link")
            || message.contains("disconnect")
            || message.contains("queued upload")
            || message.contains("private sync")
            || message.contains("mailbox")
        else {
            return ""
        }
        return CompanionPrimaryStatusMessage.sanitized(from: rawMessage, isError: isError)
    }

    // MARK: - Typed status

    public static func syncErrorTitle(status: CompanionStatus, message: String) -> String {
        switch status {
        case .syncFailed:
            return "Sync Failed"
        case .connectionFailed:
            return "Connection Failed"
        case .consentRequired:
            return "Data Sharing Is Off"
        case .pairingInputInvalid:
            return "Check Setup Details"
        case .notice, .connectionVerified, .mailboxFolderReady:
            // The single remaining substring fallback for unclassified text.
            return syncErrorTitle(message: message)
        }
    }

    /// Typed only: no text is consulted. Every writer of a "connection verified" outcome
    /// sets `.connectionVerified`.
    public static func connectionIsReachable(status: CompanionStatus, isError: Bool) -> Bool {
        !isError && status == .connectionVerified
    }

    public static func mailboxFolderIsReady(status: CompanionStatus, isError: Bool, usesMailbox: Bool) -> Bool {
        !isError && usesMailbox && status == .mailboxFolderReady
    }

    public static func connectionNotice(status: CompanionStatus, message: String, isError: Bool) -> String {
        switch status {
        case .connectionVerified, .mailboxFolderReady, .connectionFailed, .consentRequired, .pairingInputInvalid:
            let raw = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return "" }
            return CompanionPrimaryStatusMessage.sanitized(from: raw, isError: isError)
        case .notice, .syncFailed:
            return connectionNotice(message: message, isError: isError)
        }
    }
}
