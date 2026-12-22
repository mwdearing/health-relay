import XCTest
@testable import HealthBridgeCompanionCore

final class CancellationCopyBehaviourTests: XCTestCase {
    /// A manual Sync Now cancel is set with neutral copy and must never show the iOS pause message.
    func testManualCancelCopyIsNotTheIOSPauseMessage() {
        let shown = CompanionPrimaryStatusMessage.sanitized(
            from: CompanionSyncNowCompletion.manualCancelledMessage,
            isError: false
        )
        XCTAssertNotEqual(shown, CompanionSyncNowCompletion.pausedByIOSMessage)
    }

    /// An automatic expiry carries the marker and must show the iOS pause copy.
    func testAutomaticExpiryMarkerShowsTheIOSPauseCopy() {
        let raw = "Background refresh failed: Sync was cancelled before it finished. | domain=swift.cancellationerror"
        XCTAssertEqual(
            CompanionPrimaryStatusMessage.sanitized(from: raw, isError: false),
            CompanionSyncNowCompletion.pausedByIOSMessage
        )
    }
}
