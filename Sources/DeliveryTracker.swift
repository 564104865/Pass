import Foundation
import CryptoKit

enum DeliveryPhase: String, Codable {
    case waiting, received, started, failed, uncertain
}

private struct DeliveryEvent {
    let type: String
    let payload: [String: Any]

    init?(_ line: Data) {
        guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = event["type"] as? String,
              let payload = event["payload"] as? [String: Any] else { return nil }
        self.type = type
        self.payload = payload
    }

    var eventType: String? { type == "event_msg" ? payload["type"] as? String : nil }
    var turnID: String? { payload["turn_id"] as? String }
    private var completedUser: [String: Any]? {
        guard eventType == "item_completed", let item = payload["item"] as? [String: Any],
              item["type"] as? String == "UserMessage" else { return nil }
        return item
    }

    var isUserMessage: Bool { eventType == "user_message" || completedUser != nil }

    var userMessage: String? {
        if eventType == "user_message" { return payload["message"] as? String }
        guard let content = completedUser?["content"] as? [[String: Any]], content.count == 1,
              content[0]["type"] as? String == "text" else { return nil }
        return content[0]["text"] as? String
    }

    var isAssistant: Bool {
        if eventType == "agent_message", let message = payload["message"] as? String {
            return !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard type == "response_item", payload["type"] as? String == "message",
              payload["role"] as? String == "assistant",
              let content = payload["content"] as? [[String: Any]] else { return false }
        return content.contains { item in
            guard let text = item["text"] as? String else { return false }
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

struct DeliveryReceipt {
    let digest: Data
    private var pending = Data()
    private(set) var received = false

    init(message: String) { digest = Self.digest(of: message) }
    init(digest: Data) { self.digest = digest }

    fileprivate static func digest(of message: String) -> Data {
        Data(SHA256.hash(data: Data(message.utf8)))
    }

    mutating func append(_ chunk: Data) {
        guard !received else { return }
        pending.append(chunk)
        while let end = pending.firstIndex(of: 10) {
            let line = pending[..<end]
            pending.removeSubrange(...end)
            guard let text = DeliveryEvent(line)?.userMessage, Self.digest(of: text) == digest else { continue }
            received = true
            return
        }
    }
}

struct PendingDelivery: Codable, Equatable {
    let id: UUID
    let file: String
    var offset: UInt64
    let digest: Data
    let createdAt: Date
    private(set) var phase = DeliveryPhase.waiting

    private struct Identity: Codable, Equatable {
        let device: dev_t
        let inode: ino_t
        init?(_ handle: FileHandle) {
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }
    private struct Evidence: Codable, Equatable {
        let start: UInt64
        let count: Int
        let hash: Data

        init(start: UInt64, data: Data) {
            self.start = start
            count = data.count
            hash = Data(SHA256.hash(data: data))
        }

        func matches(_ handle: FileHandle) throws -> Bool {
            try handle.seek(toOffset: start)
            guard let bytes = try handle.read(upToCount: count), bytes.count == count else { return false }
            return Data(SHA256.hash(data: bytes)) == hash
        }
    }

    var destinationToken: String?
    private var anchor: Evidence?
    private var receipt: Evidence?
    private var startEvidence: Evidence?
    private var identity: Identity?
    private var matched = false
    private var turnID: String?
    private var observedTurnID: String?
    private var precedingStart = false
    private var trackingEnded = false
    private var readsCompletedItems = true

    private static let confirmationTimeout: TimeInterval = 120

    init(file: String, offset: UInt64, message: String, createdAt: Date = Date(), captureIdentity: Bool = true) {
        id = UUID()
        self.file = file
        self.offset = offset
        digest = DeliveryReceipt.digest(of: message)
        self.createdAt = createdAt
        if captureIdentity, let handle = FileHandle(forReadingAtPath: file) {
            identity = Identity(handle)
            try? handle.close()
        }
    }

    static func prepare(file: String, message: String) throws -> PendingDelivery {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
        defer { try? handle.close() }
        guard let identity = Identity(handle) else { throw CocoaError(.fileReadUnknown) }
        let offset = try handle.seekToEnd()
        var result = PendingDelivery(file: file, offset: offset, message: message, captureIdentity: false)
        result.identity = identity
        if offset > 0 {
            let count = Int(min(offset, 4096))
            let start = offset - UInt64(count)
            try handle.seek(toOffset: start)
            guard let bytes = try handle.read(upToCount: count), bytes.count == count else {
                throw CocoaError(.fileReadUnknown)
            }
            result.anchor = Evidence(start: start, data: bytes)
        }
        return result
    }

    private enum CodingKeys: String, CodingKey {
        case readsCompletedItems, id, file, offset, digest, destinationToken, identity, anchor, receipt, startEvidence, createdAt, phase, matched, turnID, observedTurnID, precedingStart, trackingEnded
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        destinationToken = try values.decodeIfPresent(String.self, forKey: .destinationToken)
        anchor = try values.decodeIfPresent(Evidence.self, forKey: .anchor)
        startEvidence = try values.decodeIfPresent(Evidence.self, forKey: .startEvidence)
        receipt = try values.decodeIfPresent(Evidence.self, forKey: .receipt)
        identity = try values.decodeIfPresent(Identity.self, forKey: .identity)
        id = try values.decode(UUID.self, forKey: .id)
        file = try values.decode(String.self, forKey: .file)
        offset = try values.decode(UInt64.self, forKey: .offset)
        digest = try values.decode(Data.self, forKey: .digest)
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        phase = try values.decodeIfPresent(DeliveryPhase.self, forKey: .phase) ?? .waiting
        matched = try values.decodeIfPresent(Bool.self, forKey: .matched) ?? false
        turnID = try values.decodeIfPresent(String.self, forKey: .turnID)
        observedTurnID = try values.decodeIfPresent(String.self, forKey: .observedTurnID)
        precedingStart = try values.decodeIfPresent(Bool.self, forKey: .precedingStart) ?? false
        readsCompletedItems = try values.decodeIfPresent(Bool.self, forKey: .readsCompletedItems) ?? false
        trackingEnded = try values.decodeIfPresent(Bool.self, forKey: .trackingEnded) ?? false
    }

    mutating func check() -> Bool {
        _ = poll()
        return matched
    }

    mutating func poll() -> DeliveryPhase {
        guard !isFinished else { return phase }
        do {
            try readEvents()
        } catch {
            phase = .uncertain
        }
        if !isFinished, Date().timeIntervalSince(createdAt) >= Self.confirmationTimeout {
            phase = .uncertain
        }
        return phase
    }

    var isFinished: Bool { trackingEnded || phase == .started || phase == .failed }

    // Advance only through complete events, so partial writes survive restarts.
    private mutating func readEvents() throws {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
        defer { try? handle.close() }
        guard let current = Identity(handle), identity == nil || identity == current else {
            phase = .uncertain
            trackingEnded = true
            return
        }
        identity = current
        let end = try handle.seekToEnd()
        guard end >= offset, try anchor?.matches(handle) != false,
              try receipt?.matches(handle) != false,
              try startEvidence?.matches(handle) != false else {
            phase = .uncertain
            trackingEnded = true
            return
        }
        // Older versions skipped completed user items. Replay once, only from
        // the verified pre-send boundary, never from arbitrary earlier history.
        if !readsCompletedItems {
            readsCompletedItems = true
            if !matched, let anchor, let count = UInt64(exactly: anchor.count),
               anchor.start <= offset, count <= offset - anchor.start {
                offset = anchor.start + count
                clearPrecedingTurn()
                startEvidence = nil
                observedTurnID = nil
            }
        }
        try handle.seek(toOffset: offset)
        var position = offset
        var pending = Data()
        while position < end {
            let size = Int(min(end - position, 65536))
            guard let block = try handle.read(upToCount: size), !block.isEmpty else { break }
            position += UInt64(block.count)
            pending.append(block)
            var lineStart = pending.startIndex
            while let newline = pending[lineStart...].firstIndex(of: 10) {
                let lineEnd = newline + 1
                offset += UInt64(lineEnd - lineStart)
                if let event = DeliveryEvent(pending[lineStart..<newline]) {
                    let wasMatched = matched
                    apply(event)
                    if event.eventType == "task_started" && precedingStart {
                        startEvidence = Evidence(start: offset - UInt64(lineEnd - lineStart), data: pending[lineStart..<lineEnd])
                    } else if !precedingStart {
                        startEvidence = nil
                    }
                    if matched && !wasMatched {
                        receipt = Evidence(start: offset - UInt64(lineEnd - lineStart), data: pending[lineStart..<lineEnd])
                    }
                }
                if isFinished { return }
                lineStart = lineEnd
            }
            pending.removeSubrange(..<lineStart)
        }
    }

    private mutating func apply(_ event: DeliveryEvent) {
        let evidenceTurnID = event.turnID ?? observedTurnID
        let mismatchedTurn = turnID != nil && evidenceTurnID != nil && turnID != evidenceTurnID
        if event.isUserMessage {
            if matched {
                // A later user event without a shared turn ID ends attribution.
                if mismatchedTurn || turnID == nil || event.turnID == nil {
                    phase = .uncertain
                    trackingEnded = true
                }
            } else if let text = event.userMessage, DeliveryReceipt.digest(of: text) == digest {
                matched = true
                if precedingStart && !mismatchedTurn {
                    phase = .started
                } else {
                    turnID = event.turnID ?? turnID
                    if phase != .uncertain { phase = .received }
                }
            } else {
                clearPrecedingTurn()
            }
            return
        }

        if event.eventType == "task_started" {
            if matched {
                observedTurnID = event.turnID ?? observedTurnID
                if !mismatchedTurn { phase = .started }
            } else {
                turnID = event.turnID
                precedingStart = true
            }
            return
        }

        if event.type == "turn_context" {
            if !matched && mismatchedTurn { precedingStart = false }
            if !matched || turnID == nil { turnID = event.turnID ?? turnID }
            if matched { observedTurnID = event.turnID ?? observedTurnID }
            return
        }

        guard !mismatchedTurn else { return }
        switch event.eventType {
        case "turn_aborted", "task_failed":
            if matched { phase = .failed } else { clearPrecedingTurn() }
        case "task_complete":
            if matched, let turnID, turnID == event.turnID { phase = .started }
            if !matched { clearPrecedingTurn() }
        default:
            if event.isAssistant {
                if matched { phase = .started } else { clearPrecedingTurn() }
            }
        }
    }

    private mutating func clearPrecedingTurn() {
        turnID = nil
        precedingStart = false
    }
}

extension Dictionary where Key == String, Value == PendingDelivery {
    // Older records only have the destination log path.
    func pending(for key: String, file: String) -> PendingDelivery? {
        if let source = self[key] { return source }
        guard !isEmpty, key.hasPrefix("codex:") else { return nil }
        let token = HandoffCoordinator.token(key)
        return values.first { $0.destinationToken == token || (!file.isEmpty && $0.file == file) }
    }
}
