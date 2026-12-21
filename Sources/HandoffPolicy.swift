import Foundation

import PassCore
typealias HandoffRequest = PassCore.HandoffRequest

// UI-owned state must survive monitor refreshes, including while a worker
// holds the original snapshot. Never mutate the monitor's parsing state.
struct SessionList {
    private var previous = [String: ThreadState]()

    // A receipt can arrive before the source reappears after monitoring resumes.
    private var completed = Set<String>()

    mutating func markStarted(_ key: String) {
        completed.insert(key)
        previous[key]?.handoffDone = true
    }

    mutating func update(_ snapshots: [ThreadState]) -> [ThreadState] {
        for (key, state) in previous where state.handoffDone { completed.insert(key) }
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
            if completed.contains(key) { current.handoffDone = true }
            next[key] = current
        }
        previous = next
        return next.values.sorted { $0.lastActivity > $1.lastActivity }
    }
}
