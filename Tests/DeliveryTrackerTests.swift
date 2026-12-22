import XCTest
@testable import Pass

final class DeliveryTrackerTests: XCTestCase {
    func testReceiptAndStartAreSeparateAcrossRestart() throws {
        let file = try makeLog()
        var delivery = PendingDelivery(file: file.path, offset: 0, message: "continue")
        XCTAssertEqual(delivery.poll(), .waiting)

        try append(user, to: file)
        XCTAssertEqual(delivery.poll(), .received)
        delivery = try restore(delivery)
        XCTAssertEqual(delivery.poll(), .received)

        try append(start, to: file)
        XCTAssertEqual(delivery.poll(), .started)
        delivery = try restore(delivery)
        XCTAssertEqual(delivery.poll(), .started)
    }

    func testStartBeforeUserSurvivesRestartAndPartialWrite() throws {
        let file = try makeLog()
        var delivery = PendingDelivery(file: file.path, offset: 0, message: "continue")
        try append(start, to: file)
        try append(user, to: file, complete: false)
        XCTAssertEqual(delivery.poll(), .waiting)
        XCTAssertEqual(delivery.offset, UInt64(start.utf8.count + 1))

        delivery = try restore(delivery)
        try append("", to: file)
        XCTAssertEqual(delivery.poll(), .started)
    }

    func testStartFromAnEarlierUserDoesNotConfirmMatchedMessage() throws {
        let file = try makeLog()
        var delivery = PendingDelivery(file: file.path, offset: 0, message: "continue")
        try append(start, to: file)
        try append(#"{"type":"event_msg","payload":{"type":"user_message","message":"other"}}"#, to: file)
        try append(user, to: file)
        XCTAssertEqual(delivery.poll(), .received)

        let assistant = #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Working"}]}}"#
        try append(assistant, to: file)
        XCTAssertEqual(delivery.poll(), .started)
    }

    func testEvidenceFromADifferentTurnDoesNotConfirmStart() throws {
        let file = try makeLog()
        var delivery = PendingDelivery(file: file.path, offset: 0, message: "continue")
        try append(user.replacingOccurrences(of: #""message":"continue""#, with: #""message":"continue","turn_id":"target""#), to: file)
        try append(start.replacingOccurrences(of: "target", with: "other"), to: file)
        try append(#"{"type":"event_msg","payload":{"type":"agent_message","turn_id":"other","message":"Working"}}"#, to: file)
        try append(#"{"type":"event_msg","payload":{"type":"agent_message","message":"Still working"}}"#, to: file)
        XCTAssertEqual(delivery.poll(), .received)
        try append(start, to: file)
        XCTAssertEqual(delivery.poll(), .started)
    }

    func testAssistantAfterAnotherUserCannotConfirmStart() throws {
        let file = try makeLog()
        var delivery = PendingDelivery(file: file.path, offset: 0, message: "continue")
        try append(user, to: file)
        XCTAssertEqual(delivery.poll(), .received)
        try append(user.replacingOccurrences(of: "continue", with: "other"), to: file)
        try append(#"{"type":"event_msg","payload":{"type":"agent_message","message":"Working"}}"#, to: file)
        XCTAssertEqual(delivery.poll(), .uncertain)
        delivery = try restore(delivery)
        XCTAssertTrue(delivery.check())
        XCTAssertEqual(delivery.poll(), .uncertain)
    }

    func testAbortAfterReceiptIsPersistedAsFailure() throws {
        let file = try makeLog()
        var delivery = PendingDelivery(file: file.path, offset: 0, message: "continue")
        try append(user, to: file)
        try append(#"{"type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#, to: file)
        XCTAssertEqual(delivery.poll(), .failed)
        delivery = try restore(delivery)
        XCTAssertEqual(delivery.poll(), .failed)
        XCTAssertTrue(delivery.check())
    }

    func testTimeoutAllowsLateEvidence() throws {
        let file = try makeLog()
        var delivery = PendingDelivery(file: file.path, offset: 0, message: "continue", createdAt: .distantPast)
        XCTAssertEqual(delivery.poll(), .uncertain)
        delivery = try restore(delivery)
        XCTAssertEqual(delivery.createdAt, .distantPast)
        try append(user, to: file)
        XCTAssertEqual(delivery.poll(), .uncertain)
        XCTAssertTrue(delivery.check())
        try append(start, to: file)
        XCTAssertEqual(delivery.poll(), .started)
    }

    func testTruncatedLogLeavesDeliveryUncertain() throws {
        let file = try makeLog()
        try append(user, to: file)
        var delivery = PendingDelivery(file: file.path, offset: UInt64(user.utf8.count + 1), message: "continue")
        try Data().write(to: file)
        XCTAssertEqual(delivery.poll(), .uncertain)
        try append(user, to: file)
        try append(start, to: file)
        XCTAssertEqual(delivery.poll(), .uncertain)
        XCTAssertFalse(delivery.check())
    }

    func testLegacyPendingDeliveriesDecodeAndPreserveOffset() throws {
        struct LegacyDelivery: Encodable {
            let id: UUID
            let file: String
            let offset: UInt64
            let digest: Data
        }
        let file = try makeLog()
        try append(user, to: file)
        let id = UUID()
        let offset = UInt64(user.utf8.count + 1)
        let legacy = LegacyDelivery(id: id, file: file.path, offset: offset,
                                    digest: DeliveryReceipt(message: "continue").digest)
        let data = try JSONEncoder().encode(["codex:source": legacy])
        let decoded = try JSONDecoder().decode([String: PendingDelivery].self, from: data)
        var delivery = try XCTUnwrap(decoded["codex:source"])
        XCTAssertEqual(delivery.id, id)
        XCTAssertEqual(delivery.offset, offset)
        XCTAssertEqual(delivery.poll(), .waiting)
        XCTAssertEqual(try restore(delivery), delivery)
        try append(user, to: file)
        XCTAssertEqual(delivery.poll(), .received)
    }

    private let completedUser = #"{"type":"event_msg","payload":{"type":"item_completed","turn_id":"target","item":{"type":"UserMessage","content":[{"type":"text","text":"continue"}]}}}"#

    func testCompletedUserItemRequiresExactMessageAndMatchingTurn() throws {
        for (from, to) in [("continue", "different"), ("target", "other"), ("UserMessage", "AgentMessage"), ("continue", "continue")] {
            let file = try makeLog()
            var delivery = try PendingDelivery.prepare(file: file.path, message: "continue")
            try append(start, to: file)
            try append(completedUser.replacingOccurrences(of: from, with: to), to: file)
            XCTAssertEqual(delivery.poll() == .started, from == to)
        }
    }

    func testLegacyCursorReplaysOnlyAfterPreparationAnchor() throws {
        for after in [false, true] {
            let file = try makeLog()
            try append(start, to: file)
            try append(completedUser, to: file)
            let delivery = try PendingDelivery.prepare(file: file.path, message: "continue")
            try append(start, to: file)
            if after { try append(completedUser, to: file) }
            var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(delivery)) as? [String: Any])
            old.removeValue(forKey: "readsCompletedItems")
            old["offset"] = try Data(contentsOf: file).count
            old["phase"] = "uncertain"
            var restored = try JSONDecoder().decode(PendingDelivery.self, from: JSONSerialization.data(withJSONObject: old))
            XCTAssertEqual(restored.poll(), after ? .started : .uncertain)
            XCTAssertEqual(try restore(restored), restored)
        }
    }

    private let user = #"{"type":"event_msg","payload":{"type":"user_message","message":"continue"}}"#
    private let start = #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"target"}}"#

    private func makeLog() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        addTeardownBlock { try FileManager.default.removeItem(at: file) }
        return file
    }

    private func append(_ line: String, to file: URL, complete: Bool = true) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + (complete ? "\n" : "")).utf8))
    }

