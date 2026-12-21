import Foundation
import SQLite3
import XCTest
@testable import Pass

final class AntigravityTests: XCTestCase {
    func testIndexAndClipboardPrivacy() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = root.appendingPathComponent("index.db")
        XCTAssertTrue(AntigravityProvider.sessions(at: dbURL).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbURL.path))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertTrue(AntigravityProvider.sessions(at: dbURL).isEmpty)
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries(conversation_id TEXT, title TEXT, workspace_uris TEXT,
          last_modified_time DATETIME, not_fully_idle INTEGER, parent_conversation_id TEXT,
          nesting_depth INTEGER, killed INTEGER, preview TEXT);
        INSERT INTO conversation_summaries VALUES
          ('sample','Test title','["file:///Demo%20Test"]','2026-01-02 03:04:05+00:00',1,'',0,0,'private'),
          ('child','child','','',0,'sample',1,0,''),
          ('killed','killed','','',0,'',0,1,'');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let monitor = RolloutMonitor(codexHome: root, claudeProjectsDir: root, workbuddyProjectsDir: root, antigravityDB: dbURL)
        let rows = monitor.reloadSync()
        XCTAssertEqual(rows.count, 1)
        let session = try XCTUnwrap(rows.first)
        XCTAssertEqual(session.provider, .antigravity)
        XCTAssertEqual(session.cwd, "/Demo Test")
        XCTAssertEqual(session.threadId, "sample")
        XCTAssertEqual(session.lastEvent, "task_started")
        XCTAssertGreaterThan(session.lastActivity.timeIntervalSince1970, 0)
        XCTAssertEqual(session.window, 0)
        XCTAssertNil(session.stepCount)
        monitor.setDisabled(["antigravity"])
        XCTAssertTrue(monitor.reloadSync().isEmpty)
        XCTAssertEqual(sqlite3_exec(db, "ALTER TABLE conversation_summaries ADD COLUMN step_count INTEGER DEFAULT 17", nil, nil, nil), SQLITE_OK)
        monitor.setDisabled([])
        XCTAssertEqual(monitor.reloadSync().first?.stepCount, 17)
        session.totalTokens = Int.max
        XCTAssertFalse(TriggerRules.matches(session))
        let message = AntigravityProvider.handoff(session, share: true)
        XCTAssertTrue(message.contains("Test title"))
        XCTAssertFalse(message.contains("private"))
        session.customTitle = "Test title\nNew line\u{2028}Separator"
        let lines = AntigravityProvider.handoff(session, share: true).components(separatedBy: .newlines)
        XCTAssertEqual(lines.count, 3)
        let fields = try JSONDecoder().decode([String: String].self, from: Data(lines.last!.utf8))
        XCTAssertEqual(fields["title"], "Test title New line Separator")
        let hidden = AntigravityProvider.handoff(session, share: false)
        XCTAssertFalse(hidden.contains("Test title"))
        XCTAssertFalse(hidden.contains("Demo"))
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM conversation_summaries", nil, nil, nil), SQLITE_OK)
        XCTAssertTrue(monitor.reloadSync().isEmpty)
    }
}
