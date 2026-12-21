import XCTest
@testable import Pass

final class HandoffContentTests: XCTestCase {
    private let session = ThreadState(filePath: "fixture")

    private func message(_ template: String = Prefs.defaultTemplate, queue: Bool = false, share: Bool = true) -> String {
        HandoffDraft.compose(session, template: template, queue: queue, share: share,
                             title: "Title {cwd}", cwd: "/Demo/Atlas", project: "Atlas") {
            XCTAssertTrue(share)
            return "## main"
        }
    }

    func testRoutingAndNoRecursion() {
        let direct = message()
        XCTAssertFalse(direct.contains("创建一个新会话"))
        XCTAssertTrue(direct.hasPrefix("【续接】"))
        let queued = message(queue: true)
        XCTAssertTrue(queued.hasPrefix("【自动交接】"))
        XCTAssertTrue(queued.hasSuffix(direct))
        session.remember(queued)
        session.remember(direct)
        session.remember("Build the settings page")
        for i in 1...8 { session.remember("check \(i)") }
        let next = message()
        XCTAssertTrue(next.contains("Build the settings page"))
        XCTAssertFalse(next.contains("原会话只负责"))
        XCTAssertEqual(next.components(separatedBy: "【会话交接摘要】").count, 2)
    }

    func testTemplateIsExpandedOnlyOnce() {
        session.used = 25
        session.window = 100
        session.threadId = "demo"
        let text = message("{title} {project} {cwd} {thread_id} {used} {window} {remaining} {pct} {rem_pct} {custom}")
        XCTAssertTrue(text.contains("Title {cwd} Atlas /Demo/Atlas demo 25 100 75 25 75 {custom}"))
        XCTAssertFalse(text.contains("工作目录"))
    }

    func testPrivateDefaultAndExplicitVariables() {
        session.remember("private request")
        session.lastAssistant = "private response"
        let text = message(share: false)
        for fragment in ["private", "Atlas", "Title", "## main"] { XCTAssertFalse(text.contains(fragment)) }
        XCTAssertTrue(message("{title} {cwd}", share: false).contains("Pass /Demo/Atlas"))
    }

    func testMultilineHistoryIsQuotedAndKeepsFinalResult() {
        session.remember("Goal\n## Details")
        session.lastAssistant = "Start" + String(repeating: "x", count: 3000) + "Tests pending"
        let text = message()
        XCTAssertTrue(text.contains("> Goal\n> ## Details"))
        XCTAssertTrue(text.contains("中间省略"))
        XCTAssertTrue(text.contains("Tests pending"))
        XCTAssertTrue(text.contains("> ## main"))
    }

    func testOnlyStockTemplatesAreMigrated() {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        for original in [Prefs.previousTemplate, Prefs.oldDefaultTemplate] {
            defaults.set(original, forKey: Prefs.messageTemplate)
            Prefs.register(in: defaults)
            XCTAssertEqual(defaults.string(forKey: Prefs.messageTemplate), Prefs.defaultTemplate)
        }
        let custom = "自定义 codex-handoff 已用 {pct}%"
        defaults.set(custom, forKey: Prefs.messageTemplate)
        Prefs.register(in: defaults)
        XCTAssertEqual(defaults.string(forKey: Prefs.messageTemplate), custom)
        XCTAssertTrue(message(custom).contains("自定义 codex-handoff"))
    }
}
