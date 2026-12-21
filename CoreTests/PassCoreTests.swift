import XCTest
import PassCore

final class PassCoreTests: XCTestCase {
    func testConsent() {
        for request in [HandoffRequest.threshold, .resume] {
            var asks = 0
            XCTAssertFalse(request.approved { asks += 1; return false })
            XCTAssertTrue(request.approved { asks += 1; return true })
            XCTAssertEqual(asks, 2)
        }
        XCTAssertTrue(HandoffRequest.immediate.approved { XCTFail(); return false })
    }

    func testUnknownUsageDoesNotTrigger() {
        XCTAssertNil(ContextUsage.remaining(used: 0, window: 100))
        XCTAssertNil(ContextUsage.remaining(used: 20, window: 0))
        XCTAssertEqual(ContextUsage.remaining(used: 105, window: 100), 0)
        XCTAssertEqual(ContextUsage.remaining(used: 20, window: 100), 80)
    }

    func testMetadataOnlyProvider() {
        XCTAssertFalse(ProviderKind.antigravity.supportsAutoHandoff)
        XCTAssertFalse(ProviderKind.antigravity.supportsAutoInject)
        XCTAssertTrue(ProviderKind.codex.supportsAutoHandoff)
    }
}
