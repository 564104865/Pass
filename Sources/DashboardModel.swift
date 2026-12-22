import Foundation
import Combine

struct DashboardRow: Identifiable, Equatable {
    let id, title, project, provider, model, status: String
    let used, window, total, requests, compactions: Int
    let activity: Date
    let favorite, pinned, ignored, busy, completed, needsAttention: Bool
    let samples: [UsagePoint]
    let history, links: [String]
    var displayTitle: String {
        let prefix = "续 · "
        var display = title[...]
        while display.hasPrefix(prefix + prefix) {
            display = display.dropFirst(prefix.count)
        }
        return String(display)
    }

    var totalLimit: Int? = nil
    var totalProgress: Double? {
        guard let totalLimit, totalLimit > 0, total > 0 else { return nil }
        return Double(total) / Double(totalLimit)
    }
    var stepCount: Int? = nil
    var reviewID: UUID? = nil
    var locked = false
    var sendingBlocked: Bool { busy || locked || reviewID != nil }
}

enum DashboardAction: Equatable {
    case toggleStatusSession, moreOptions, chooseSource
    case reviewDelivery(UUID)
    case favorite, pin, ignore, immediate, resume, settings, refresh, update, language, shortcut, clearHistory
}

final class DashboardModel: ObservableObject {
    @Published var statusSessionID: String?
    @Published var ringSessionID: String?
    @Published var ringPinned = false
    @Published var days: [(day: Date, tokens: Int)] = []
    @Published var missingSources = Set<String>()
    @Published var disabled = Set<String>()
    @Published var focusID: String?
    @Published var sidebarRequested = false
    @Published var findRequested = false
    @Published var rows: [DashboardRow] = []
    @Published var english = UserDefaults.standard.bool(forKey: "dashboardEnglish")
    @Published var history: [String] = []
    @Published var notice = ""
    @Published var releasePage: URL?
    var onAction: ((DashboardAction, String) -> Void)?

    func send(_ action: DashboardAction, _ id: String = "") {
        onAction?(action, id)
    }

    func text(_ zh: String, _ en: String) -> String { english ? en : zh }

    private static let translations = [
        "已复制，等待手动发送": "Copied · Send manually",
        "手动交接": "Manual handoff", "已确认交接": "Handoff confirmed", "摘要未保存": "Summary not saved",
        "等待手动发送": "Waiting for manual send", "任务已启动": "Task started", "未发送，可手动复制": "Not sent · Copy available",
        "未启动": "Not started", "源会话变化，取消发送": "Source changed · Send cancelled",
        "手动解除防重": "Resend lock cleared", "等待投递回执": "Waiting for delivery",
        "已收到，等待启动": "Delivered · Waiting for start", "任务启动失败": "Start failed",
        "结果未确认，请检查客户端": "Unconfirmed · Check client"
    ]

    func translated(_ line: String) -> String {
        guard english else { return line }
        var parts = line.components(separatedBy: " · ")
        if let last = parts.last, let translation = Self.translations[last] { parts[parts.count - 1] = translation }
        return parts.joined(separator: " · ")
    }

    func reload(_ sessions: [ThreadState], insights: SessionInsights, coordinator: HandoffCoordinator,
                deliveries: [String: PendingDelivery], locked: Bool,
                title: (ThreadState) -> String, project: (ThreadState) -> String) {
        let keys = sessions.map { "\($0.provider.rawValue):\($0.threadId)" }
        let relations = insights.relations(among: keys)
        let entries = coordinator.history.map(translated)
        if entries != history { history = entries }
        let limits = [ProviderKind.codex, .claude, .workbuddy].reduce(into: [ProviderKind: Int]()) {
            $0[$1] = TriggerRules.totalLimit(for: $1)
        }
        let newRows = zip(keys, sessions).map { key, t -> DashboardRow in
            let delivery = deliveries.pending(for: key, file: t.filePath)
            let phase = delivery?.phase
            let review = phase == .uncertain || phase == .failed
            let done = t.handoffDone || t.createdThread
            let ignored = coordinator.reminder(key) == .ignore
            let status: String
            if let phase { status = translated(phase.label) }
            else if t.triggering { status = text("交接中", "Sending") }
            else if done { status = text("已交接", "Handed off") }
            else if t.lastEvent == "task_complete" { status = text("本轮完成", "Turn complete") }
            else if t.lastEvent == "turn_aborted" { status = text("已停止", "Stopped") }
            else if t.lastEvent == "task_started" { status = text("运行中", "Running") }
            else if t.provider == .antigravity { status = text("仅会话信息", "Metadata only") }
            else { status = text("未知", "Unknown") }
            let identifier = " · " + HandoffCoordinator.token(key).prefix(6) + " · "
            return DashboardRow(id: key, title: title(t), project: project(t), provider: t.provider.displayName,
                model: t.model, status: status, used: t.used, window: t.window, total: t.totalTokens,
                requests: t.requests, compactions: t.compactions, activity: t.lastActivity,
                favorite: insights.isFavorite(key), pinned: insights.isPinned(key), ignored: ignored,
                busy: t.triggering || phase == .waiting || phase == .received, completed: done,
                needsAttention: review ||
                    (!ignored && !done && phase == nil && !t.triggering && TriggerRules.matches(t)),
                samples: insights.samples(for: key), history: entries.filter { $0.contains(identifier) },
                links: relations[key] ?? [], totalLimit: limits[t.provider], stepCount: t.stepCount,
                reviewID: review ? delivery?.id : nil, locked: locked || phase == .started)
        }
        if rows != newRows { rows = newRows }
    }
}
