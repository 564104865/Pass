import XCTest
@testable import Pass

final class CoordinatorTests: XCTestCase {
    let now = Date()
    let key = "codex:fixture"
    let suite = UUID().uuidString
    let t = ThreadState(filePath: "fixture")
    var d: UserDefaults!
    var c: HandoffCoordinator!
    override func setUp() {
        d = UserDefaults(suiteName: suite)!
        c = HandoffCoordinator(defaults: d)
        t.lastActivity = now.addingTimeInterval(-10)
        t.lastEvent = "task_complete"
        t.window = 100
        t.used = 85
        t.totalTokens = 1000
    }
    override func tearDown() { d.removePersistentDomain(forName: suite) }

    func testIgnoreSurvivesRestartAndCanBeCleared() {
        c.postpone(key, session: t, choice: .ignore)
        c = HandoffCoordinator(defaults: d)
        XCTAssertFalse(c.canPrompt(key, session: t))
        c.clear(key)
        XCTAssertTrue(c.canPrompt(key, session: t))
    }
    func testTimedReminderFiresAfterNormalIdleCutoff() {
        c.postpone(key, session: t, choice: .fifteen, now: now)
        XCTAssertFalse(c.canPrompt(key, session: t, now: now.addingTimeInterval(899)))
        XCTAssertTrue(c.canPrompt(key, session: t, now: now.addingTimeInterval(900)))
        XCTAssertFalse(c.canPrompt(key, session: t, now: now.addingTimeInterval(2000)))
    }
    func testNextTurnNeedsCompletion() {
        c.postpone(key, session: t, choice: .nextTurn)
        t.lastActivity = now.addingTimeInterval(-6)
        XCTAssertFalse(c.canPrompt(key, session: t))
        t.completedTurns += 1
        XCTAssertTrue(c.canPrompt(key, session: t))
    }
    func testGrowthByWindowOrTotal() {
        c.postpone(key, session: t, choice: .growth)
        t.used = 89
        XCTAssertFalse(c.canPrompt(key, session: t))
        t.used = 90
        XCTAssertTrue(c.canPrompt(key, session: t))
        t.used = 0
        t.totalTokens = 1050
        XCTAssertTrue(c.canPrompt(key, session: t))
    }
    func testNeverPromptBusyOrAbortedSessions() {
        for state in ["task_started","turn_aborted",""] {
            t.lastEvent = state
            XCTAssertFalse(c.canPrompt(key, session: t))
        }
        t.lastEvent = "task_complete"
        t.triggering = true
        XCTAssertFalse(c.canPrompt(key, session: t))
    }
    func testSessionTokenPreservesPersistedKeys() {
        XCTAssertEqual(HandoffCoordinator.token("codex:fixture"), "85c3fc6b228318a88818c4ec")
    }

    func testHistoryIsBoundedAndContainsNoSessionID() {
        for _ in 0..<52 { c.record(key, "已确认") }
        c = HandoffCoordinator(defaults: d)
        XCTAssertEqual(c.history.count, 50)
        XCTAssertFalse(c.history.joined().contains("fixture"))
        c.clearHistory()
        XCTAssertTrue(HandoffCoordinator(defaults: d).history.isEmpty)
    }
    func testDraftPreservesOriginalGoalAfterRollingWindow() {
        t.remember("Original goal")
        for i in 1...12 { t.remember("followup \(i)") }
        let copy = t.detachedCopy()
        XCTAssertEqual(copy.users.count, 5)
        let text = HandoffDraft.summary(copy, share: true) { "git status" }
        XCTAssertTrue(text.contains("Original goal"))
        XCTAssertTrue(text.contains("followup 12"))
        XCTAssertTrue(text.contains("git status"))
    }
    func testNoSharingSkipsGitAndContent() {
        t.remember("secret")
        t.lastAssistant = "secret"
        let text = HandoffDraft.summary(t, share: false) { XCTFail(); return "secret" }
        XCTAssertFalse(text.contains("secret"))
    }
    func testPrivateSummaryByDefault() {
        let url = HandoffDraft.destination(cwd: "/project", project: false)
        XCTAssertTrue(url.path.hasPrefix(Privacy.root.path + "/handoffs/"))
        XCTAssertTrue(HandoffDraft.destination(cwd: "/project", project: true).path.hasPrefix("/project/.omo/handoffs/"))
    }
}
