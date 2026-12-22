import XCTest
@testable import Pass

final class DashboardLibraryTests: XCTestCase {
    private func row(
        _ id: String, project: String = "/work/project", provider: String = "Codex",
        activity: TimeInterval = 0, used: Int = 20, window: Int = 100, total: Int = 0,
        favorite: Bool = false, pinned: Bool = false, ignored: Bool = false,
        completed: Bool = false, needsAttention: Bool = false
    ) -> DashboardRow {
        DashboardRow(
            id: id, title: "Review \(id)", project: project, provider: provider,
            model: "Swift Model", status: "Turn complete", used: used, window: window,
            total: total, requests: 0, compactions: 0, activity: Date(timeIntervalSince1970: activity),
            favorite: favorite, pinned: pinned, ignored: ignored, busy: false,
            completed: completed, needsAttention: needsAttention, samples: [], history: [], links: []
        )
    }

    private func ids(
        _ rows: [DashboardRow], section: DashboardSection = .all,
        tab: DashboardTab = .recent, query: String = ""
    ) -> [String] {
        DashboardLibrary.groups(rows, section: section, tab: tab, query: query, remainingFirst: false)
            .flatMap { $0.rows.map(\.id) }
    }

    func testSectionsAndTabsIntersectUsingIndependentFlags() {
        let rows = [
            row("plain"),
            row("pinned", favorite: true, pinned: true),
            row("ignored", provider: "Claude", ignored: true, completed: true, needsAttention: true),
            row("completed", favorite: true, completed: true)
        ]

        XCTAssertEqual(ids(rows), ["plain", "pinned", "ignored", "completed"])
        XCTAssertEqual(ids(rows, tab: .pinned), ["pinned"])
        XCTAssertEqual(ids(rows, tab: .ignored), ["ignored"])
        XCTAssertEqual(ids(rows, tab: .completed), ["ignored", "completed"])
        XCTAssertEqual(ids(rows, section: .favorites), ["pinned", "completed"])
        XCTAssertEqual(ids(rows, section: .favorites, tab: .completed), ["completed"])
        XCTAssertEqual(ids(rows, section: .attention, tab: .ignored), ["ignored"])
        XCTAssertEqual(ids(rows, section: .provider("Claude")), ["ignored"])
        XCTAssertEqual(ids(rows, section: .provider("Claude"), tab: .pinned), [])
        XCTAssertEqual(ids(rows, section: .history), [])
    }

    func testSearchRequiresAllTermsAcrossSearchableFields() {
        let rows = [row("one"), row("two", project: "/elsewhere", provider: "Claude")]

        XCTAssertEqual(ids(rows, query: "  ReVIEW\tCODEX\nwork  swift COMPLETE "), ["one"])
        XCTAssertEqual(ids(rows, query: "review missing"), [])
        XCTAssertEqual(ids(rows, query: " \t\n "), ["one", "two"])
    }

    func testRecencyMergesFullPathsAndPreservesInputOrderForTies() {
        let rows = [
            row("old", project: "/z/project", activity: 1),
            row("other", project: "/a/project", activity: 5),
            row("newest", project: "/z/project", activity: 5, pinned: true),
            row("same-time", project: "/z/project", activity: 5, ignored: true),
            row("latest", project: "/m/project", activity: 6)
        ]
        let groups = DashboardLibrary.groups(rows, section: .all, tab: .recent, query: "", remainingFirst: false)

        XCTAssertEqual(groups.map(\.id), ["/m/project", "/z/project", "/a/project"])
        XCTAssertEqual(groups.map { $0.rows.map(\.id) }, [["latest"], ["newest", "same-time", "old"], ["other"]])
    }

    func testRemainingSortUsesLowestKnownRatioAndKeepsUnknownLast() {
        let rows = [
            row("unknown-group", project: "/unknown", activity: 9, window: 0),
            row("unknown-row", activity: 8, window: -1),
            row("equal-first", activity: 1, used: 80),
            row("other-project", project: "/other", activity: 10, used: 150, window: 200),
            row("equal-second", activity: 7, used: 160, window: 200),
            row("empty", activity: 6, used: 0)
        ]
        let groups = DashboardLibrary.groups(rows, section: .all, tab: .recent, query: "", remainingFirst: true)

        XCTAssertEqual(groups.map(\.id), ["/work/project", "/other", "/unknown"])
        XCTAssertEqual(groups.map { $0.rows.map(\.id) }, [
            ["equal-first", "equal-second", "empty", "unknown-row"], ["other-project"], ["unknown-group"]
        ])
    }

    func testTotalFirstSortsRowsAndGroupsByCumulativeTotalAndKeepsAntigravityLast() {
        let rows = [
            row("alpha-low", project: "/alpha", total: 20),
            row("alpha-first", project: "/alpha", total: 50),
            row("alpha-antigravity", project: "/alpha", provider: "Antigravity", total: 999),
            row("beta-low", project: "/beta", total: 60),
            row("alpha-second", project: "/alpha", total: 50),
            row("beta-high", project: "/beta", total: 70),
            row("gamma-antigravity", project: "/gamma", provider: "Antigravity", total: 999)
        ]
        let groups = DashboardLibrary.groups(
            rows, section: .all, tab: .recent, query: "", remainingFirst: false, totalFirst: true
        )

        XCTAssertEqual(groups.map(\.id), ["/beta", "/alpha", "/gamma"])
        XCTAssertEqual(groups.map { $0.rows.map(\.id) }, [
            ["beta-high", "beta-low"],
            ["alpha-first", "alpha-second", "alpha-low", "alpha-antigravity"],
            ["gamma-antigravity"]
        ])
    }
}
