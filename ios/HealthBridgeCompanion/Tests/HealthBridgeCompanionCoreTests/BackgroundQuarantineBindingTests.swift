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
