import Foundation
import CryptoKit

enum HandoffRequest {
    case threshold, immediate, resume

    func approved(ask: () -> Bool) -> Bool {
        self == .immediate || ask()
    }
}

// UI-owned state must survive monitor refreshes, including while a worker
// holds the original snapshot. Never mutate the monitor's parsing state.
struct SessionList {
    private var previous = [String: ThreadState]()

    mutating func update(_ snapshots: [ThreadState]) -> [ThreadState] {
        var next = previous.filter { $0.value.triggering }
        for current in snapshots.sorted(by: { $0.lastActivity > $1.lastActivity }) {
            let key = "\(current.provider.rawValue):\(current.threadId)"
            guard next[key] == nil else { continue }
            if let old = previous[key] {
                current.snoozeUntilPct = old.snoozeUntilPct
                current.snoozeUntilTotal = old.snoozeUntilTotal
                current.triggeredAt = old.triggeredAt
                current.handoffDone = current.handoffDone || old.handoffDone
            }
            next[key] = current
        }
        previous = next
        return next.values.sorted { $0.lastActivity > $1.lastActivity }
    }
}

struct DeliveryReceipt {
    let digest: Data
    private var pending = Data()
    private(set) var received = false

    init(message: String) { digest = Data(SHA256.hash(data: Data(message.utf8))) }

    init(digest: Data) { self.digest = digest }

    mutating func append(_ chunk: Data) {
        pending.append(chunk)
        while let end = pending.firstIndex(of: 10) {
            let line = pending[..<end]
            pending.removeSubrange(...end)
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  event["type"] as? String == "event_msg",
                  let payload = event["payload"] as? [String: Any],
                  payload["type"] as? String == "user_message",
                  let text = payload["message"] as? String,
                  Data(SHA256.hash(data: Data(text.utf8))) == digest else { continue }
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

    init(file: String, offset: UInt64, message: String) {
        self.id = UUID()
        self.file = file
        self.offset = offset
        digest = DeliveryReceipt(message: message).digest
    }

    // Advance only through complete events, so partial writes survive restarts.
    mutating func check() -> Bool {
        guard let handle = FileHandle(forReadingAtPath: file) else { return false }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: offset)
            var receipt = DeliveryReceipt(digest: digest)
            var position = offset
            while let block = try handle.read(upToCount: 65536), !block.isEmpty {
                receipt.append(block)
                if receipt.received { return true }
                if let end = block.lastIndex(of: 10) {
                    offset = position + UInt64(end + 1)
                }
                position += UInt64(block.count)
            }
        } catch { return false }
        return false
    }
}
