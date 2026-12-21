import Foundation

struct RingChoice: Identifiable, Equatable {
    let id: String
    let title: String
    var isSession: Bool { id.hasPrefix("session:") }
}

enum StatusSelection {
    static func source(for key: String) -> String {
        "session:" + HandoffCoordinator.token(key)
    }

    static func source(for session: ThreadState) -> String {
        source(for: "\(session.provider.rawValue):\(session.threadId)")
    }


    // The monitor supplies most recently active sessions first. Match each platform's menu summary.
    static func session(_ sessions: [ThreadState], source: String) -> ThreadState? {
        // Never silently replace a pinned session with an unrelated conversation.
        if source.hasPrefix("session:") {
            return sessions.first { !$0.threadId.isEmpty && Self.source(for: $0) == source }
        }
        let candidates = [ProviderKind.codex, .claude, .workbuddy].compactMap { provider -> ThreadState? in
            let available = sessions.lazy.filter { $0.provider == provider && $0.window > 0 && $0.used >= 0 }
            return available.first { !$0.handoffDone && !$0.createdThread } ?? available.first
        }
        if let preferred = candidates.first(where: { $0.provider.rawValue == source }) { return preferred }
        return candidates.max { Double($0.used) / Double($0.window) < Double($1.used) / Double($1.window) }
            ?? sessions.first { $0.provider == .antigravity }
    }
}
