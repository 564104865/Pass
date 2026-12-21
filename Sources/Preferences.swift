import Foundation

enum Prefs {
    static let triggerMode = "triggerMode"                 // "remainingPct" | "remainingTokens" | "totalTokens"
    static let remainingPctThreshold = "remainingPctThreshold" // Double, e.g. 12
    static let remainingThreshold = "remainingThreshold"   // Int, e.g. 30000
    static let totalTokensThreshold = "totalTokensThreshold" // Int, cumulative context tokens, e.g. 9_000_000
    static let legacyPercentThreshold = "percentThreshold"
    static let displayMode = "displayMode"                 // 0 remaining %, 1 remaining/window, 2 model+remaining
    static let statusSource = "statusSource"               // "auto" | "codex" | "claude" | "workbuddy"
    static let handoffStrategy = "handoffStrategy"         // "summary" (new session seeded with summary) | "resume" (continue original session)
    static let codexHandoffVia = "codexHandoffVia"         // "appserver" (Pass creates the new thread directly) | "queue" (old thread creates it)
    static let archivedSessions = "archivedSessions"       // [String] "provider:threadId"
    static let messageTemplate = "messageTemplate"
    static let generateSummary = "generateSummary"
    static let snoozeStepPct = "snoozeStepPct"
    static let paused = "paused"
    static let migratedV2 = "migratedV2"

    static let oldDefaultTemplate = "$codex-handoff 自动交接：当前会话上下文已用 {pct}%（{used}/{window} tokens，剩余 {remaining}）。请按 codex-handoff skill 流程立即创建新任务继续当前工作。"
    static let defaultTemplate = "自动交接：当前会话上下文剩余 {rem_pct}%（窗口 {window} tokens，剩余 {remaining}）。请立即新建一个任务/Thread 继续当前工作（不要在当前会话里继续），并以文末的交接摘要为起点，不要重复已完成的部分。"

    static func register(in d: UserDefaults = .standard) {
        // Older versions allowed silent handoffs and native database writes.
        d.removeObject(forKey: "autoConfirm")
        d.removeObject(forKey: "autoArchive")
        d.register(defaults: [
            triggerMode: "totalTokens",
            remainingPctThreshold: 12.0,
            remainingThreshold: 30000,
            totalTokensThreshold: 9_000_000,
            displayMode: 1,
            statusSource: "auto",
            handoffStrategy: "summary",
            codexHandoffVia: "appserver",
            archivedSessions: [String](),
            messageTemplate: defaultTemplate,
            generateSummary: true,
            Privacy.history: true,
            Privacy.retention: 30,
            snoozeStepPct: 5.0,
            paused: false,
        ])
        if !d.bool(forKey: migratedV2) {
            // Migrate legacy "used percent" settings to the remaining-window model.
            let oldMode = d.string(forKey: triggerMode) ?? ""
            if oldMode == "percent" || oldMode.isEmpty {
                let oldUsed = d.object(forKey: legacyPercentThreshold) as? Double
                let rem = max(1.0, min(99.0, 100.0 - (oldUsed ?? 88.0)))
                d.set(rem, forKey: remainingPctThreshold)
                d.set("remainingPct", forKey: triggerMode)
            }
            if let tpl = d.string(forKey: messageTemplate), tpl == oldDefaultTemplate || tpl.contains("已用 {pct}%") {
                d.set(defaultTemplate, forKey: messageTemplate)
            }
            d.set(true, forKey: migratedV2)
        }
        // The old default referenced a codex-handoff skill that no longer exists; migrate it too.
        if let tpl = d.string(forKey: messageTemplate), tpl.contains("codex-handoff") {
            d.set(defaultTemplate, forKey: messageTemplate)
        }
    }
}