    private func restore(_ delivery: PendingDelivery) throws -> PendingDelivery {
        try JSONDecoder().decode(PendingDelivery.self, from: JSONEncoder().encode(delivery))
    }
}

extension DeliveryTrackerTests {
    func testReplacementAfterReceiptNeverConfirmsUnrelatedStart() throws {
        let file = try makeLog()
        var pending = PendingDelivery(file: file.path, offset: 0, message: "continue")
        try append(user, to: file)
        XCTAssertEqual(pending.poll(), .received)
        pending = try restore(pending)
        try Data((user + "\n" + start + "\n").utf8).write(to: file, options: .atomic)
        XCTAssertEqual(pending.poll(), .uncertain)
        XCTAssertEqual(try restore(pending).phase, .uncertain)
    }
}

extension DeliveryTrackerTests {
    func testSameInodeRewriteCannotConfirmStartAfterRestart() throws {
        let file = try makeLog()
        var delivery = try PendingDelivery.prepare(file: file.path, message: "continue")
        try append(user, to: file)
        XCTAssertEqual(delivery.poll(), .received)
        delivery = try restore(delivery)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data((user.replacingOccurrences(of: "continue", with: "unrelated") + "\n" + start + "\n").utf8))
        XCTAssertEqual(delivery.poll(), .uncertain)
    }

    func testOriginalLogTailIsBoundToDispatch() throws {
        let file = try makeLog()
        try append("old", to: file)
        var delivery = try PendingDelivery.prepare(file: file.path, message: "continue")
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(("new\n" + user + "\n" + start + "\n").utf8))
        XCTAssertEqual(delivery.poll(), .uncertain)
    }
}

extension DeliveryTrackerTests {
    func testRewrittenPrecedingStartCannotBeReused() throws {
        let file = try makeLog()
        var delivery = try PendingDelivery.prepare(file: file.path, message: "continue")
        try append(start, to: file)
        XCTAssertEqual(delivery.poll(), .waiting)
        delivery = try restore(delivery)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data((String(repeating: " ", count: start.utf8.count) + "\n" + user + "\n").utf8))
        XCTAssertEqual(delivery.poll(), .uncertain)
    }
}
