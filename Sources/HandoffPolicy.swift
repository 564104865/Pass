import Foundation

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
