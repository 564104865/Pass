import XCTest
@testable import Pass

final class DashboardModelTests: XCTestCase {
    private let suite = UUID().uuidString
    private var model: DashboardModel!
    private var insights: SessionInsights!
    private var coordinator: HandoffCoordinator!
    private let session = ThreadState(filePath: "session")
    private let key = "codex:fixture"

    override func setUp() {
        let defaults = UserDefaults(suiteName: suite)!
        insights = SessionInsights(defaults: defaults)
        coordinator = HandoffCoordinator(defaults: defaults)
        model = DashboardModel()
        model.english = true
        session.threadId = "fixture"
        session.model = "model"
        session.lastEvent = "task_complete"
        session.cwd = "/project"
        session.used = 75
        session.window = 100
    }
    override func tearDown() { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private func reload(locked: Bool = false, deliveries: [String: PendingDelivery] = [:]) {
        model.reload([session], insights: insights, coordinator: coordinator,
                     deliveries: deliveries, locked: locked, title: { _ in "Example" }, project: { $0.cwd })
    }

    func testRefreshUsesSnapshotAndPreservesPreference() throws {
        insights.toggleFavorite(key)
        insights.togglePin(key)
        insights.observe([session])
        reload()
        let row = try XCTUnwrap(model.rows.first)
        XCTAssertEqual(row.status, "Turn complete")
        XCTAssertEqual(row.samples.first?.used, 75)
        XCTAssertTrue(row.favorite && row.pinned)
        XCTAssertEqual(row.project, "/project")
        session.used = 83
        XCTAssertEqual(row.used, 75)
        model.english = false
        reload()
        XCTAssertEqual(model.rows.first?.used, 83)
        XCTAssertEqual(model.rows.first?.status, "本轮完成")
    }

    func testDeliveryAndModalLockDisableSending() {
        reload(locked: true)
        XCTAssertTrue(model.rows[0].busy)
        reload(deliveries: [key: PendingDelivery(file: "fixture", offset: 0, message: "test")])
        XCTAssertTrue(model.rows[0].busy)
        XCTAssertEqual(model.rows[0].status, "Waiting for delivery")
        session.triggering = true
        reload()
        XCTAssertTrue(model.rows[0].busy)
        session.triggering = false
        reload()
        XCTAssertFalse(model.rows[0].busy)
    }

    func testDirectDeliveryLocksBothEndsAcrossRestart() throws {
        var entry = PendingDelivery(file: "previous-path", offset: 0, message: "test")
        entry.destinationToken = HandoffCoordinator.token(key)
        let data = try JSONEncoder().encode(["codex:source": entry])
        let restored = try JSONDecoder().decode([String: PendingDelivery].self, from: data)
        XCTAssertNotNil(restored.pending(for: "codex:source", file: "other"))
        XCTAssertNil(restored.pending(for: "codex:unrelated", file: "other"))
        reload(deliveries: restored)
        XCTAssertTrue(model.rows[0].busy)
        reload(deliveries: [:])
        XCTAssertFalse(model.rows[0].busy)
    }

    func testLegacyDestinationLocksByLogPath() {
        reload(deliveries: ["codex:source": PendingDelivery(file: session.filePath, offset: 0, message: "test")])
        XCTAssertTrue(model.rows[0].busy)
    }

    func testHistoryScopedToProviderAndSession() {
        coordinator.record(key, "任务已启动")
        coordinator.record("claude:fixture", "未启动")
        coordinator.record("codex:other", "未启动")
        reload()
        XCTAssertEqual(model.history.count, 3)
        XCTAssertEqual(model.rows[0].history.count, 1)
        XCTAssertTrue(model.rows[0].history[0].hasSuffix("Task started"))
        coordinator.clearHistory()
        reload()
        XCTAssertTrue(model.history.isEmpty && model.rows[0].history.isEmpty)
    }

    func testIgnoredDoesNotMeanHandedOff() {
        coordinator.postpone(key, session: session, choice: .ignore)
        reload()
        XCTAssertTrue(model.rows[0].ignored)
        XCTAssertFalse(model.rows[0].completed)
        XCTAssertFalse(model.rows[0].needsAttention)
    }

    func testOnlyExplicitRequestsDispatch() {
        var actions = [DashboardAction]()
        model.onAction = { action, id in
            XCTAssertEqual(id, self.key)
            actions.append(action)
        }
        reload()
        reload()
        XCTAssertTrue(actions.isEmpty)
        model.send(.resume, key)
        model.send(.immediate, key)
        XCTAssertEqual(actions, [.resume, .immediate])
        model.onAction = nil
    }

    func testDestinationSurvivesRelaunchWithoutPlaintext() throws {
        var entry = PendingDelivery(file: "fixture", offset: 0, message: "message")
        entry.destinationToken = HandoffCoordinator.token("codex:another-private-id")
        let data = try JSONEncoder().encode(entry)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("another-private-id"))
        let decoded = try JSONDecoder().decode(PendingDelivery.self, from: data)
        insights.linkConfirmed(from: key, destinationToken: try XCTUnwrap(decoded.destinationToken))
        XCTAssertEqual(insights.related(to: key, among: [key, "codex:another-private-id"]), ["codex:another-private-id"])
    }
}
