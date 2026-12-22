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

    func testCodexNameSurvivesHandoffMessagesAndRenames() {
        let thread = ThreadState(filePath: "/fixture.jsonl")
        thread.users = ["【续接】请继续", "最近一条消息"]
        for name in ["Pass 交接 · abc123", "续 · 续 · `项目` **原名** " + String(repeating: "长标题", count: 15)] {
            XCTAssertEqual(AppDelegate.sessionName(for: thread, indexedTitle: name), name)
        }
        XCTAssertEqual(AppDelegate.sessionName(for: thread, indexedTitle: "  "), "最近一条消息")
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

    func testTimestampKeepsLastParseableValueInFileOrder() throws {
        let monitor = try makeMonitor()
        let codex = try codexFile("timestamp-order", monitor: monitor)
        let codexInitial = """
        {"type":"session_meta","payload":{"id":"timestamp-order","originator":"Codex Desktop"}}
        {"type":"event_msg","payload":{},"timestamp":"2026-01-02T03:04:06Z"}
        {"type":"event_msg","payload":{},"timestamp":"2026-01-02T03:04:05Z"}
        {"type":"event_msg","payload":{},"timestamp":"not-a-timestamp"}
        """ + "\n"
        try Data(codexInitial.utf8).write(to: codex)

        let claudeDir = monitor.claudeProjectsDir.appendingPathComponent("timestamps")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        let claude = claudeDir.appendingPathComponent("order.jsonl")
        let claudeInitial = """
        {"type":"user","sessionId":"claude-order","timestamp":"2026-01-02T03:04:06Z","message":{"content":"fixture"}}
        {"type":"assistant","timestamp":"2026-01-02T03:04:05Z","message":{"model":"claude-test","usage":{"input_tokens":1}}}
        {"type":"system","timestamp":"not-a-timestamp"}
        """ + "\n"
        try Data(claudeInitial.utf8).write(to: claude)

        let initial = try isoDate("2026-01-02T03:04:05Z")
        let states = monitor.reloadSync()
        XCTAssertEqual(try XCTUnwrap(states.first { $0.provider == .codex }).lastActivity, initial)
        XCTAssertEqual(try XCTUnwrap(states.first { $0.provider == .claude }).lastActivity, initial)

        let appended = try isoDate("2026-01-02T03:04:04Z")
        try append(#"{"type":"event_msg","payload":{},"timestamp":"2026-01-02T03:04:04Z"}"# + "\n"
                   + #"{"type":"event_msg","payload":{},"timestamp":"still-invalid"}"# + "\n", to: codex)
        try append(#"{"type":"system","timestamp":"2026-01-02T03:04:04Z"}"# + "\n"
                   + #"{"type":"system","timestamp":"still-invalid"}"# + "\n", to: claude)
        let appendedStates = monitor.reloadSync()
        XCTAssertEqual(try XCTUnwrap(appendedStates.first { $0.provider == .codex }).lastActivity, appended)
        XCTAssertEqual(try XCTUnwrap(appendedStates.first { $0.provider == .claude }).lastActivity, appended)
    }

    func testTimestampAppendsAcrossReadChunksAndPartialLines() throws {
        let monitor = try makeMonitor()
        let codex = try codexFile("timestamp-chunks", monitor: monitor)
        let codexInitial = """
        {"type":"session_meta","payload":{"id":"timestamp-chunks","originator":"Codex Desktop"}}
        {"type":"event_msg","payload":{},"timestamp":"2026-01-02T03:04:05Z"}
        """ + "\n"
        try Data(codexInitial.utf8).write(to: codex)

        let claudeDir = monitor.claudeProjectsDir.appendingPathComponent("timestamp-chunks")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        let claude = claudeDir.appendingPathComponent("chunks.jsonl")
        let claudeInitial = """
        {"type":"user","sessionId":"claude-chunks","timestamp":"2026-01-02T03:04:05Z","message":{"content":"fixture"}}
        {"type":"assistant","timestamp":"2026-01-02T03:04:05Z","message":{"model":"claude-test","usage":{"input_tokens":1}}}
        """ + "\n"
        try Data(claudeInitial.utf8).write(to: claude)

        let initial = try isoDate("2026-01-02T03:04:05Z")
        let states = monitor.reloadSync()
        XCTAssertEqual(try XCTUnwrap(states.first { $0.provider == .codex }).lastActivity, initial)
        XCTAssertEqual(try XCTUnwrap(states.first { $0.provider == .claude }).lastActivity, initial)

        let appended = try isoDate("2026-01-02T03:06:07Z")
        let codexAppend = paddedRecord(
            #"{"type":"event_msg","payload":{},"timestamp":"2026-01-02T03:06:07Z"}"#,
            count: 300_000
        )
        let claudeAppend = paddedRecord(
            #"{"type":"system","timestamp":"2026-01-02T03:06:07Z"}"#,
            count: 300_000
        )
        try append(codexAppend, to: codex)
        try append(claudeAppend, to: claude)
        let partialStates = monitor.reloadSync()
        XCTAssertEqual(try XCTUnwrap(partialStates.first { $0.provider == .codex }).lastActivity, initial)
        XCTAssertEqual(try XCTUnwrap(partialStates.first { $0.provider == .claude }).lastActivity, initial)

        try append("\n", to: codex)
        try append("\n", to: claude)
        let completedStates = monitor.reloadSync()
        XCTAssertEqual(try XCTUnwrap(completedStates.first { $0.provider == .codex }).lastActivity, appended)
        XCTAssertEqual(try XCTUnwrap(completedStates.first { $0.provider == .claude }).lastActivity, appended)
    }

    func testLargeProjectLogsAccumulateFromStartAndAcrossChunks() throws {
        try assertLargeProjectLogs(minimumBytes: 5_000_000)
    }

    func testOptional500MBProjectLogs() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PASS_TEST_500MB"] == "1")
        try assertLargeProjectLogs(minimumBytes: 500_000_000)
    }

    private func assertLargeProjectLogs(minimumBytes: Int) throws {
        let monitor = try makeMonitor()
        for provider in [ProviderKind.claude, .workbuddy] {
            let root = provider == .claude ? monitor.claudeProjectsDir : monitor.workbuddyProjectsDir
            let project = root.appendingPathComponent("project")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let file = project.appendingPathComponent("history.jsonl")
            let title: String
            let usage: String
            let newest: String
            let tokensPerRequest: Int
            if provider == .claude {
                title = #"{"type":"user","sessionId":"claude","message":{"content":"Original title"}}"#
                usage = #"{"type":"assistant","message":{"model":"claude-test","usage":{"input_tokens":5,"cache_read_input_tokens":6,"cache_creation_input_tokens":7,"output_tokens":8}}}"#
                newest = #"{"type":"assistant","message":{"content":"跨分块","usage":{"input_tokens":33,"output_tokens":9}}}"#
                tokensPerRequest = 26
            } else {
                title = #"{"type":"ai-title","sessionId":"workbuddy","aiTitle":"Original title"}"#
                usage = #"{"type":"message","role":"assistant","providerData":{"model":"gpt-test","rawUsage":{"prompt_tokens":18,"total_tokens":23}}}"#
                newest = #"{"type":"message","role":"assistant","content":"跨分块","providerData":{"rawUsage":{"prompt_tokens":33,"total_tokens":42}}}"#
                tokensPerRequest = 23
            }
            let row = Data((paddedRecord(usage, count: 16_384) + "\n").utf8)
            let count = (minimumBytes + row.count - 1) / row.count
            try Data((title + "\n").utf8).write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            do {
                defer { try? handle.close() }
                try handle.seekToEnd()
                var batch = Data()
                for _ in 0..<32 { batch.append(row) }
                for _ in 0..<(count / 32) { try handle.write(contentsOf: batch) }
                for _ in 0..<(count % 32) { try handle.write(contentsOf: row) }
                // Put a single record across several chunks and leave it uncommitted at EOF.
                let longRow = paddedRecord(newest, count: 600_000)
                try handle.write(contentsOf: Data(longRow.utf8))
            }
            let first = try XCTUnwrap(monitor.reloadSync().first { $0.provider == provider })
            XCTAssertEqual(first.requests, count)
            XCTAssertEqual(first.totalTokens, count * tokensPerRequest)
            XCTAssertEqual(first.used, 18)
            XCTAssertEqual(monitor.title(for: provider.rawValue), "Original title")

            try append("\n", to: file)
            let second = try XCTUnwrap(monitor.reloadSync().first { $0.provider == provider })
            XCTAssertEqual(second.requests, count + 1)
            XCTAssertEqual(second.totalTokens, count * tokensPerRequest + 42)
            XCTAssertEqual(second.used, 33)
            XCTAssertEqual(second.lastAssistant, "跨分块")
            XCTAssertEqual(monitor.reloadSync().first { $0.provider == provider }?.requests, count + 1)
            try FileManager.default.removeItem(at: file)
        }
    }

    private func paddedRecord(_ record: String, count: Int) -> String {
        let body: Substring = record.dropLast()
        return body + #","padding":""# + String(repeating: "x", count: count) + "\"}"
    }

    private func isoDate(_ value: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: value))
    }

    func testTruncationReplacementAndRegrowthResetState() throws {
        let monitor = try makeMonitor()
        let file = try codexFile("rewrite", monitor: monitor)
        func meta(_ id: String) -> String {
            #"{"type":"session_meta","payload":{"id":"\#(id)","originator":"Codex Desktop"}}"# + "\n"
        }
        let usage = #"{"type":"token_usage_record"}"# + "\n"
        let original = meta("first") + usage + usage + #"{"type":"token_usage_"#
        try Data(original.utf8).write(to: file)
        XCTAssertEqual(monitor.reloadSync().first?.requests, 2)

        // Keep the inode and change the old prefix while growing past the previous EOF.
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data((meta("grown") + usage + String(repeating: "\n", count: original.utf8.count)).utf8))
        try handle.close()
        let grown = try XCTUnwrap(monitor.reloadSync().first)
        XCTAssertEqual(grown.threadId, "grown")
        XCTAssertEqual(grown.requests, 1)

        let shorter = meta("short")
        try Data(shorter.utf8).write(to: file)
        XCTAssertEqual(monitor.reloadSync().first?.requests, 0)

        let before = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        let replacement = meta("other")
        XCTAssertEqual(replacement.utf8.count, shorter.utf8.count)
        try Data(replacement.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: before], ofItemAtPath: file.path)
        XCTAssertEqual(monitor.reloadSync().first?.threadId, "other")
        try append(usage, to: file)
        XCTAssertEqual(monitor.reloadSync().first?.requests, 1)
    }

    func testReloadSyncDiscoversRevivedSessionInOldDateDirectory() throws {
        let monitor = try makeMonitor()
        let file = try codexFile("revived", monitor: monitor, date: Date(timeIntervalSince1970: 1_600_000_000))
        let meta = #"{"type":"session_meta","payload":{"id":"revived","originator":"Codex Desktop"}}"#
        try Data((meta + "\n").utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-72 * 3600)], ofItemAtPath: file.path)
        XCTAssertTrue(monitor.reloadSync().isEmpty)

        try append(#"{"type":"token_usage_record"}"# + "\n", to: file)
        XCTAssertEqual(monitor.reloadSync().first?.threadId, "revived")
        XCTAssertEqual(monitor.reloadSync().first?.requests, 1)
    }

    func testFileEventsDiscoverRevivalAndPublishLatestBurst() throws {
        let monitor = try makeMonitor()
        let oldDate = Date(timeIntervalSince1970: 1_600_000_000)
        let ids = ["revived", "another"]
        let files = try ids.map { id in
            let file = try codexFile(id, monitor: monitor, date: oldDate)
            let meta = #"{"type":"session_meta","payload":{"id":"\#(id)","originator":"Codex Desktop"}}"#
            try Data((meta + "\n").utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-72 * 3600)], ofItemAtPath: file.path)
            return file
        }
        let usage = #"{"type":"token_usage_record"}"# + "\n"
        let baseline = expectation(description: "published baseline")
        monitor.onUpdate = { _ in baseline.fulfill() }
        XCTAssertTrue(monitor.reloadSync().isEmpty)
        wait(for: [baseline], timeout: 2)

        let update = expectation(description: "FSEvents publishes old session with all appended rows")
        let extraUpdate = expectation(description: "no additional publication for the burst")
        extraUpdate.isInverted = true
        var published = false
        monitor.onUpdate = { states in
            if published {
                extraUpdate.fulfill()
                return
            }
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(Set(states.map(\.threadId)), Set(ids))
            XCTAssertEqual(states.map(\.requests), [16, 16])
            published = true
            update.fulfill()
        }
        defer { monitor.onUpdate = nil }
        for file in files { try append(String(repeating: usage, count: 16), to: file) }
        // Feed the same queue entry point as FSEvents without depending on daemon access.
        for _ in 0..<16 {
            for file in files { monitor.receiveFileEvents([(path: file.path, flags: 0)]) }
        }
        wait(for: [update], timeout: 5)
        wait(for: [extraUpdate], timeout: 0.5)
    }

    func testCodexBurstIsScopedAndMixedEventsStillReconcile() throws {
        let monitor = try makeMonitor()
        let file = try codexFile("main", monitor: monitor)
        let meta = #"{"type":"session_meta","payload":{"id":"main","originator":"Codex Desktop"}}"#
        try Data((meta + "\n").utf8).write(to: file)
        let project = monitor.claudeProjectsDir.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let other = project.appendingPathComponent("session.jsonl")
        let usage = #"{"type":"assistant","message":{"model":"claude-test","usage":{"input_tokens":10}}}"# + "\n"
        try Data(usage.utf8).write(to: other)
        let baseline = expectation(description: "baseline")
        monitor.onUpdate = { _ in baseline.fulfill() }
        _ = monitor.reloadSync()
        wait(for: [baseline], timeout: 2)
        defer { monitor.onUpdate = nil }
        try append(usage, to: other)
        for mixed in [false, true] {
            let update = expectation(description: "coalesced events")
            monitor.onUpdate = { states in
                XCTAssertEqual(states.count, 2)
                XCTAssertEqual(states.first { $0.provider == .codex }?.requests, mixed ? 2 : 1)
                XCTAssertEqual(states.first { $0.provider == .claude }?.requests, mixed ? 2 : 1)
                update.fulfill()
            }
            try append(#"{"type":"token_usage_record"}"# + "\n", to: file)
            monitor.receiveFileEvents([(path: file.path, flags: 0)])
            if mixed { monitor.receiveFileEvents([(path: other.path, flags: 0)]) }
            wait(for: [update], timeout: 3)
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

    private func codexFile(_ id: String, monitor: RolloutMonitor, date: Date = Date()) throws -> URL {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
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

extension MonitorTests {
    func testNativeEventsWhenEnabled() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PASS_NATIVE_EVENTS"] == "1")
        let monitor = try makeMonitor()
        let file = try codexFile("native", monitor: monitor)
        let update = expectation(description: "native callback")
        update.assertForOverFulfill = false
        monitor.onUpdate = { states in
            if states.first?.threadId == "native" { update.fulfill() }
        }
        monitor.start()
        try Data((#"{"type":"session_meta","payload":{"id":"native","originator":"Codex Desktop"}}"# + "\n").utf8).write(to: file)
        wait(for: [update], timeout: 8)
        monitor.onUpdate = nil
    }
}

extension MonitorTests {
    func testSnapshotBecomesStaleOnAppendAndPartialLine() throws {
        let monitor = try makeMonitor()
        let file = try codexFile("check", monitor: monitor)
        try Data((#"{"type":"session_meta","payload":{"id":"test","originator":"Codex Desktop"}}"# + "\n").utf8).write(to: file)
        let state = try XCTUnwrap(monitor.reloadSync().first)
        XCTAssertTrue(state.isCurrent())
        try append("{}", to: file)
        XCTAssertFalse(state.isCurrent())
        XCTAssertFalse(try XCTUnwrap(monitor.reloadSync().first).isCurrent())
        try append("\n", to: file)
        XCTAssertTrue(try XCTUnwrap(monitor.reloadSync().first).isCurrent())
    }
}

extension MonitorTests {
    func testOfflineThresholdToEditedDeliveryAcrossRestart() throws {
        let monitor = try makeMonitor()
        let input = try codexFile("original", monitor: monitor)
        let output = input.deletingLastPathComponent().appendingPathComponent("target.jsonl")
        let fixture = """
        {"type":"session_meta","payload":{"id":"original","originator":"Codex Desktop"}}
        {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":9000000}}}}
        {"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"private fixture"}}
        """
        try Data((fixture + "\n").utf8).write(to: input)
        let snapshot = try XCTUnwrap(monitor.reloadSync().first)
        let domain = UUID().uuidString
        let d = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { d.removePersistentDomain(forName: domain) }
        let coordinator = HandoffCoordinator(defaults: d)
        XCTAssertTrue(snapshot.isCurrent())
        XCTAssertTrue(coordinator.canPrompt("codex:original", session: snapshot, now: Date().addingTimeInterval(6)))
        XCTAssertTrue(TriggerRules.matches(snapshot, defaults: d))
        var draft = HandoffDraft(message: HandoffDraft.summary(snapshot, share: true) { "" })
        XCTAssertTrue(draft.message.contains("private fixture"))
        XCTAssertFalse(HandoffRequest.threshold.approved { false })
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertTrue(HandoffRequest.threshold.approved {
            draft.message = "edited"
            return true
        })
        try Data().write(to: output)
        var delivery = PendingDelivery(file: output.path, offset: 0, message: draft.message)
        try append(#"{"type":"event_msg","payload":{"type":"user_message","message":"edited"}}"# + "\n", to: output)
        XCTAssertEqual(delivery.poll(), .received)
        let stored = try JSONEncoder().encode(delivery)
        var restored = try JSONDecoder().decode(PendingDelivery.self, from: stored)
        try append(#"{"type":"event_msg","payload":{"type":"task_started"}}"# + "\n", to: output)
        XCTAssertEqual(restored.poll(), .started)
        XCTAssertFalse(try String(contentsOf: output).contains("private fixture"))
    }
}
