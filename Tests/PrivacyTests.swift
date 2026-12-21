import XCTest
@testable import Pass

final class PrivacyTests: XCTestCase {
    private var root: URL!
    override func setUp() {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func testMigrationOnlyCopiesKnownMissingKeys() throws {
        let name = UUID().uuidString
        let d = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        d.set(true, forKey: Prefs.paused)
        Privacy.migrate([Prefs.paused: false, Prefs.totalTokensThreshold: 456, "autoConfirm": true,
                         "pendingDeliveries": Data([1]), "unknown": "ignored"], into: d, domain: name)
        XCTAssertTrue(d.bool(forKey: Prefs.paused))
        XCTAssertEqual(d.integer(forKey: Prefs.totalTokensThreshold), 456)
        XCTAssertEqual(d.data(forKey: "pendingDeliveries"), Data([1]))
        XCTAssertNil(d.object(forKey: "autoConfirm"))
        XCTAssertNil(d.object(forKey: "unknown"))
    }

    func testPrivatePermissionsAndNoOverwrite() throws {
        let file = root.appendingPathComponent("test")
        try Privacy.write("private", to: file)
        XCTAssertThrowsError(try Privacy.write("replace", to: file))
        XCTAssertEqual(try String(contentsOf: file), "private")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
    }

    func testLogDropsAllUntrustedContent() throws {
        let file = root.appendingPathComponent("test")
        try Privacy.appendLog("claude --bg sensitive\nmore", at: file)
        try Privacy.appendLog("sensitive", at: file)
        let text = try String(contentsOf: file)
        XCTAssertFalse(text.contains("sensitive"))
        XCTAssertTrue(text.contains("claude"))
        XCTAssertFalse(text.contains("more"))
    }

    func testLogSizeIsBounded() throws {
        let file = root.appendingPathComponent("test")
        for _ in 0..<100 { try Privacy.appendLog("thread", at: file, limit: 120) }
        XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 120)
    }

    func testOnlyExpiredGeneratedFilesRemoved() throws {
        let old = root.appendingPathComponent("handoff-\(UUID().uuidString).md")
        let fresh = root.appendingPathComponent("handoff-\(UUID().uuidString).md")
        let other = root.appendingPathComponent("handoff-my-notes.md")
        for file in [old, fresh, other] { try Privacy.write("fixture", to: file) }
        for file in [old, other] {
            try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: file.path)
        }
        Privacy.expire(in: root, days: 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        Privacy.expire(in: root, days: 7)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testSymlinkDirectoryRejected() throws {
        let other = root.appendingPathComponent("other")
        let link = root.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        XCTAssertThrowsError(try Privacy.write("blocked", to: link.appendingPathComponent("a")))
    }
}
