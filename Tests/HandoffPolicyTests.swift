import XCTest
@testable import Pass

final class HandoffPolicyTests: XCTestCase {
    func testThresholdAlwaysAsksEvenAfterEarlierConsent() {
        var count = 0
        for answer in [true, false, true, false] {
            XCTAssertEqual(HandoffRequest.threshold.approved { count += 1; return answer }, answer)
        }
        XCTAssertEqual(count, 4)
    }

    func testOnlyImmediateCanSkipConfirmation() {
        XCTAssertTrue(HandoffRequest.immediate.approved { XCTFail("unexpected prompt"); return false })
        XCTAssertFalse(HandoffRequest.resume.approved { false })
        XCTAssertTrue(HandoffRequest.resume.approved { true })
    }

    func testReceiptBeforeRescanSurvivesProviderToggle() {
        var list = SessionList()
        list.markStarted("codex:a")
        let source = ThreadState(filePath: "source")
        source.threadId = "a"
        let fresh = source.detachedCopy()
        XCTAssertEqual(list.update([source]).first?.handoffDone, true)
        XCTAssertTrue(list.update([]).isEmpty)
        XCTAssertEqual(list.update([fresh]).first?.handoffDone, true)
        let other = ThreadState(filePath: "other")
        other.threadId = "a"
        other.provider = .claude
        XCTAssertEqual(list.update([other]).first?.handoffDone, false)
    }

    func testRefreshKeepsOnlyOneWorkerAndPreservesCompletion() {
        var list = SessionList()
        let old = ThreadState(filePath: "path")
        old.threadId = "a"
        let fresh = old.detachedCopy()
        _ = list.update([old])
        old.triggering = true
        XCTAssertTrue(list.update([]).first === old)
        XCTAssertTrue(list.update([fresh]).first === old)
        old.handoffDone = true
        old.triggering = false
        old.snoozeUntilTotal = 110
        let next = list.update([fresh, fresh])
        XCTAssertEqual(next.count, 1)
        XCTAssertTrue(next[0].handoffDone)
        XCTAssertEqual(next[0].snoozeUntilTotal, 110)
        XCTAssertTrue(list.update([]).isEmpty)
    }

    func testReceiptRequiresCompleteMatchingUserEvent() {
        var receipt = DeliveryReceipt(message: "继续")
        for line in [
            "garbage", #"{"type":"event_msg","payload":{"type":"user_message","message":"其他"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"继续"}}"#
        ] {
            receipt.append(Data((line + "\n").utf8))
            XCTAssertFalse(receipt.received)
        }
        let line = #"{"type":"event_msg","payload":{"type":"user_message","message":"继续"}}"#
        for byte in line.utf8 { receipt.append(Data([byte])) }
        XCTAssertFalse(receipt.received)
        receipt.append(Data([10]))
        XCTAssertTrue(receipt.received)
    }
}

extension HandoffPolicyTests {
    func testLateDeliveryAfterRestartSkipsOldReceiptAndPartialWrites() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let event = Data((#"{"type":"event_msg","payload":{"type":"user_message","message":"继续"}}"# + "\n").utf8)
        try event.write(to: file)
        var pending = PendingDelivery(file: file.path, offset: UInt64(event.count), message: "继续")
        XCTAssertFalse(pending.check())
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{}\n".utf8) + event.dropLast())
        XCTAssertFalse(pending.check())
        XCTAssertEqual(pending.offset, UInt64(event.count + 3))
        let data = try JSONEncoder().encode(pending)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("继续"))
        var restored = try JSONDecoder().decode(PendingDelivery.self, from: data)
        XCTAssertEqual(restored, pending)
        try handle.write(contentsOf: Data([10]))
        XCTAssertTrue(restored.check())
    }
}

extension HandoffPolicyTests {
    func testLegacySilentFlagsAreRemovedWithoutResettingUserThreshold() throws {
        let name = "PassTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "autoConfirm")
        defaults.set(true, forKey: "autoArchive")
        defaults.set(1234, forKey: Prefs.totalTokensThreshold)
        Prefs.register(in: defaults)
        XCTAssertNil(defaults.object(forKey: "autoConfirm"))
        XCTAssertNil(defaults.object(forKey: "autoArchive"))
        XCTAssertEqual(defaults.integer(forKey: Prefs.totalTokensThreshold), 1234)
        XCTAssertFalse(HandoffRequest.threshold.approved { false })
    }
}
