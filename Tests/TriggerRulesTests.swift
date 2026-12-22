import Foundation
import XCTest
@testable import Pass

final class TriggerRulesTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "Pass.TriggerRulesTests.\(UUID())"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        TriggerRules.reset(in: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testProgressUsesOnlyTheActiveCumulativeThreshold() throws {
        XCTAssertEqual(TriggerRules.totalLimit(for: .codex, defaults: defaults), 9_000_000)
        XCTAssertNil(TriggerRules.totalLimit(for: .antigravity, defaults: defaults))
        try save(.codex, .all, [.totalTokens: "2m", .remainingPct: "10"])
        XCTAssertEqual(TriggerRules.totalLimit(for: .codex, defaults: defaults), 2_000_000)
        defaults.set("remainingPct", forKey: Prefs.triggerMode)
        XCTAssertNil(TriggerRules.totalLimit(for: .claude, defaults: defaults))
        XCTAssertEqual(TriggerRules.totalLimit(for: .codex, defaults: defaults), 2_000_000)
        try save(.codex, .any, [.remainingTokens: "30000"])
        XCTAssertNil(TriggerRules.totalLimit(for: .codex, defaults: defaults))
    }

    func testInheritedTotalUsesOnlyCumulativeTokens() {
        let t = thread(total: 8_999_999)
        XCTAssertFalse(matches(t))
        t.totalTokens += 1
        XCTAssertTrue(matches(t))
        XCTAssertTrue(reason(t).contains("累计"))
    }

    func testInheritedRemainingPercentUsesPreferenceAndInclusiveBoundary() {
        defaults.set("remainingPct", forKey: Prefs.triggerMode)
        defaults.set(12.5, forKey: Prefs.remainingPctThreshold)
        let t = thread(window: 800, used: 699)
        XCTAssertFalse(matches(t))
        t.used = 700
        XCTAssertTrue(matches(t))
        XCTAssertTrue(reason(t).contains("12.5% ≤ 12.5%"))
    }

    func testInheritedRemainingTokensUsesPreferenceAndInclusiveBoundary() {
        defaults.set("remainingTokens", forKey: Prefs.triggerMode)
        defaults.set(100, forKey: Prefs.remainingThreshold)
        let t = thread(window: 1_000, used: 899)
        XCTAssertFalse(matches(t))
        t.used = 900
        XCTAssertTrue(matches(t))
    }

    func testSevenPercentMatchesAtTheExactBoundary() throws {
        try save(.codex, .any, [.remainingPct: "7"])
        let t = thread(window: 100, used: 92)
        XCTAssertFalse(matches(t))
        t.used = 93
        XCTAssertTrue(matches(t))
    }

    func testMissingWindowOrUsageCannotMeetRemainingConditions() throws {
        try save(.codex, .all, [.remainingPct: "100", .remainingTokens: "100"])
        XCTAssertFalse(matches(thread(window: 0, used: 50)))
        XCTAssertFalse(matches(thread(window: 100, used: 0)))
        XCTAssertFalse(matches(thread(window: 100, used: -1)))
        let t = thread(window: 100, used: 101)
        XCTAssertTrue(matches(t))
        XCTAssertTrue(reason(t).contains("剩余 0 tokens"))
    }

    func testAnyConditionCanMatchWhileAnotherMetricIsUnavailable() throws {
        try save(.codex, .any, [.remainingPct: "12", .compactions: "2"])
        let t = thread(compactions: 1)
        XCTAssertFalse(matches(t))
        XCTAssertEqual(reason(t), "")
        t.compactions = 2
        XCTAssertTrue(matches(t))
        XCTAssertTrue(reason(t).contains("压缩 2 次 ≥ 2 次"))
        XCTAssertFalse(reason(t).contains("剩余"))
    }

    func testAllConditionsMustMatchAndReasonListsThemInMetricOrder() throws {
        try save(.claude, .all, [.remainingTokens: "1k", .totalTokens: "1.5m", .compactions: "2"])
        let t = thread(.claude, window: 10_000, used: 9_000, total: 1_499_999, compactions: 2)
        XCTAssertFalse(matches(t))
        t.totalTokens += 1
        XCTAssertTrue(matches(t))
        XCTAssertEqual(reason(t), "全部条件 · 剩余 1000 tokens ≤ 1000 tokens、累计 1500000 tokens ≥ 1500000 tokens、压缩 2 次 ≥ 2 次")
        t.window = 0
        XCTAssertFalse(matches(t))
    }

    func testOverridesAreIndependentAndInheritRemovesOnlyOnePlatform() throws {
        try save(.codex, .all, [.totalTokens: "10"])
        try save(.claude, .all, [.totalTokens: "20"])
        XCTAssertTrue(matches(thread(.codex, total: 10)))
        XCTAssertFalse(matches(thread(.claude, total: 10)))
        XCTAssertTrue(matches(thread(.claude, total: 20)))
        XCTAssertFalse(matches(thread(.workbuddy, total: 10)))
        XCTAssertTrue(matches(thread(.workbuddy, total: 9_000_000)))

        try save(.codex, .inherit)
        XCTAssertFalse(matches(thread(.codex, total: 10)))
        XCTAssertTrue(matches(thread(.claude, total: 20)))
    }

    func testBlankFieldsAreOmittedAndWhitespaceIsTrimmed() throws {
        try save(.workbuddy, .all, [.remainingPct: " \n", .totalTokens: " 900K "])
        XCTAssertTrue(matches(thread(.workbuddy, total: 900_000)))
    }

    func testInvalidThresholdsCannotOverwriteSavedRule() throws {
        try save(.codex, .any, [.compactions: "1"])
        let invalid: [(TriggerRules.Metric, String)] = [
            (.remainingPct, "nan"), (.remainingPct, "inf"), (.remainingPct, "0"),
            (.remainingPct, "100.01"), (.remainingPct, "-1"), (.remainingTokens, "0"),
            (.remainingTokens, "2.5"), (.totalTokens, "0.0001k"),
            (.totalTokens, "\(Int.max)k"), (.totalTokens, "4m extra"),
            (.compactions, "1k"), (.compactions, "-1"), (.compactions, "1.5"),
        ]
        for (metric, value) in invalid {
            XCTAssertThrowsError(try save(.codex, .all, [metric: value]), "\(metric): \(value)")
        }
        XCTAssertTrue(matches(thread(compactions: 1)))
    }

    func testEmptyCombinationRejectsEntireSave() throws {
        try save(.claude, .any, [.compactions: "1"])
        XCTAssertThrowsError(try TriggerRules.save([
            .codex: .init(mode: .all, thresholds: [.compactions: "1"]),
            .claude: .init(mode: .all, thresholds: [.compactions: " "]),
        ], defaults: defaults))
        XCTAssertFalse(matches(thread(compactions: 1)))
        XCTAssertTrue(matches(thread(.claude, compactions: 1)))
    }

    func testLargeTokenThresholdKeepsIntegerPrecision() throws {
        try save(.codex, .any, [.totalTokens: String(Int.max)])
        let t = thread(total: Int.max - 1)
        XCTAssertFalse(matches(t))
        t.totalTokens = Int.max
        XCTAssertTrue(matches(t))
    }

    func testResetRestoresExistingTriggerKeysAndClearsOverrides() throws {
        defaults.set("remainingPct", forKey: Prefs.triggerMode)
        defaults.set(25, forKey: Prefs.remainingPctThreshold)
        defaults.set(1_000, forKey: Prefs.remainingThreshold)
        defaults.set(1, forKey: Prefs.totalTokensThreshold)
        defaults.set(true, forKey: Prefs.paused)
        try save(.claude, .any, [.compactions: "1"])
        XCTAssertTrue(matches(thread(.claude, compactions: 1)))

        TriggerRules.reset(in: defaults)

        XCTAssertEqual(defaults.string(forKey: Prefs.triggerMode), "totalTokens")
        XCTAssertEqual(defaults.double(forKey: Prefs.remainingPctThreshold), 12)
        XCTAssertEqual(defaults.integer(forKey: Prefs.remainingThreshold), 30_000)
        XCTAssertEqual(defaults.integer(forKey: Prefs.totalTokensThreshold), 9_000_000)
        XCTAssertTrue(defaults.bool(forKey: Prefs.paused))
        XCTAssertFalse(matches(thread(.claude, compactions: 1)))
        XCTAssertTrue(matches(thread(.claude, total: 9_000_000)))
    }

    func testRejectUnsupportedConditions() {
        XCTAssertThrowsError(try save(.workbuddy, .any, [.compactions: "1"]))
        XCTAssertThrowsError(try save(.zcode, .any, [.totalTokens: "1"]))
    }

    private func save(_ provider: ProviderKind, _ mode: TriggerRules.Mode,
                      _ thresholds: [TriggerRules.Metric: String] = [:]) throws {
        try TriggerRules.save([provider: .init(mode: mode, thresholds: thresholds)], defaults: defaults)
    }

    private func matches(_ t: ThreadState) -> Bool {
        TriggerRules.matches(t, defaults: defaults)
    }

    private func reason(_ t: ThreadState) -> String {
        TriggerRules.reason(t, defaults: defaults)
    }

    private func thread(_ provider: ProviderKind = .codex, window: Int = 0, used: Int = 0,
                        total: Int = 0, compactions: Int = 0) -> ThreadState {
        let t = ThreadState(filePath: "/fixture.jsonl")
        t.provider = provider
        t.window = window
        t.used = used
        t.totalTokens = total
        t.compactions = compactions
        return t
    }
}
