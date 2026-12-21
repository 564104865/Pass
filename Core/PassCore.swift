public enum ProviderKind: String {
    case codex = "codex"
    case claude = "claude"
    case workbuddy = "workbuddy"
    case antigravity
    case zcode = "zcode"

    public var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .workbuddy: return "WorkBuddy"
        case .antigravity: return "Antigravity"
        case .zcode: return "ZCode"
        }
    }

    /// Only Codex Desktop exposes a CLI to inject a message into an open thread.
    public var supportsAutoInject: Bool { self == .codex }

    public var supportsAutoHandoff: Bool { self != .zcode && self != .antigravity }

    public var handoffDescription: String {
        switch self {
        case .codex: return "通过 Codex 队列投递指令"
        case .claude: return "通过 Claude Code 后台执行"
        case .workbuddy: return "打开客户端，需手动发送"
        case .antigravity, .zcode: return "复制交接指令到剪贴板"
        }
    }
}

public enum HandoffRequest {
    case threshold, immediate, resume

    public func approved(ask: () -> Bool) -> Bool {
        self == .immediate || ask()
    }
}

public enum ContextUsage {
    public static func remaining(used: Int, window: Int) -> Int? {
        guard window > 0, used > 0 else { return nil }
        return max(0, window - used)
    }
}
