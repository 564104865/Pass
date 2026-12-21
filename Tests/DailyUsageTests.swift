import XCTest
@testable import Pass

final class DailyUsageTests: XCTestCase {
    private final class CountingDefaults: UserDefaults {
        private(set) var writes = 0

        override func set(_ value: Any?, forKey defaultName: String) {
            writes += 1
            super.set(value, forKey: defaultName)
        }
    }

    private let suite = "DailyUsageTests.\(UUID().uuidString)"
    private let storageKey = "dailyUsage.history"
    private var defaults: CountingDefaults!
    private var usage: DailyUsage!
    private var calendar: Calendar!
    private var today: Date!

    override func setUp() {
        defaults = CountingDefaults(suiteName: suite)!
        usage = DailyUsage(defaults: defaults)
        calendar = Calendar(identifier: .gregorian)
        today = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_768_000_000))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testSevenLocalDaysAndObservationDayAttribution() {
        let thread = makeThread(total: 100)
        usage.observe([thread], now: day(-7))
        thread.totalTokens = 150
        usage.observe([thread], now: day(-6).addingTimeInterval(-1))
        thread.totalTokens = 180
        usage.observe([thread], now: day(-6))
        thread.totalTokens = 200
        usage.observe([thread], now: today)

        let totals = usage.totals(now: today)
        XCTAssertEqual(totals.map(\.day), (-6...0).map { day($0) })
        XCTAssertEqual(totals.map(\.tokens), [30, 0, 0, 0, 0, 0, 20])
        usage.observe([], now: day(7))
        XCTAssertEqual(usage.totals(now: today).map(\.tokens), Array(repeating: 0, count: 7))
    }

    func testRestartAndCounterRollbackPreserveHighWaterMark() {
        let thread = makeThread(total: 100)
        usage.observe([thread], now: today)
        thread.totalTokens = 180
        usage.observe([thread], now: today)
        let restored = DailyUsage(defaults: defaults)
        let writes = defaults.writes

        for total in [180, 20, 100, 180] {
            thread.totalTokens = total
            restored.observe([thread], now: day(1))
        }
        XCTAssertEqual(defaults.writes, writes)
        XCTAssertEqual(restored.totals(now: day(1)).map(\.tokens).suffix(2), [80, 0])

        thread.totalTokens = 220
        restored.observe([thread], now: day(1))
        XCTAssertEqual(restored.totals(now: day(1)).map(\.tokens).suffix(2), [80, 40])
        XCTAssertEqual(defaults.writes, writes + 1)
    }

    func testProviderIsolationDuplicateSnapshotsAndUnsupportedThreads() throws {
        let codex = makeThread(total: 100)
        let duplicate = makeThread(total: 110)
        let claude = makeThread(provider: .claude, total: 10)
        let antigravity = makeThread(provider: .antigravity, total: 50)
        let anonymous = makeThread(id: "", total: 10)
        let threads = [duplicate, codex, claude, antigravity, anonymous]

        usage.observe([antigravity, anonymous], now: today)
        XCTAssertEqual(defaults.writes, 0)
        usage.observe(threads, now: today)
        codex.totalTokens = 130
        duplicate.totalTokens = 120
        claude.totalTokens = 40
        antigravity.totalTokens = 500
        anonymous.totalTokens = 100
        usage.observe(threads, now: today)
        XCTAssertEqual(usage.totals(now: today).last?.tokens, 50)
        XCTAssertEqual(defaults.writes, 2)

        let stored = String(decoding: try XCTUnwrap(defaults.data(forKey: storageKey)), as: UTF8.self)
        XCTAssertTrue(stored.contains(HandoffCoordinator.token("codex:\(codex.threadId)")))
        XCTAssertTrue(stored.contains(HandoffCoordinator.token("claude:\(claude.threadId)")))
        XCTAssertFalse(stored.contains(HandoffCoordinator.token("antigravity:\(antigravity.threadId)")))
        for value in [codex.threadId, codex.filePath, codex.cwd, codex.customTitle, codex.lastAssistant] {
            XCTAssertFalse(stored.contains(value))
        }
    }

    func testReenableDoesNotCountDisabledPeriod() {
        let a = makeThread(total: 100)
        let b = makeThread(provider: .claude, total: 100)
        usage.observe([a,b], now: today)
        a.totalTokens = 110
        usage.observe([a,b], now: today)
        usage.stopMonitoring(["codex"])
        let restored = DailyUsage(defaults: defaults)
        a.totalTokens = 160
        b.totalTokens = 120
        restored.observe([a,b], now: today)
        XCTAssertEqual(restored.totals(now: today).last?.tokens, 30)
    }

    func testClearRemovesTotalsAndBaselinesAcrossRestart() {
        let thread = makeThread(total: 100)
        usage.observe([thread], now: today)
        thread.totalTokens = 150
        usage.observe([thread], now: today)
        defaults.set(true, forKey: "unrelated")

        usage.clearHistory()
        XCTAssertNil(defaults.object(forKey: storageKey))
        XCTAssertTrue(defaults.bool(forKey: "unrelated"))
        let restored = DailyUsage(defaults: defaults)
        for store in [usage!, restored] {
            XCTAssertEqual(store.totals(now: today).last?.tokens, 0)
        }
        restored.observe([thread], now: today)
        XCTAssertEqual(restored.totals(now: today).last?.tokens, 0)
    }

    func testBaselineLimitAndStableRepeatedObservation() throws {
        let threads = (0...512).map { index in
            let thread = makeThread(id: "thread-\(index)", total: 100)
            thread.lastActivity = today.addingTimeInterval(Double(index))
            return thread
        }
        usage.observe(threads, now: today)
        let writes = defaults.writes
        usage.observe(threads, now: day(1))
        XCTAssertEqual(defaults.writes, writes)
        let stored = String(decoding: try XCTUnwrap(defaults.data(forKey: storageKey)), as: UTF8.self)
        XCTAssertFalse(stored.contains(HandoffCoordinator.token("codex:thread-0")))
        XCTAssertTrue(stored.contains(HandoffCoordinator.token("codex:thread-512")))

        threads[0].totalTokens = 150
        threads[512].totalTokens = 130
        usage.observe([threads[0], threads[512]], now: day(1))
        XCTAssertEqual(usage.totals(now: day(1)).last?.tokens, 30)
    }

    private func day(_ offset: Int) -> Date {
        let date = calendar.date(byAdding: .day, value: offset, to: today)!
        return calendar.startOfDay(for: date)
    }

    private func makeThread(id: String = "private-thread-id", provider: ProviderKind = .codex, total: Int) -> ThreadState {
        let thread = ThreadState(filePath: "/private/transcript.jsonl")
        thread.provider = provider
        thread.threadId = id
        thread.totalTokens = total
        thread.cwd = "/private/project"
        thread.customTitle = "private title"
        thread.lastAssistant = "private response"
        return thread
    }
}
