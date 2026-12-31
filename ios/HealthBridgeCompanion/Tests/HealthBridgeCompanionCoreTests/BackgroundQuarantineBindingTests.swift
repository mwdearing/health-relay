import XCTest
@testable import HealthBridgeCompanionCore

final class BackgroundQuarantineBindingTests: XCTestCase {
    func testMissingBindingRefusesTheQuarantine() {
        XCTAssertThrowsError(try BackgroundQuarantineBinding.require(nil)) { error in
            XCTAssertEqual(error as? BackgroundQuarantineBinding.Failure, .receiverBindingMissing)
        }
    }

    func testPresentBindingIsReturnedSoTheCheckpointCanBeApplied() throws {
        XCTAssertEqual(try BackgroundQuarantineBinding.require("binding-A"), "binding-A")
    }
}

final class DirectUploadFinalizerMissingBindingTests: XCTestCase {
    private func rejectedDescriptor() -> DirectUploadCompletionDescriptor {
        DirectUploadCompletionDescriptor(
            itemID: "item-1",
            receiverGeneration: "gen-1",
            receiverBindingID: "binding-A"
        )
    }

    func testMissingBindingReturnsRetainedWithoutRetiringOrThrowing() throws {
        var quarantineAttempted = false
        var retired = false
        // 413 is a permanent rejection that needs no response body, so the quarantine path runs.
        let outcome = try DirectUploadFinalizer.finish(
            descriptor: rejectedDescriptor(),
            completion: BackgroundUploadTaskCompletion(
                statusCode: 413,
                hadTransportError: false,
                sleepMinimumResetEpoch: nil
            ),
            currentReceiverGeneration: "gen-1",
            currentReceiverBindingID: "binding-A",
            recoverSleepBaseline: { _, _ in },
            retire: { _, _ in retired = true },
            quarantine: { _, _, _ in
                quarantineAttempted = true
                throw BackgroundQuarantineBinding.Failure.receiverBindingMissing
            }
        )
        XCTAssertTrue(quarantineAttempted, "the rejection must reach the quarantine closure")
        XCTAssertEqual(outcome, .retained)
        XCTAssertFalse(retired)
    }
}
