import XCTest
@testable import Pass

final class StatusSelectionTests: XCTestCase {
    private func session(_ provider: ProviderKind, _ used: Int, _ window: Int = 100) -> ThreadState {
        let row = ThreadState(filePath: "fixture")
        row.provider = provider
        row.window = window
        row.used = used
        return row
    }

    func testSelectionMatchesMenuAndUsesRatio() {
        let finished = session(.codex, 99)
        finished.handoffDone = true
        let current = session(.codex, 68)
        let older = session(.codex, 98)
        let other = session(.claude, 120, 200)
        let rows = [finished, current, older, other]
        XCTAssertTrue(StatusSelection.session(rows, source: "auto") === current)
        XCTAssertTrue(StatusSelection.session(rows, source: "claude") === other)
        XCTAssertTrue(StatusSelection.session(rows, source: "workbuddy") === current)
        XCTAssertTrue(StatusSelection.session([finished], source: "auto") === finished)
    }

    func testMissingUsageIsNotZeroPercent() {
        let unknown = session(.antigravity, 0, 0)
        let invalid = session(.claude, -1)
        XCTAssertNil(StatusSelection.session([], source: "auto"))
        XCTAssertNil(StatusSelection.session([invalid], source: "auto"))
        XCTAssertTrue(StatusSelection.session([invalid, unknown], source: "auto") === unknown)
        let empty = session(.codex, 0)
        XCTAssertTrue(StatusSelection.session([unknown, empty], source: "auto") === empty)
    }
}
