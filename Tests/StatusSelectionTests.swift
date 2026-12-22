import XCTest
@testable import Pass

final class StatusSelectionTests: XCTestCase {
    private func session(
        _ provider: ProviderKind,
        _ used: Int,
        _ window: Int = 100,
        id: String = ""
    ) -> ThreadState {
        let row = ThreadState(filePath: "fixture")
        row.provider = provider
        row.threadId = id
        row.window = window
        row.used = used
        row.totalTokens = max(0, used)
        return row
    }

    func testSelectionUsesTotalsEvenWhenWindowRatiosDisagree() {
        let finished = session(.codex, 99)
        finished.handoffDone = true
        let current = session(.codex, 68)
        let older = session(.codex, 98)
        let other = session(.claude, 120, 200)
        current.totalTokens = 800_000
        other.totalTokens = 100_000
        other.used = 195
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
        XCTAssertNil(StatusSelection.session([empty], source: "auto"))
        let totalOnly = session(.codex, 0, 0)
        totalOnly.totalTokens = 500_000
        XCTAssertTrue(StatusSelection.session([unknown, totalOnly], source: "auto") === totalOnly)
    }

    func testPinnedSourceSelectsExactSessionBeforeProviderCandidates() {
        let pinned = session(.codex, 20, id: "shared")
        pinned.handoffDone = true
        let active = session(.codex, 98, id: "active")
        let otherProvider = session(.claude, 120, 200, id: "shared")
        let rows = [active, otherProvider, pinned]

        let codexSource = StatusSelection.source(for: "codex:shared")
        let claudeSource = StatusSelection.source(for: "claude:shared")

        XCTAssertNotEqual(codexSource, claudeSource)
        XCTAssertTrue(StatusSelection.session(rows, source: codexSource) === pinned)
        XCTAssertTrue(StatusSelection.session(rows, source: claudeSource) === otherProvider)
    }

    func testProviderSelectionKeepsRecencyAndSkipsHandedOffSessions() {
        let finished = session(.codex, 99, id: "finished")
        finished.handoffDone = true
        let firstActive = session(.codex, 40, id: "first")
        let secondActive = session(.codex, 80, id: "second")

        XCTAssertTrue(
            StatusSelection.session([finished, firstActive, secondActive], source: "codex") === firstActive
        )
        XCTAssertTrue(
            StatusSelection.session([firstActive, secondActive], source: "codex") === firstActive
        )
        XCTAssertTrue(StatusSelection.session([finished], source: "codex") === finished)
    }

    func testPinnedSourceWithoutUsageDoesNotFallBackAndRecovers() {
        let pinned = session(.codex, 0, 0, id: "pinned")
        let sameProvider = session(.codex, 90, id: "other")
        let otherProvider = session(.claude, 95, id: "pinned")
        let source = StatusSelection.source(for: "codex:pinned")

        XCTAssertTrue(
            StatusSelection.session([sameProvider, otherProvider, pinned], source: source) === pinned
        )
        XCTAssertNil(StatusSelection.session([sameProvider, otherProvider], source: source))
        XCTAssertTrue(
            StatusSelection.session([sameProvider, pinned, otherProvider], source: source) === pinned
        )
    }

    func testSourceRedactionIsDeterministicAndNotPlaintext() {
        let key = "codex:private-thread-id"
        let source = StatusSelection.source(for: key)

        XCTAssertFalse(source.isEmpty)
        XCTAssertEqual(source, StatusSelection.source(for: key))
        XCTAssertNotEqual(source, key)
        XCTAssertFalse(source.contains("private-thread-id"))
    }
}
