import Foundation
import XCTest
@testable import Pass

final class MonitorTests: XCTestCase {
    func testDetachedCopyPreservesAllFieldsAndOwnsItsMutations() {
        let original = ThreadState(filePath: "/fixture.jsonl")
        original.provider = .workbuddy
        original.threadId = "thread"
        original.originator = "desktop"
        original.sourceIsDict = true
        original.parentId = "parent"
        original.isDesktopMain = true
        original.isSidechain = true
        original.cwd = "/project"
        original.model = "model"
        original.window = 100
        original.used = 80
        original.totalTokens = 200
        original.requests = 3
        original.compactions = 1
        original.lastEvent = "task_complete"
        original.lastAssistant = "answer"
        original.users = ["question"]
        original.customTitle = "Title"
        original.createdThread = true
        original.lastActivity = Date(timeIntervalSince1970: 100)
        original.handoffDone = true
        original.snoozeUntilPct = 90
        original.snoozeUntilTotal = 250
        original.triggeredAt = Date(timeIntervalSince1970: 200)
        original.triggering = true

        let copy = original.detachedCopy()
        XCTAssertFalse(copy === original)
        XCTAssertEqual(String(reflecting: Mirror(reflecting: copy).children.map { $0.value }),
                       String(reflecting: Mirror(reflecting: original).children.map { $0.value }))
        copy.users.append("another question")
        copy.triggering = false
        XCTAssertEqual(original.users, ["question"])
        XCTAssertTrue(original.triggering)
    }

    func testReloadPublishesIndependentCopiesAndParsesAppendsOnce() throws {
        let monitor = try makeMonitor()
        let file = try codexFile("main", monitor: monitor)
        let initial = """
        {"type":"session_meta","payload":{"id":"main","originator":"Codex Desktop","source":"vscode"}}
        {"type":"token_usage_record"}
        {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":80},"model_context_window":100,"total_token_usage":{"total_tokens":210}}}}
        """ + "\n"
        try Data((initial + #"{"type":"token_usage_"#).utf8).write(to: file)

        let first = try XCTUnwrap(monitor.reloadSync().first)
        first.used = -1
        first.handoffDone = true
        first.users.append("UI edit")
        XCTAssertEqual(monitor.snapshot.first?.used, 80)
        XCTAssertEqual(monitor.snapshot.first?.requests, 1)
        try append("record\"}\n", to: file)

        let second = try XCTUnwrap(monitor.reloadSync().first)
        XCTAssertEqual(second.requests, 2)
        XCTAssertEqual(second.totalTokens, 210)
        XCTAssertEqual(second.used, 80)
        XCTAssertTrue(second.users.isEmpty)
        XCTAssertFalse(second.handoffDone)
        XCTAssertEqual(monitor.reloadSync().first?.requests, 2)

        let update = expectation(description: "coalesced main-thread update")
        monitor.onUpdate = { states in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(states.first?.requests, 2)
            XCTAssertFalse(states.first === second)
            states.first?.used = -2
            XCTAssertEqual(monitor.snapshot.first?.used, 80)
            update.fulfill()
        }
        wait(for: [update], timeout: 2)
    }

    func testTitlesAndActiveSubagentsRefreshFromFixtures() throws {
        let monitor = try makeMonitor()
        let file = try codexFile("child", monitor: monitor)
        let child = #"{"type":"session_meta","payload":{"id":"child","originator":"Codex Desktop","source":{"subagent":{"thread_spawn":{"parent_thread_id":"parent"}}}}}"#
        try Data((child + "\n").utf8).write(to: file)
        let index = monitor.codexHome.appendingPathComponent("session_index.jsonl")
        try Data(#"{"id":"parent","thread_name":"First"}"#.utf8).write(to: index)
        XCTAssertTrue(monitor.reloadSync().isEmpty)
        XCTAssertEqual(monitor.title(for: "parent"), "First")
        XCTAssertTrue(monitor.isSubagentActive(parentId: "parent"))

        try Data(#"{"id":"parent","thread_name":"Second"}"#.utf8).write(to: index)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: index.path)
        try FileManager.default.removeItem(at: file)
        _ = monitor.reloadSync()
        XCTAssertEqual(monitor.title(for: "parent"), "Second")
        XCTAssertFalse(monitor.isSubagentActive(parentId: "parent"))
    }

    func testProjectStatisticsAndLargeLogTitle() throws {
        let monitor = try makeMonitor()
        let claudeDir = monitor.claudeProjectsDir.appendingPathComponent("project")
        let workbuddyDir = monitor.workbuddyProjectsDir.appendingPathComponent("project")
        for dir in [claudeDir, workbuddyDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let claude = """
        {"type":"user","timestamp":"2026-01-02T03:04:05Z","message":{"content":"Claude title"}}
        {"type":"assistant","timestamp":"2026-01-02T03:04:05.123Z","message":{"model":"claude-opus","usage":{"input_tokens":10,"cache_read_input_tokens":20,"cache_creation_input_tokens":30,"output_tokens":4},"stop_reason":"end_turn"}}
        {"type":"system","subtype":"compact_boundary"}
        """ + "\n"
        try Data(claude.utf8).write(to: claudeDir.appendingPathComponent("claude.jsonl"))

        let title = #"{"type":"ai-title","aiTitle":"WorkBuddy title"}"#
        var workbuddy = Data((title + "\n").utf8)
        workbuddy.append(Data(repeating: 0x0A, count: 4_000_000))
        let tail = #"{"type":"message","role":"assistant","providerData":{"model":"gpt-test","rawUsage":{"prompt_tokens":75,"total_tokens":90}}}"#
        workbuddy.append(Data((tail + "\n").utf8))
        try workbuddy.write(to: workbuddyDir.appendingPathComponent("workbuddy.jsonl"))

        for states in [monitor.reloadSync(), monitor.reloadSync()] {
            let claude = try XCTUnwrap(states.first { $0.provider == .claude })
            XCTAssertEqual(claude.used, 60)
            XCTAssertEqual(claude.totalTokens, 64)
            XCTAssertEqual(claude.requests, 1)
            XCTAssertEqual(claude.compactions, 1)
            XCTAssertEqual(claude.lastEvent, "task_complete")
            XCTAssertEqual(monitor.title(for: claude.threadId), "Claude title")

            let workbuddy = try XCTUnwrap(states.first { $0.provider == .workbuddy })
            XCTAssertEqual(workbuddy.used, 75)
            XCTAssertEqual(workbuddy.totalTokens, 90)
            XCTAssertEqual(workbuddy.requests, 1)
            XCTAssertEqual(workbuddy.window, 400_000)
            XCTAssertEqual(monitor.title(for: workbuddy.threadId), "WorkBuddy title")
        }
    }

    private func makeMonitor() throws -> RolloutMonitor {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return RolloutMonitor(
            codexHome: root,
            claudeProjectsDir: root.appendingPathComponent("claude"),
            workbuddyProjectsDir: root.appendingPathComponent("workbuddy")
        )
    }

    private func codexFile(_ id: String, monitor: RolloutMonitor) throws -> URL {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        let year = try XCTUnwrap(parts.year)
        let month = try XCTUnwrap(parts.month)
        let day = try XCTUnwrap(parts.day)
        let dir = monitor.sessionsDir.appendingPathComponent(String(format: "%04d/%02d/%02d", year, month, day))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(id).jsonl")
    }

    private func append(_ text: String, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }
}
