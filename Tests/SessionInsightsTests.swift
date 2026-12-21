import XCTest
@testable import Pass

final class SessionInsightsTests: XCTestCase {
    private let suite = "SessionInsightsTests.\(UUID().uuidString)"
    private let now = Date(timeIntervalSince1970: 1_000)
    private let key = "codex:private-thread-identifier"
    private var defaults: UserDefaults!
    private var insights: SessionInsights!

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)!
        insights = SessionInsights(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testSamplesOnlyChangedUsageAtSamplingIntervals() {
        let thread = makeThread()
        insights.observe([thread], now: now)
        thread.used = 20
        insights.observe([thread], now: now.addingTimeInterval(29))
        XCTAssertEqual(insights.samples(for: key).map(\.used), [10])

        let next = now.addingTimeInterval(30)
        insights.observe([thread], now: next)
        insights.observe([thread], now: now.addingTimeInterval(60))
        XCTAssertEqual(SessionInsights(defaults: defaults).samples(for: key), [
            UsagePoint(date: now, used: 10, window: 100, total: 50),
            UsagePoint(date: next, used: 20, window: 100, total: 50)
        ])

        thread.used = 0
        thread.totalTokens = 80
        insights.observe([thread], now: now.addingTimeInterval(90))
        XCTAssertEqual(insights.samples(for: key).last?.used, 0)
        XCTAssertEqual(insights.samples(for: key).last?.total, 80)
    }

    func testSampleRetentionAcrossThreadsAndObservations() {
        let thread = makeThread()
        for i in 0..<65 {
            thread.used = i
            insights.observe([thread], now: now.addingTimeInterval(Double(i * 30)))
        }
        let points = SessionInsights(defaults: defaults).samples(for: key)
        XCTAssertEqual(points.map(\.used), Array(5..<65))
        XCTAssertEqual(Set(points.map(\.id)).count, 60)

        let newcomers = (0..<130).map { i in
            let current = makeThread(id: "new-\(i)")
            current.lastActivity = now.addingTimeInterval(Double(i))
            return current
        }
        insights.observe(newcomers, now: now.addingTimeInterval(65 * 30))
        let restored = SessionInsights(defaults: defaults)
        XCTAssertTrue(restored.samples(for: key).isEmpty)
        XCTAssertTrue(restored.samples(for: "codex:new-1").isEmpty)
        XCTAssertEqual(restored.samples(for: "codex:new-2").count, 1)
        XCTAssertEqual(restored.samples(for: "codex:new-129").count, 1)
    }

    func testProviderKeysAndPreferencesPersistIndependently() {
        let codex = makeThread()
        let claude = makeThread(provider: .claude)
        claude.used = 30
        insights.observe([codex, claude, makeThread(id: "")], now: now)
        insights.toggleFavorite(key)
        let claudeKey = "claude:\(claude.threadId)"
        insights.togglePin(claudeKey)

        let restored = SessionInsights(defaults: defaults)
        XCTAssertEqual(restored.samples(for: key).first?.used, 10)
        XCTAssertEqual(restored.samples(for: claudeKey).first?.used, 30)
        XCTAssertTrue(restored.samples(for: "codex:").isEmpty)
        XCTAssertTrue(restored.isFavorite(key))
        XCTAssertFalse(restored.isPinned(key))
        XCTAssertFalse(restored.isFavorite(claudeKey))
        XCTAssertTrue(restored.isPinned(claudeKey))

        restored.toggleFavorite(key)
        restored.togglePin(claudeKey)
        let afterToggle = SessionInsights(defaults: defaults)
        XCTAssertFalse(afterToggle.isFavorite(key))
        XCTAssertFalse(afterToggle.isPinned(claudeKey))
    }

    func testLinksResolveBothWaysAgainstAvailableKeys() {
        let previous = "claude:previous"
        let next = "codex:next"
        insights.link(from: previous, to: key)
        insights.link(from: key, to: next)
        insights.link(from: key, to: next)
        insights.link(from: key, to: key)
        let restored = SessionInsights(defaults: defaults)
        XCTAssertEqual(restored.related(to: key, among: [next, previous, key, next, "codex:other"]), [next, previous])
        XCTAssertEqual(restored.related(to: next, among: [key, previous]), [key])
        XCTAssertTrue(restored.related(to: key, among: [key]).isEmpty)
    }

    func testLinkRetentionKeepsNewestRelationships() {
        for i in 0..<257 { insights.link(from: key, to: "claude:next-\(i)") }
        let restored = SessionInsights(defaults: defaults)
        let candidates = (0..<257).map { "claude:next-\($0)" }
        XCTAssertEqual(restored.related(to: key, among: candidates), Array(candidates.dropFirst()))
    }

    func testStoredIdentitiesAreDigestsAndClearHistoryKeepsPreferences() throws {
        let thread = makeThread()
        thread.cwd = "/private/project-name"
        thread.customTitle = "private title"
        thread.remember("private user message")
        thread.lastAssistant = "private response"
        let next = "claude:private-destination"
        insights.observe([thread], now: now)
        insights.toggleFavorite(key)
        insights.togglePin(key)
        insights.link(from: key, to: next)

        let domain = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        let stored = domain.values.map { value in
            (value as? Data).map { String(decoding: $0, as: UTF8.self) } ?? String(describing: value)
        }.joined()
        for privateValue in [thread.threadId, thread.filePath, thread.cwd, thread.customTitle,
                             thread.firstRequest, thread.lastAssistant, next] {
            XCTAssertFalse(stored.contains(privateValue))
        }
        XCTAssertTrue(stored.contains(HandoffCoordinator.token(key)))
        XCTAssertTrue(stored.contains(HandoffCoordinator.token(next)))

        insights.clearHistory()
        let restored = SessionInsights(defaults: defaults)
        for store in [insights!, restored] {
            XCTAssertTrue(store.samples(for: key).isEmpty)
            XCTAssertTrue(store.related(to: key, among: [next]).isEmpty)
            XCTAssertTrue(store.isFavorite(key))
            XCTAssertTrue(store.isPinned(key))
        }
        insights.observe([thread], now: now)
        XCTAssertEqual(insights.samples(for: key).count, 1)
    }

    private func makeThread(id: String = "private-thread-identifier", provider: ProviderKind = .codex) -> ThreadState {
        let thread = ThreadState(filePath: "/private/transcript.jsonl")
        thread.threadId = id
        thread.provider = provider
        thread.used = 10
        thread.window = 100
        thread.totalTokens = 50
        return thread
    }
}
