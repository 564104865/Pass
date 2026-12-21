import AppKit
import ServiceManagement
import UserNotifications

enum Prefs {
    static let triggerMode = "triggerMode"                 // "remainingPct" | "remainingTokens" | "totalTokens"
    static let remainingPctThreshold = "remainingPctThreshold" // Double, e.g. 12
    static let remainingThreshold = "remainingThreshold"   // Int, e.g. 30000
    static let totalTokensThreshold = "totalTokensThreshold" // Int, cumulative context tokens, e.g. 9_000_000
    static let legacyPercentThreshold = "percentThreshold"
    static let displayMode = "displayMode"                 // 0 remaining %, 1 remaining/window, 2 model+remaining
    static let statusSource = "statusSource"               // "auto" | "codex" | "claude" | "workbuddy"
    static let autoArchive = "autoArchive"                 // archive old session after a successful handoff
    static let handoffStrategy = "handoffStrategy"         // "summary" (new session seeded with summary) | "resume" (continue original session)
    static let codexHandoffVia = "codexHandoffVia"         // "appserver" (Pass creates the new thread directly) | "queue" (old thread creates it)
    static let archivedSessions = "archivedSessions"       // [String] "provider:threadId"
    static let messageTemplate = "messageTemplate"
    static let generateSummary = "generateSummary"
    static let snoozeStepPct = "snoozeStepPct"
    static let autoConfirm = "autoConfirm"
    static let paused = "paused"
    static let migratedV2 = "migratedV2"

    static let oldDefaultTemplate = "$codex-handoff 自动交接：当前会话上下文已用 {pct}%（{used}/{window} tokens，剩余 {remaining}）。请按 codex-handoff skill 流程立即创建新任务继续当前工作。"
    static let defaultTemplate = "自动交接：当前会话上下文剩余 {rem_pct}%（窗口 {window} tokens，剩余 {remaining}）。请立即新建一个任务/Thread 继续当前工作（不要在当前会话里继续），并以文末的交接摘要为起点，不要重复已完成的部分。"

    static func register() {
        let d = UserDefaults.standard
        d.register(defaults: [
            triggerMode: "totalTokens",
            remainingPctThreshold: 12.0,
            remainingThreshold: 30000,
            totalTokensThreshold: 9_000_000,
            displayMode: 1,
            statusSource: "auto",
            autoArchive: false,
            handoffStrategy: "summary",
            codexHandoffVia: "appserver",
            archivedSessions: [String](),
            messageTemplate: defaultTemplate,
            generateSummary: true,
            snoozeStepPct: 5.0,
            autoConfirm: true,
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

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var monitor: RolloutMonitor { RolloutMonitor.shared }
    private var threads: [ThreadState] = []
    private var timer: Timer?
    private var isPrompting = false
    private var settingsWindow: NSWindow?
    private var lastHandoffNote: String = ""

    // Settings controls
    private var modePopup: NSPopUpButton?
    private var thresholdField: NSTextField?
    private var thresholdUnit: NSTextField?
    private var displayPopup: NSPopUpButton?
    private var statusSourcePopup: NSPopUpButton?
    private var templateView: NSTextView?
    private var summaryCheck: NSButton?
    private var autoConfirmCheck: NSButton?
    private var autoArchiveCheck: NSButton?
    private var strategyPopup: NSPopUpButton?
    private var codexViaPopup: NSPopUpButton?
    private var directCodexProcs: [String: Process] = [:]
    private let directCodexLock = NSLock()
    /// nil = not tried yet, true/false = whether Codex Desktop's Cmd+Shift+A archive shortcut worked.
    private var loginCheck: NSButton?
    private var hasScanned = false
    private var archivedKeys: Set<String> = []
    private var archiveTime: [String: Date] = [:]
    private var nativeArchiveAt: [String: Date] = [:]

    private let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("Pass.log")
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Prefs.register()
        archivedKeys = Set(UserDefaults.standard.stringArray(forKey: Prefs.archivedSessions) ?? [])
        monitor.onUpdate = { [weak self] snap in
            self?.threads = snap.sorted { $0.lastActivity > $1.lastActivity }
            self?.hasScanned = true
            self?.refreshUI()
        }
        monitor.start()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = "◐ …"
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        }
        buildMenu()
        refreshUI()
        monitor.reload()

        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer!, forMode: .common)
        requestNotificationAuth()
        let d = UserDefaults.standard
        log("app started prefs display=\(d.integer(forKey: Prefs.displayMode)) source=\(d.string(forKey: Prefs.statusSource) ?? "auto") autoArchive=\(d.bool(forKey: Prefs.autoArchive)) archived=\(archivedKeys.count)")
        if CommandLine.arguments.contains("--settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.openSettings()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        directCodexLock.lock()
        let procs = Array(directCodexProcs.values)
        directCodexProcs.removeAll()
        directCodexLock.unlock()
        for p in procs { p.terminate() }
        log("app terminated")
    }

    // MARK: - Notifications

    private func requestNotificationAuth() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, err in
            if let err = err { self.log("notification auth failed: \(err)") }
            else { self.log("notification auth granted=\(granted)") }
        }
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { [weak self] err in
            if let err = err { self?.log("notify failed: \(err)") }
        }
    }

    // MARK: - Menu

    private func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let live = threads.filter { ($0.window > 0 || $0.used > 0) && !isArchived($0) }
        let mode = UserDefaults.standard.integer(forKey: Prefs.displayMode)
        addInfo("活跃会话（\(live.count)）", to: menu, color: .secondaryLabelColor, weight: .medium, size: 12)

        if live.isEmpty {
            addInfo("没有活跃的 Codex / Claude Code / WorkBuddy 会话", to: menu, color: .secondaryLabelColor, size: 12)
        } else {
            // Level 1: one entry per tool; level 2: its sessions; level 3: session details / actions.
            for provider in [ProviderKind.codex, .claude, .workbuddy, .zcode] {
                let list = live.filter { $0.provider == provider }
                if list.isEmpty { continue }
                let pending = list.filter { !$0.handoffDone && !$0.createdThread }
                let rep = pending.first ?? list.first!
                let toolItem = NSMenuItem(title: "\(provider.displayName) · \(compactStatus(for: rep, mode: mode))（\(list.count)）", action: nil, keyEquivalent: "")
                let toolSub = NSMenu()
                toolSub.autoenablesItems = false
                // Level 2 is grouped by project (working directory); threads of the same project stay together.
                var groups: [(path: String, items: [ThreadState])] = []
                var gidx: [String: Int] = [:]
                for cur in list {
                    let key = projectPath(cur)
                    if let i = gidx[key] { groups[i].items.append(cur) }
                    else { gidx[key] = groups.count; groups.append((key, [cur])) }
                }
                var labelCounts: [String: Int] = [:]
                for g in groups { labelCounts[shortProjectName(g.path), default: 0] += 1 }
                for g in groups {
                    var label = shortProjectName(g.path)
                    if (labelCounts[label] ?? 0) > 1, !g.path.isEmpty {
                        let parent = (g.path as NSString).deletingLastPathComponent
                        let pn = (parent as NSString).lastPathComponent
                        if !pn.isEmpty { label = pn + "/" + label }
                    }
                    let header = addInfo("\(label)（\(g.items.count)）", to: toolSub, color: .secondaryLabelColor, weight: .semibold, size: 12)
                    header.toolTip = g.path
                    for cur in g.items {
                        let it = sessionMenuItem(for: cur)
                        it.indentationLevel = 1
                        toolSub.addItem(it)
                    }
                }
                toolItem.submenu = toolSub
                menu.addItem(toolItem)
            }
        }

        let archivedList = threads.filter { ($0.window > 0 || $0.used > 0) && isArchived($0) }
            .sorted { $0.lastActivity > $1.lastActivity }
        if !archivedList.isEmpty {
            let archItem = NSMenuItem(title: "已归档（\(archivedList.count)）", action: nil, keyEquivalent: "")
            let archSub = NSMenu()
            archSub.autoenablesItems = false
            for cur in archivedList.prefix(40) {
                archSub.addItem(sessionMenuItem(for: cur, archivedView: true))
            }
            archItem.submenu = archSub
            menu.addItem(archItem)
        }

        if !lastHandoffNote.isEmpty {
            menu.addItem(.separator())
            addInfo("最近交接：\(lastHandoffNote)", to: menu, color: .secondaryLabelColor, size: 12)
        }

        menu.addItem(.separator())

        let paused = UserDefaults.standard.bool(forKey: Prefs.paused)
        let pauseItem = NSMenuItem(title: paused ? "恢复自动交接" : "暂停自动交接", action: #selector(togglePause), keyEquivalent: "")
        pauseItem.target = self
        pauseItem.state = paused ? .on : .off
        menu.addItem(pauseItem)

        let displayItem = NSMenuItem(title: "显示样式", action: nil, keyEquivalent: "")
        let displayMenu = NSMenu()
        let modes = [
            "只显示剩余百分比（◐ 余46%）",
            "剩余 / 窗口（◐ 余92k/200k）",
            "模型 + 剩余（DS 余92k）",
        ]
        let curMode = UserDefaults.standard.integer(forKey: Prefs.displayMode)
        for (i, name) in modes.enumerated() {
            let it = NSMenuItem(title: name, action: #selector(selectDisplayMode(_:)), keyEquivalent: "")
            it.target = self
            it.tag = i
            it.state = (i == curMode) ? .on : .off
            displayMenu.addItem(it)
        }
        displayItem.submenu = displayMenu
        menu.addItem(displayItem)

        let sourceItem = NSMenuItem(title: "状态栏来源", action: nil, keyEquivalent: "")
        let sourceMenu = NSMenu()
        let sources: [(String, String)] = [
            ("auto", "自动（剩余最少的一个）"),
            ("codex", "Codex"),
            ("claude", "Claude Code"),
            ("workbuddy", "WorkBuddy"),
        ]
        let curSource = UserDefaults.standard.string(forKey: Prefs.statusSource) ?? "auto"
        for (i, pair) in sources.enumerated() {
            let it = NSMenuItem(title: pair.1, action: #selector(selectStatusSource(_:)), keyEquivalent: "")
            it.target = self
            it.tag = i
            it.state = (pair.0 == curSource) ? .on : .off
            sourceMenu.addItem(it)
        }
        sourceItem.submenu = sourceMenu
        menu.addItem(sourceItem)

        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let logItem = NSMenuItem(title: "打开日志", action: #selector(openLog), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        let rescanItem = NSMenuItem(title: "重新扫描", action: #selector(rescan), keyEquivalent: "")
        rescanItem.target = self
        menu.addItem(rescanItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 Pass", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    /// Non-actionable info row drawn as a normal enabled item so the text keeps full contrast
    /// (disabled items render too faint on the translucent menu background).
    @discardableResult
    private func addInfo(_ title: String, to menu: NSMenu, color: NSColor = .labelColor, weight: NSFont.Weight = .regular, size: CGFloat = 13, indent: Int = 0) -> NSMenuItem {
        // A disabled plain NSMenuItem is always drawn dimmed by AppKit (even with an attributed title),
        // so draw the row with a custom view: still non-clickable, but full-contrast text.
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.indentationLevel = indent
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        let tf = NSTextField(labelWithString: title)
        tf.font = font
        tf.textColor = color
        tf.lineBreakMode = .byTruncatingTail
        tf.maximumNumberOfLines = 1
        tf.sizeToFit()
        let maxTextWidth: CGFloat = 560
        let textW = min(maxTextWidth, ceil(tf.frame.width)) + 6
        let leftPad: CGFloat = 14 + CGFloat(indent) * 16
        let rightPad: CGFloat = 22
        let w = leftPad + textW + rightPad
        let h: CGFloat = 22
        let row = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        let textH = ceil(tf.frame.height)
        tf.frame = NSRect(x: leftPad, y: (h - textH) / 2, width: textW, height: textH)
        row.addSubview(tf)
        item.view = row
        item.toolTip = title
        menu.addItem(item)
        return item
    }

    private func sessionMenuItem(for cur: ThreadState, archivedView: Bool = false) -> NSMenuItem {
        let stored = monitor.title(for: cur.threadId)
        let title = stored.isEmpty ? cur.customTitle : stored
        let name = title.isEmpty ? "会话 \(cur.threadId.prefix(8))" : title
        let doneSuffix = archivedView ? "" : ((cur.handoffDone || cur.createdThread) ? "（已交接）" : "")
        let item = NSMenuItem(title: name + doneSuffix, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false

        addInfo(name, to: sub, weight: .semibold)

        let projPath = projectPath(cur)
        addInfo("项目 \(projPath.isEmpty ? "未知" : projPath)", to: sub, color: .secondaryLabelColor)

        let remaining = max(0, cur.window - cur.used)
        let remPct = cur.window > 0 ? Double(remaining) / Double(cur.window) * 100 : 0
        addInfo(String(format: "窗口 %@ · 剩余 %@（%.1f%%）", fmt(cur.window), fmt(remaining), remPct), to: sub, color: .secondaryLabelColor)

        addInfo("模型 \(cur.model.isEmpty ? "?" : cur.model)", to: sub, color: .secondaryLabelColor)

        let trigMode = UserDefaults.standard.string(forKey: Prefs.triggerMode) ?? "totalTokens"
        if trigMode == "totalTokens" {
            let limit = UserDefaults.standard.integer(forKey: Prefs.totalTokensThreshold)
            addInfo(String(format: "累计 %@ / %@ tokens · %d 次请求 · 压缩 %d 次", fmtShort(cur.totalTokens), fmtShort(limit), cur.requests, cur.compactions), to: sub, color: .secondaryLabelColor)
        } else {
            addInfo(String(format: "累计 %.2fM tokens · %d 次请求 · 压缩 %d 次", Double(cur.totalTokens) / 1_000_000.0, cur.requests, cur.compactions), to: sub, color: .secondaryLabelColor)
        }

        let stateText: String
        if cur.handoffDone || cur.createdThread {
            stateText = "状态 已交接"
        } else if cur.lastEvent == "task_complete" {
            stateText = "状态 已完成 · \(timeString(cur.lastActivity)) 更新"
        } else {
            stateText = "状态 运行中 · \(timeString(cur.lastActivity)) 更新"
        }
        addInfo(stateText, to: sub, color: .secondaryLabelColor)
        addInfo("交接方式 \(cur.provider.handoffDescription)", to: sub, color: .secondaryLabelColor)

        sub.addItem(.separator())
        let actionItem = NSMenuItem(title: cur.triggering ? "正在交接…" : "立即交接此会话", action: #selector(handoffSession(_:)), keyEquivalent: "")
        actionItem.target = self
        actionItem.isEnabled = !cur.triggering
        actionItem.representedObject = "\(cur.provider.rawValue):\(cur.threadId)"
        sub.addItem(actionItem)

        let resumeItem = NSMenuItem(title: "续接原会话（保留上下文）", action: #selector(resumeSessionAction(_:)), keyEquivalent: "")
        resumeItem.target = self
        resumeItem.isEnabled = !cur.triggering
        resumeItem.representedObject = "\(cur.provider.rawValue):\(cur.threadId)"
        sub.addItem(resumeItem)

        let archAction = archivedView ? #selector(unarchiveSessionAction(_:)) : #selector(archiveSessionAction(_:))
        let archTitle = archivedView ? "取消归档" : "归档此会话（已停用）"
        let archItem = NSMenuItem(title: archTitle, action: archAction, keyEquivalent: "")
        archItem.target = self
        archItem.isEnabled = archivedView
        archItem.representedObject = "\(cur.provider.rawValue):\(cur.threadId)"
        sub.addItem(archItem)

        item.submenu = sub
        return item
    }

    private func refreshUI() {
        guard let button = statusItem?.button else { return }
        let live = threads.filter { $0.window > 0 && $0.provider != .zcode && !isArchived($0) }
        guard !live.isEmpty else {
            button.title = hasScanned ? "◐ 无会话" : "◐ …"
            button.toolTip = "Pass · 未发现活跃会话"
            return
        }
        let mode = UserDefaults.standard.integer(forKey: Prefs.displayMode)
        var reps: [ThreadState] = []
        for p in [ProviderKind.codex, .claude, .workbuddy] {
            let list = live.filter { $0.provider == p }
            guard !list.isEmpty else { continue }
            let pending = list.filter { !$0.handoffDone && !$0.createdThread }
            reps.append(pending.first ?? list.first!)
        }
        reps.sort { remainingRatio($0) < remainingRatio($1) }
        // Status bar shows exactly one session: the user-picked default source, or the tightest one in auto mode.
        let source = UserDefaults.standard.string(forKey: Prefs.statusSource) ?? "auto"
        var chosen: ThreadState? = nil
        if source != "auto", let picked = reps.first(where: { $0.provider.rawValue == source }) {
            chosen = picked
        } else {
            chosen = reps.first
        }
        if let only = chosen {
            let s = compactStatus(for: only, mode: mode)
            button.title = (mode == 2) ? s : "◐ " + s
        }
        var tipLines: [String] = []
        for t in live {
            let title = monitor.title(for: t.threadId)
            let remaining = max(0, t.window - t.used)
            let remPct = t.window > 0 ? Double(remaining) / Double(t.window) * 100 : 0
            tipLines.append("\(t.provider.displayName) · \(title.isEmpty ? String(t.threadId.prefix(8)) : title) — \(shortProjectName(projectPath(t)))")
            tipLines.append(String(format: "  窗口 %@ · 剩余 %@（%.1f%%）", fmt(t.window), fmt(remaining), remPct))
        }
        button.toolTip = tipLines.joined(separator: "\n")
    }

    private func compactStatus(for t: ThreadState, mode: Int) -> String {
        let remaining = max(0, t.window - t.used)
        let remPct = t.window > 0 ? Double(remaining) / Double(t.window) * 100 : 0
        switch mode {
        case 0:
            return String(format: "余%.0f%%", remPct)
        case 2:
            return "\(shortModel(t.model)) 余\(fmtShort(remaining))"
        default:
            return "余\(fmtShort(remaining))/\(fmtShort(t.window))"
        }
    }

    private func projectPath(_ t: ThreadState) -> String {
        var p = t.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("file://") { p = String(p.dropFirst(7)) }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    private func shortProjectName(_ path: String) -> String {
        if path.isEmpty { return "未知项目" }
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }

    private func sessionKey(_ t: ThreadState) -> String { "\(t.provider.rawValue):\(t.threadId)" }

    private func isArchived(_ t: ThreadState) -> Bool { archivedKeys.contains(sessionKey(t)) }

    private func saveArchived() {
        UserDefaults.standard.set(Array(archivedKeys), forKey: Prefs.archivedSessions)
    }

    private func archiveSession(_ t: ThreadState, reason: String) {
        let key = sessionKey(t)
        guard !archivedKeys.contains(key) else { return }
        archivedKeys.insert(key)
        archiveTime[key] = Date()
        saveArchived()
        log("archived \(key) reason=\(reason)")
        if t.provider == .codex {
            archiveCodexThread(t.threadId)
        }
    }

    private func unarchiveSession(_ t: ThreadState) {
        let key = sessionKey(t)
        archivedKeys.remove(key)
        archiveTime.removeValue(forKey: key)
        nativeArchiveAt.removeValue(forKey: key)
        saveArchived()
        log("unarchived \(key)")
        if t.provider == .codex {
            unarchiveCodexThread(t.threadId)
        }
    }

    /// Native archive in Codex Desktop: move the rollout into ~/.codex/archived_sessions,
    /// mark threads.archived = 1 / archived_at = now / rollout_path, and drop the thread from
    /// Desktop's local catalog (~/.codex/sqlite/codex.db) so the sidebar stops showing it.
    /// Codex's app-server keeps thread metadata in memory and may write archived=0 back while the
    /// thread is still being touched (e.g. right after a handoff), so tick() re-asserts it briefly.
    private func archiveCodexThread(_ threadId: String) {
        let key = "codex:\(threadId)"
        nativeArchiveAt[key] = Date()
        let safe = threadId.filter { $0.isHexDigit || $0 == "-" }
        guard !safe.isEmpty else { return }
        let db = monitor.codexHome.appendingPathComponent("state_5.sqlite").path
        guard FileManager.default.fileExists(atPath: db) else { return }
        let now = Int(Date().timeIntervalSince1970)
        // 1. Move the rollout file into archived_sessions (same as Codex's own archive).
        let curRes = runProcess("/usr/bin/sqlite3", [db, "SELECT rollout_path FROM threads WHERE id='\(safe)' LIMIT 1;"], timeout: 4)
        let curPath = curRes.out.trimmingCharacters(in: .whitespacesAndNewlines)
        var finalPath = curPath
        if !curPath.isEmpty, FileManager.default.fileExists(atPath: curPath) {
            let fm = FileManager.default
            let archivedDir = monitor.codexHome.appendingPathComponent("archived_sessions")
            let dest = archivedDir.appendingPathComponent((curPath as NSString).lastPathComponent).path
            if curPath != dest {
                try? fm.createDirectory(at: archivedDir, withIntermediateDirectories: true)
                if fm.fileExists(atPath: dest) {
                    finalPath = dest
                } else if (try? fm.moveItem(atPath: curPath, toPath: dest)) != nil {
                    finalPath = dest
                } else {
                    log("codex native archive: move rollout failed \(curPath) -> \(dest)")
                }
            }
        }
        // 2. Update the thread row.
        let safePath = finalPath.replacingOccurrences(of: "'", with: "''")
        let sql = "UPDATE threads SET archived=1, archived_at=COALESCE(archived_at, \(now)), rollout_path='\(safePath)' WHERE id='\(safe)'; SELECT changes();"
        let res = runProcess("/usr/bin/sqlite3", [db, sql], timeout: 4)
        log("codex native archive rc=\(res.status) changed=\(res.out.trimmingCharacters(in: .whitespacesAndNewlines)) id=\(safe) err=\(res.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        // 3. Remove from Desktop's local thread catalog so the sidebar drops it.
        removeCodexCatalogEntry(safe)
    }

    /// Removes a thread from Codex Desktop's persisted sidebar catalog (~/.codex/sqlite/codex.db).
    /// Desktop re-applies catalog entries to state_5.threads on sync, which would otherwise
    /// resurrect an archived thread as active.
    private func removeCodexCatalogEntry(_ safeId: String) {
        let catalogDB = monitor.codexHome.appendingPathComponent("sqlite/codex.db").path
        guard FileManager.default.fileExists(atPath: catalogDB) else { return }
        let sql = "DELETE FROM local_thread_catalog WHERE thread_id='\(safeId)'; DELETE FROM local_thread_catalog_scan_entries WHERE thread_id='\(safeId)';"
        let res = runProcess("/usr/bin/sqlite3", ["-cmd", ".timeout 3000", catalogDB, sql], timeout: 5)
        if res.status != 0 {
            log("codex catalog: remove \(safeId) rc=\(res.status) err=\(res.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    private func unarchiveCodexThread(_ threadId: String) {
        let safe = threadId.filter { $0.isHexDigit || $0 == "-" }
        guard !safe.isEmpty else { return }
        let db = monitor.codexHome.appendingPathComponent("state_5.sqlite").path
        guard FileManager.default.fileExists(atPath: db) else { return }
        // Move the rollout back from archived_sessions into sessions/YYYY/MM/DD/ when needed.
        let curRes = runProcess("/usr/bin/sqlite3", [db, "SELECT rollout_path FROM threads WHERE id='\(safe)' LIMIT 1;"], timeout: 4)
        let curPath = curRes.out.trimmingCharacters(in: .whitespacesAndNewlines)
        var finalPath = curPath
        if curPath.contains("/archived_sessions/"), FileManager.default.fileExists(atPath: curPath) {
            let base = (curPath as NSString).lastPathComponent
            if base.hasPrefix("rollout-"), base.count >= 19 {
                let start = base.index(base.startIndex, offsetBy: 8)
                let datePart = String(base[start..<base.index(start, offsetBy: 10)])
                let parts = datePart.split(separator: "-")
                if parts.count == 3 {
                    let fm = FileManager.default
                    let dir = monitor.codexHome.appendingPathComponent("sessions/\(parts[0])/\(parts[1])/\(parts[2])")
                    let dest = dir.appendingPathComponent(base).path
                    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    if fm.fileExists(atPath: dest) || (try? fm.moveItem(atPath: curPath, toPath: dest)) != nil {
                        finalPath = dest
                    } else {
                        log("codex native unarchive: move rollout failed \(curPath) -> \(dest)")
                    }
                }
            }
        }
        let safePath = finalPath.replacingOccurrences(of: "'", with: "''")
        let sql = "UPDATE threads SET archived=0, archived_at=NULL, rollout_path='\(safePath)' WHERE id='\(safe)'; SELECT changes();"
        let res = runProcess("/usr/bin/sqlite3", [db, sql], timeout: 4)
        log("codex native unarchive rc=\(res.status) changed=\(res.out.trimmingCharacters(in: .whitespacesAndNewlines)) id=\(safe) err=\(res.err.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    private func reassertNativeArchives(now: Date) {
        for t in threads where t.provider == .codex && isArchived(t) {
            let key = sessionKey(t)
            // Only self-heal recently archived sessions (10 min) and after the thread has settled.
            if archiveTime[key] == nil { archiveTime[key] = now }
            guard let at = archiveTime[key], now.timeIntervalSince(at) < 600 else { continue }
            guard now.timeIntervalSince(t.lastActivity) > 15 else { continue }
            if let last = nativeArchiveAt[key], now.timeIntervalSince(last) < 45 { continue }
            archiveCodexThread(t.threadId)
        }
    }

    private func shortProvider(_ p: ProviderKind) -> String {
        switch p {
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .workbuddy: return "WB"
        case .zcode: return "ZCode"
        }
    }

    // MARK: - Trigger engine

    private func tick() {
        monitor.reload()
        guard !UserDefaults.standard.bool(forKey: Prefs.paused) else { return }
        let auto = UserDefaults.standard.bool(forKey: Prefs.autoConfirm)
        if !auto && isPrompting { return }
        let now = Date()
        for t in threads {
            guard t.provider != .zcode else { continue }
            guard !isArchived(t) else { continue }
            guard !t.handoffDone, !t.createdThread, !t.triggering else { continue }
            // Never auto-handoff a session that Pass itself created for a handoff (prevents handoff chains).
            let title = monitor.title(for: t.threadId)
            let handoffOrigin = title.hasPrefix("Pass 交接") || (t.users.first.map { $0.contains("自动交接") || $0.contains("摘要接续") || $0.hasPrefix("继续当前工作：上一轮上下文即将用尽") } ?? false)
            if handoffOrigin {
                // Skip a session Pass itself just created for a handoff (prevents handoff chains),
                // but only during a short cooldown so the new thread can still be handed off again later.
                let created = (try? FileManager.default.attributesOfItem(atPath: t.filePath))?[.creationDate] as? Date
                if let c = created, now.timeIntervalSince(c) < 120 { continue }
            }
            // Only hand off after the turn finished; while Codex/Claude is still replying we defer to a later tick.
            guard t.lastEvent == "task_complete" else { continue }
            guard now.timeIntervalSince(t.lastActivity) > 3 else { continue }
            // Only auto-prompt for sessions that were active recently (avoid nagging about old idle sessions at launch).
            guard now.timeIntervalSince(t.lastActivity) < 900 else { continue }
            let mode = UserDefaults.standard.string(forKey: Prefs.triggerMode) ?? "totalTokens"
            if mode == "totalTokens" {
                guard t.totalTokens > 0 else { continue }
                guard t.totalTokens >= t.snoozeUntilTotal else { continue }
            } else {
                guard t.window > 0, t.used > 0 else { continue }
                guard pctValue(t) >= t.snoozeUntilPct else { continue }
            }
            guard thresholdReached(t) else { continue }
            guard !monitor.isSubagentActive(parentId: t.threadId) else { continue }
            if isThreadBusy(t, now: now) { continue }
            if auto {
                performHandoff(for: t, manual: false)
            } else {
                promptHandoff(for: t)
                break
            }
        }
        reassertNativeArchives(now: now)
    }

    private func thresholdReached(_ t: ThreadState) -> Bool {
        let mode = UserDefaults.standard.string(forKey: Prefs.triggerMode) ?? "totalTokens"
        if mode == "totalTokens" {
            let limit = UserDefaults.standard.integer(forKey: Prefs.totalTokensThreshold)
            return limit > 0 && t.totalTokens >= limit
        }
        let remaining = t.window - t.used
        if mode == "remainingTokens" {
            let limit = UserDefaults.standard.integer(forKey: Prefs.remainingThreshold)
            return remaining <= limit
        }
        let remPct = t.window > 0 ? Double(remaining) / Double(t.window) * 100 : 100
        let limit = UserDefaults.standard.double(forKey: Prefs.remainingPctThreshold)
        return remPct <= limit
    }

    /// Extra guard: the rollout file is still being written, Codex Desktop records an active turn,
    /// or there are queued messages waiting to be delivered — treat the session as busy and defer.
    private func isThreadBusy(_ t: ThreadState, now: Date) -> Bool {
        if let m = (try? FileManager.default.attributesOfItem(atPath: t.filePath))?[.modificationDate] as? Date,
           now.timeIntervalSince(m) < 4 {
            return true
        }
        guard t.provider == .codex else { return false }
        let safe = t.threadId.filter { $0.isHexDigit || $0 == "-" }
        guard !safe.isEmpty else { return false }
        let catalogDB = monitor.codexHome.appendingPathComponent("sqlite/codex.db").path
        if FileManager.default.fileExists(atPath: catalogDB) {
            let nowMs = Int(now.timeIntervalSince1970 * 1000)
            let sql = "SELECT COUNT(*) FROM active_chat_turns WHERE thread_id='\(safe)' AND observed_at_ms > \(nowMs - 45000);"
            let res = runProcess("/usr/bin/sqlite3", ["-cmd", ".timeout 1500", catalogDB, sql], timeout: 3)
            if let n = Int(res.out.trimmingCharacters(in: .whitespacesAndNewlines)), n > 0 {
                log("thread \(t.threadId): desktop reports active turn, deferring handoff")
                return true
            }
        }
        let queueDB = monitor.codexHome.appendingPathComponent("queue_1.sqlite").path
        if FileManager.default.fileExists(atPath: queueDB) {
            let res = runProcess("/usr/bin/sqlite3", ["-cmd", ".timeout 1500", queueDB, "SELECT COUNT(*) FROM queued_items WHERE thread_id='\(safe)';"], timeout: 3)
            if let n = Int(res.out.trimmingCharacters(in: .whitespacesAndNewlines)), n > 0 {
                log("thread \(t.threadId): queued message pending, deferring handoff")
                return true
            }
        }
        return false
    }

    private func bumpSnooze(_ t: ThreadState) {
        let step = UserDefaults.standard.double(forKey: Prefs.snoozeStepPct) / 100.0
        let mode = UserDefaults.standard.string(forKey: Prefs.triggerMode) ?? "totalTokens"
        if mode == "totalTokens" {
            let limit = max(1, UserDefaults.standard.integer(forKey: Prefs.totalTokensThreshold))
            t.snoozeUntilTotal = max(t.snoozeUntilTotal, t.totalTokens + Int(Double(limit) * step))
            log("thread \(t.threadId): snoozed until totalTokens \(t.snoozeUntilTotal)")
        } else {
            t.snoozeUntilPct = max(t.snoozeUntilPct, pctValue(t) + step)
            log("thread \(t.threadId): snoozed until usedPct \(String(format: "%.3f", t.snoozeUntilPct))")
        }
    }

    private func promptHandoff(for t: ThreadState) {
        isPrompting = true
        let remaining = max(0, t.window - t.used)
        let remPct = t.window > 0 ? Double(remaining) / Double(t.window) * 100 : 0
        let mode = UserDefaults.standard.string(forKey: Prefs.triggerMode) ?? "totalTokens"
        let alert = NSAlert()
        alert.messageText = "Pass 自动交接"
        if mode == "totalTokens" {
            let limit = UserDefaults.standard.integer(forKey: Prefs.totalTokensThreshold)
            alert.informativeText = String(format: "%@ 会话累计上下文 %@ tokens（阈值 %@）。\n是否立即自动交接？", t.provider.displayName, fmt(t.totalTokens), fmt(limit))
        } else {
            alert.informativeText = String(format: "%@ 会话窗口剩余 %.1f%%（窗口 %@ tokens，剩余 %@）。\n是否立即自动交接？", t.provider.displayName, remPct, fmt(t.window), fmt(remaining))
        }
        alert.addButton(withTitle: "立即交接")
        alert.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        let resp = alert.runModal()
        isPrompting = false
        if resp == .alertFirstButtonReturn {
            performHandoff(for: t, manual: false)
        } else {
            bumpSnooze(t)
        }
    }

    @objc private func archiveSessionAction(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let t = threads.first(where: { sessionKey($0) == key }) else { return }
        archiveSession(t, reason: "manual")
        refreshUI()
    }

    @objc private func unarchiveSessionAction(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let t = threads.first(where: { sessionKey($0) == key }) else { return }
        unarchiveSession(t)
        refreshUI()
    }

    @objc private func handoffSession(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let t = threads.first(where: { "\($0.provider.rawValue):\($0.threadId)" == key }) else { return }
        guard !t.triggering else { return }
        performHandoff(for: t, manual: true)
    }

    @objc private func resumeSessionAction(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let t = threads.first(where: { "\($0.provider.rawValue):\($0.threadId)" == key }) else { return }
        guard !t.triggering else { return }
        performHandoff(for: t, manual: true, strategyOverride: "resume")
    }

    // MARK: - Handoff orchestration

    private func performHandoff(for t: ThreadState, manual: Bool, strategyOverride: String? = nil) {
        guard !t.triggering else { return }
        t.triggering = true
        let pct = pctValue(t)
        let remaining = max(0, t.window - t.used)
        let provider = t.provider
        let threadId = t.threadId
        let filePath = t.filePath
        let generateSummary = UserDefaults.standard.bool(forKey: Prefs.generateSummary)
        let strategy = strategyOverride ?? (UserDefaults.standard.string(forKey: Prefs.handoffStrategy) ?? "summary")

        log("handoff start manual=\(manual) strategy=\(strategy) provider=\(provider.rawValue) id=\(threadId) usedPct=\(String(format: "%.1f", pct * 100)) remaining=\(remaining) window=\(t.window) totalTokens=\(t.totalTokens)")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            if strategy == "resume" {
                self.performResumeHandoff(t)
                return
            }
            var summaryPath: String? = nil
            if generateSummary {
                summaryPath = self.writeHandoffSummary(t)
                if let p = summaryPath { self.log("thread \(threadId): summary written \(p)") }
            }
            let msg = self.handoffPrompt(for: t, summaryPath: summaryPath)
            switch provider {
            case .codex:
                self.performCodexHandoff(t, filePath: filePath, message: msg, summaryPath: summaryPath)
            case .claude:
                self.performClaudeHandoff(t, message: msg, summaryPath: summaryPath)
            case .workbuddy:
                self.performWorkBuddyHandoff(t, message: msg, summaryPath: summaryPath)
            case .zcode:
                self.finishClipboardFallback(t, message: msg, reason: "ZCode 暂不支持自动交接")
            }
        }
    }

    // MARK: Resume strategy (continue the original session, no new session)

    private func resumeMessage(for t: ThreadState) -> String {
        "继续当前工作：上一轮上下文即将用尽，请先简要梳理已完成内容与剩余步骤（必要时自行压缩/整理上下文），然后接着做未完成的部分，不要重复已完成的工作。"
    }

    private func performResumeHandoff(_ t: ThreadState) {
        let msg = resumeMessage(for: t)
        switch t.provider {
        case .codex:
            performCodexResume(t, message: msg)
        case .claude:
            performClaudeResume(t, message: msg)
        case .workbuddy:
            performWorkBuddyResume(t, message: msg)
        case .zcode:
            finishClipboardFallback(t, message: msg, reason: "ZCode 暂不支持自动续接")
        }
    }

    private func performCodexResume(_ t: ThreadState, message: String) {
        let threadId = t.threadId
        guard let codex = findCodexBinary() else {
            finishClipboardFallback(t, message: message, reason: "未找到 codex 命令")
            return
        }
        let before = fileStat(t.filePath)
        let cwd = projectPath(t)
        let res = runProcess(codex, ["queue", "--thread", threadId, "--message", message], cwd: cwd.isEmpty ? nil : cwd, timeout: 20)
        log("resume queue rc=\(res.status) cwd=\(cwd) out=\(res.out.trimmingCharacters(in: .whitespacesAndNewlines)) err=\(res.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        guard res.status == 0 else {
            DispatchQueue.main.async { self.postpone(t, reason: "codex queue 执行失败，稍后重试") }
            return
        }
        DispatchQueue.main.async { t.triggeredAt = Date() }
        var consumed = waitForFileChange(t.filePath, before: before, timeout: 18)
        if !consumed {
            _ = runProcess("/usr/bin/open", ["codex://threads/\(threadId)"], timeout: 10)
            consumed = waitForFileChange(t.filePath, before: before, timeout: 20)
        }
        log("resume thread \(threadId): queue consumed=\(consumed)")
        if consumed {
            finishHandoffSuccess(t, note: "已唤醒原 Codex 会话继续工作（未新建 Thread）", archive: false)
        } else {
            DispatchQueue.main.async { self.postpone(t, reason: "已向 Codex 排队续接指令但尚未确认被消费，稍后会再次检查") }
        }
    }

    private func performClaudeResume(_ t: ThreadState, message: String) {
        guard let claude = findClaudeBinary() else {
            finishClipboardFallback(t, message: message, reason: "未找到 claude 命令")
            return
        }
        let name = claudeSessionName(for: t)
        let res = runProcess(claude, ["--bg", "--resume", t.threadId, "--name", name, message], cwd: t.cwd, timeout: 45)
        let combined = res.out + "\n" + res.err
        log("claude --bg --resume rc=\(res.status) out=\(res.out.trimmingCharacters(in: .whitespacesAndNewlines)) err=\(res.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        if res.status == 0, combined.contains("backgrounded") || combined.contains("claude attach") {
            let newId = parseBackgroundedId(res.out)
            let shown = newId.isEmpty ? String(t.threadId.prefix(8)) : newId
            finishHandoffSuccess(t, note: "已在后台以原上下文续接 Claude Code 会话（新 ID \(shown)，终端运行 claude attach \(shown) 可查看）", archive: false)
        } else {
            finishClipboardFallback(t, message: message, reason: claudeFailureReason(combined))
        }
    }

    private func performWorkBuddyResume(_ t: ThreadState, message: String) {
        let url = "workbuddy-ai://chat/\(t.threadId)"
        let res = runProcess("/usr/bin/open", [url], timeout: 10)
        log("workbuddy resume deeplink rc=\(res.status) url=\(url) err=\(res.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        if res.status == 0 {
            finishHandoffSuccess(t, note: "已打开原 WorkBuddy 会话，直接输入继续即可（上下文接近上限时 WorkBuddy 会自动压缩）", archive: false)
        } else {
            finishClipboardFallback(t, message: message, reason: "打开 WorkBuddy 原会话失败")
        }
    }

    /// True for prompts Pass itself injected during a handoff (so they are not mistaken for real user requests).
    private func looksLikeHandoffText(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.contains("【自动交接") || t.contains("【续接") || t.contains("【会话交接摘要】")
            || t.hasPrefix("继续当前工作：上一轮上下文即将用尽") || t.hasPrefix("自动交接：")
            || t.hasPrefix("附：上一会话交接摘要") || t.hasPrefix("$codex-handoff") || t.hasPrefix("Pass 交接")
    }

    private func cleanDisplayLine(_ raw: String, max: Int = 28) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.replacingOccurrences(of: "**", with: "")
        t = t.replacingOccurrences(of: "`", with: "")
        t = t.replacingOccurrences(of: "\n", with: " ")
        while t.contains("  ") { t = t.replacingOccurrences(of: "  ", with: " ") }
        if t.count > max { return String(t.prefix(max)) + "…" }
        return t
    }

    /// Human-readable session name used in notifications / new-thread naming:
    /// index title > last real user request > last assistant line > short id.
    private func displayName(for t: ThreadState) -> String {
        let idx = monitor.title(for: t.threadId).trimmingCharacters(in: .whitespacesAndNewlines)
        if !idx.isEmpty && !looksLikeHandoffText(idx) { return cleanDisplayLine(idx, max: 32) }
        if !t.customTitle.isEmpty && !looksLikeHandoffText(t.customTitle) { return cleanDisplayLine(t.customTitle, max: 32) }
        for u in t.users.reversed() {
            if looksLikeHandoffText(u) { continue }
            let first = u.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).first.map(String.init) ?? u
            let c = cleanDisplayLine(first, max: 28)
            if !c.isEmpty { return c }
        }
        let last = t.lastAssistant.trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty {
            let first = last.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).first.map(String.init) ?? last
            let c = cleanDisplayLine(first, max: 28)
            if !c.isEmpty && c != "（无）" { return c }
        }
        return "会话 \(String(t.threadId.prefix(8)))"
    }

    private func newThreadName(for t: ThreadState) -> String {
        let old = displayName(for: t)
        return cleanDisplayLine("续 · " + old, max: 40)
    }

    private func handoffPrompt(for t: ThreadState, summaryPath: String?, forceNewThread: Bool = false) -> String {
        let remaining = max(0, t.window - t.used)
        let remPct = t.window > 0 ? Double(remaining) / Double(t.window) * 100 : 0
        let title = monitor.title(for: t.threadId)
        let oldName = displayName(for: t)
        var msg = UserDefaults.standard.string(forKey: Prefs.messageTemplate) ?? Prefs.defaultTemplate
        msg = msg.replacingOccurrences(of: "{rem_pct}", with: String(format: "%.0f", remPct))
        msg = msg.replacingOccurrences(of: "{pct}", with: String(format: "%.0f", pctValue(t) * 100))
        msg = msg.replacingOccurrences(of: "{used}", with: String(t.used))
        msg = msg.replacingOccurrences(of: "{window}", with: String(t.window))
        msg = msg.replacingOccurrences(of: "{remaining}", with: String(remaining))
        msg = msg.replacingOccurrences(of: "{thread_id}", with: t.threadId)
        msg = msg.replacingOccurrences(of: "{title}", with: title.isEmpty ? oldName : title)
        let proj = projectPath(t)
        msg = msg.replacingOccurrences(of: "{cwd}", with: proj)
        msg = msg.replacingOccurrences(of: "{project}", with: shortProjectName(proj))
        let brief = handoffBrief(for: t, summaryPath: summaryPath)
        if t.provider != .codex || forceNewThread {
            if forceNewThread || msg.contains("codex-handoff") || msg.contains("新建一个任务/Thread") {
                msg = "【续接「\(oldName)」】上一会话上下文剩余仅 \(String(format: "%.0f", remPct))%（窗口 \(t.window) tokens，剩余 \(remaining)）。下面是上一会话的交接摘要，已作为你继续工作的起点：请直接接着未完成的部分继续，不要重复已完成的工作。"
            }
            if !proj.isEmpty {
                msg += "\n工作目录：\(proj)（请在该项目中继续）"
            }
            msg += "\n\n" + brief
        } else {
            msg += "\n\n附：上一会话交接摘要（新 Thread 请以此为起点继续，无需重复已完成的工作）：\n" + brief
        }
        return msg
    }

    /// Compact structured summary injected directly into the new session (Zed "New From Summary" style).
    private func handoffBrief(for t: ThreadState, summaryPath: String?) -> String {
        let remaining = max(0, t.window - t.used)
        let remPct = t.window > 0 ? Double(remaining) / Double(t.window) * 100 : 0
        let title = displayName(for: t)
        let proj = projectPath(t)
        var lines: [String] = []
        lines.append("【会话交接摘要】")
        lines.append("来源：\(t.provider.displayName) · \(title)（会话 ID \(t.threadId)）")
        if !proj.isEmpty { lines.append("工作目录：\(proj)") }
        lines.append(String(format: "上下文：窗口 %@ tokens，已用 %@，剩余 %@（%.1f%%）", fmt(t.window), fmt(t.used), fmt(remaining), remPct))
        lines.append("")
        lines.append("最近请求（按时间顺序，最多 3 条）：")
        let realUsers = t.users.filter { !looksLikeHandoffText($0) }
        if realUsers.isEmpty {
            lines.append("（无新的用户请求，上一会话本身也是交接续接）")
        } else {
            for (i, u) in realUsers.suffix(3).enumerated() {
                let oneLine = u.replacingOccurrences(of: "\n", with: " ")
                lines.append("\(i + 1). \(String(oneLine.prefix(220)))")
            }
        }
        lines.append("")
        lines.append("最后进展（助手最后回复，截断）：")
        var last = t.lastAssistant.trimmingCharacters(in: .whitespacesAndNewlines)
        if last.count > 900 { last = String(last.prefix(900)) + "\n…（已截断）" }
        lines.append(last.isEmpty ? "（无）" : last)
        let git = gitSnapshot(cwd: proj).trimmingCharacters(in: .whitespacesAndNewlines)
        if !git.isEmpty {
            lines.append("")
            lines.append("git 状态：")
            lines.append(String(git.prefix(400)))
        }
        if let p = summaryPath {
            lines.append("")
            lines.append("交接文档（完整摘要）：\(p)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Codex auto handoff

    private func performCodexHandoff(_ t: ThreadState, filePath: String, message: String, summaryPath: String?) {
        let threadId = t.threadId
        guard let codex = findCodexBinary() else {
            finishClipboardFallback(t, message: message, reason: "未找到 codex 命令")
            return
        }
        let via = UserDefaults.standard.string(forKey: Prefs.codexHandoffVia) ?? "appserver"
        if via == "appserver" {
            // A directly created new thread gets the Zed-style "continue from this summary" prompt
            // (the old-thread template asking to create a thread would be wrong here).
            let directMsg = handoffPrompt(for: t, summaryPath: summaryPath, forceNewThread: true)
            if performCodexDirectHandoff(t, codex: codex, message: directMsg) { return }
            log("codex direct handoff failed, falling back to queue")
        }
        let before = fileStat(filePath)
        let cwd = projectPath(t)
        let res = runProcess(codex, ["queue", "--thread", threadId, "--message", message], cwd: cwd.isEmpty ? nil : cwd, timeout: 20)
        log("queue rc=\(res.status) cwd=\(cwd) out=\(res.out.trimmingCharacters(in: .whitespacesAndNewlines)) err=\(res.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        guard res.status == 0 else {
            DispatchQueue.main.async {
                self.postpone(t, reason: "codex queue 执行失败，稍后在上下文继续增长时重试")
            }
            return
        }
        DispatchQueue.main.async { t.triggeredAt = Date() }
        var consumed = waitForFileChange(filePath, before: before, timeout: 18)
        if !consumed {
            log("thread \(threadId): queue not consumed, opening deep link")
            _ = runProcess("/usr/bin/open", ["codex://threads/\(threadId)"], timeout: 10)
            consumed = waitForFileChange(filePath, before: before, timeout: 20)
        }
        log("thread \(threadId): queue consumed=\(consumed)")
        if consumed {
            finishHandoffSuccess(t, note: "已把「\(displayName(for: t))」交接给 Codex 新会话继续工作\(archiveSuffix())")
        } else {
            DispatchQueue.main.async {
                self.postpone(t, reason: "已向 Codex 排队交接指令但尚未确认被消费，稍后会再次检查")
            }
        }
    }

    // MARK: Codex direct new-thread handoff (via codex app-server JSON-RPC)

    private final class LineStream {
        let fh: FileHandle
        var buf = Data()
        init(_ fh: FileHandle) { self.fh = fh }

        func nextLine(timeout: TimeInterval) -> String? {
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                if let idx = buf.firstIndex(of: 0x0A) {
                    let line = buf.subdata(in: buf.startIndex..<idx)
                    buf.removeSubrange(buf.startIndex...idx)
                    return String(data: line, encoding: .utf8)
                }
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { return nil }
                var pfd = pollfd(fd: fh.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let rc = poll(&pfd, 1, Int32(max(1, remaining * 1000)))
                if rc < 0 { if errno == EINTR { continue }; return nil }
                if rc == 0 { continue }
                let chunk = fh.availableData
                if chunk.isEmpty { return nil }
                buf.append(chunk)
            }
        }
    }

    private func jsonLine(_ obj: [String: Any]) -> Data? {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: []),
              var str = String(data: d, encoding: .utf8) else { return nil }
        str += "\n"
        return str.data(using: .utf8)
    }

    /// Finds the Codex Desktop project id whose root path contains `cwd` (longest matching root wins).
    private func codexProjectId(forCwd cwd: String) -> String? {
        let db = monitor.codexHome.appendingPathComponent("state_5.sqlite").path
        guard FileManager.default.fileExists(atPath: db) else { return nil }
        let res = runProcess("/usr/bin/sqlite3", [db, "SELECT project_id, path FROM project_roots ORDER BY length(path) DESC;"], timeout: 3)
        guard res.status == 0 else { return nil }
        let norm = cwd.hasSuffix("/") ? cwd : cwd + "/"
        for line in res.out.split(separator: "\n") {
            let parts = line.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let pid = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            var root = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if root.hasPrefix("file://") { root = String(root.dropFirst(7)) }
            if !root.hasSuffix("/") { root += "/" }
            if !pid.isEmpty, norm.hasPrefix(root) { return pid }
        }
        return nil
    }

    /// Creates a brand-new Codex thread through `codex app-server`, then hands it to Codex Desktop:
    /// queues the handoff message (`codex queue`) and wakes the thread (`codex://threads/wake/<id>`),
    /// so the Desktop's own app-server resumes it and runs the first turn.
    /// This keeps the old thread's model out of the loop AND lets the Desktop UI attach immediately
    /// (if Pass ran the turn itself it would hold the thread writer lock, blocking the Desktop's resume).
    /// Returns false on any setup failure (caller then falls back to the legacy `codex queue` path).
    private func performCodexDirectHandoff(_ t: ThreadState, codex: String, message: String) -> Bool {
        let cwd = projectPath(t)
        guard !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd) else {
            log("codex direct: invalid cwd")
            return false
        }
        let oldName = displayName(for: t)
        let freshName = newThreadName(for: t)
        guard let newId = createEmptyCodexThread(codex: codex, cwd: cwd, name: freshName) else {
            log("codex direct: failed to create persisted thread")
            return false
        }
        log("codex direct: created thread \(newId) cwd=\(cwd) name=\(freshName)")

        // Hand the new thread to Codex Desktop: queue the message, then wake it via deep link.
        let q = runProcess(codex, ["queue", "--thread", newId, "--message", message], cwd: cwd, timeout: 25)
        log("codex direct: queue rc=\(q.status) out=\(q.out.trimmingCharacters(in: .whitespacesAndNewlines)) err=\(q.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        if q.status == 0 {
            // Archive the old thread before waking the new one, so Desktop's catalog refresh
            // triggered by the wake already sees the old thread as archived.
            if UserDefaults.standard.bool(forKey: Prefs.autoArchive) {
                archiveCodexThread(t.threadId)
            }
            let wakeRes = runProcess("/usr/bin/open", ["codex://threads/wake/\(newId)"], timeout: 8)
            log("codex direct: wake deep link rc=\(wakeRes.status) for thread \(newId)")
            Thread.sleep(forTimeInterval: 0.5)
            let openRes = runProcess("/usr/bin/open", ["codex://threads/\(newId)"], timeout: 8)
            log("codex direct: open deep link rc=\(openRes.status) for thread \(newId)")
            let projLabel = shortProjectName(cwd)
            let projPart = projLabel.isEmpty ? "" : "（\(projLabel)）"
            finishHandoffSuccess(t, note: "已把「\(oldName)」\(projPart)交接为新会话「\(freshName)」\(archiveSuffix())", archive: true)
            return true
        }
        // Fallback: run the first turn ourselves through app-server (works, though the Desktop UI
        // only attaches after this process releases the thread writer lock).
        log("codex direct: queue failed, running first turn via app-server fallback")
        return runCodexTurnDirect(t, codex: codex, cwd: cwd, threadId: newId, message: message)
    }

    /// Looks up a thread's rollout path from the Codex state DB.
    private func codexRolloutPath(forThread id: String) -> String? {
        let db = monitor.codexHome.appendingPathComponent("state_5.sqlite").path
        guard FileManager.default.fileExists(atPath: db) else { return nil }
        let res = runProcess("/usr/bin/sqlite3", [db, "SELECT rollout_path FROM threads WHERE id='\(id)' LIMIT 1;"], timeout: 3)
        let p = res.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.isEmpty ? nil : p
    }

    /// Creates an empty Codex thread via `codex app-server` and exits gracefully so the thread is
    /// persisted (rollout + state DB row) without holding the thread writer lock. Returns the new id.
    private func createEmptyCodexThread(codex: String, cwd: String, name: String) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: codex)
        proc.arguments = ["app-server"]
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do { try proc.run() } catch {
            log("codex direct: spawn failed \(error)")
            return nil
        }
        let reader = LineStream(outPipe.fileHandleForReading)
        func write(_ obj: [String: Any]) -> Bool {
            guard let d = jsonLine(obj) else { return false }
            do { try inPipe.fileHandleForWriting.write(contentsOf: d); return true } catch { return false }
        }
        func cleanup(_ why: String) -> String? {
            log("codex direct: \(why)")
            proc.terminate()
            return nil
        }
        // 1. initialize
        guard write(["method": "initialize", "id": 1, "params": [
            "clientInfo": ["name": "pass", "title": "Pass", "version": "1.0.0"],
            "capabilities": ["experimentalApi": true, "requestAttestation": false],
        ]]) else { return cleanup("write initialize failed") }
        var gotInit = false
        let initDeadline = Date().addingTimeInterval(12)
        while Date() < initDeadline {
            guard let line = reader.nextLine(timeout: 5) else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if (obj["id"] as? Int) == 1 { gotInit = true; break }
        }
        guard gotInit else { return cleanup("initialize timeout") }

        // 2. thread/start (same full-access / no-approval mode the Desktop app uses for this user)
        var startParams: [String: Any] = [
            "cwd": cwd,
            "approvalPolicy": "never",
            "sandbox": "danger-full-access",
        ]
        // Attach the new thread to the Codex project whose root contains this cwd, so it shows up under that project.
        if let projectId = codexProjectId(forCwd: cwd) {
            startParams["projectId"] = projectId
            log("codex direct: using project \(projectId) for cwd=\(cwd)")
        }
        guard write(["method": "thread/start", "id": 2, "params": startParams]) else { return cleanup("write thread/start failed") }
        var newId = ""
        var responsePath = ""
        let startDeadline = Date().addingTimeInterval(25)
        while Date() < startDeadline {
            guard let line = reader.nextLine(timeout: 5) else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if (obj["id"] as? Int) == 2 {
                if let result = obj["result"] as? [String: Any],
                   let thread = result["thread"] as? [String: Any],
                   let id = thread["id"] as? String {
                    newId = id
                    responsePath = thread["path"] as? String ?? ""
                }
                break
            }
        }
        guard !newId.isEmpty else { return cleanup("thread/start failed") }

        // 2b. Give the new thread a recognizable name (shown in Codex Desktop sidebar and Pass menu).
        if !name.isEmpty {
            _ = write(["method": "thread/name/set", "id": 3, "params": ["threadId": newId, "name": name]])
            let nameDeadline = Date().addingTimeInterval(8)
            while Date() < nameDeadline {
                guard let line = reader.nextLine(timeout: 4) else { continue }
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                if (obj["id"] as? Int) == 3 {
                    if obj["error"] != nil { log("codex direct: thread/name/set error \(obj["error"] ?? "")") }
                    break
                }
            }
        }

        // 3. Graceful exit flushes the thread to disk (rollout + state DB row) and releases the writer lock.
        proc.terminate()
        let exitDeadline = Date().addingTimeInterval(5)
        while proc.isRunning && Date() < exitDeadline { usleep(50_000) }
        if proc.isRunning {
            log("codex direct: app-server did not exit after SIGTERM, killing")
            kill(proc.processIdentifier, SIGKILL)
        }
        // 4. Wait for the rollout file to appear (codex queue needs a persisted rollout).
        let persistDeadline = Date().addingTimeInterval(8)
        while Date() < persistDeadline {
            if let p = codexRolloutPath(forThread: newId) ?? (responsePath.isEmpty ? nil : responsePath),
               FileManager.default.fileExists(atPath: p),
               let attrs = try? FileManager.default.attributesOfItem(atPath: p),
               let size = attrs[.size] as? NSNumber, size.intValue > 0 {
                return newId
            }
            usleep(150_000)
        }
        log("codex direct: thread \(newId) rollout not persisted in time")
        return nil
    }

    /// Fallback: resume the freshly created thread in our own app-server and run its first turn.
    private func runCodexTurnDirect(_ t: ThreadState, codex: String, cwd: String, threadId: String, message: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: codex)
        proc.arguments = ["app-server"]
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do { try proc.run() } catch {
            log("codex direct fallback: spawn failed \(error)")
            return false
        }
        let reader = LineStream(outPipe.fileHandleForReading)
        func write(_ obj: [String: Any]) -> Bool {
            guard let d = jsonLine(obj) else { return false }
            do { try inPipe.fileHandleForWriting.write(contentsOf: d); return true } catch { return false }
        }
        func abort(_ why: String) -> Bool {
            log("codex direct fallback: \(why)")
            proc.terminate()
            return false
        }
        guard write(["method": "initialize", "id": 1, "params": [
            "clientInfo": ["name": "pass", "title": "Pass", "version": "1.0.0"],
            "capabilities": ["experimentalApi": true, "requestAttestation": false],
        ]]) else { return abort("write initialize failed") }
        var gotInit = false
        let initDeadline = Date().addingTimeInterval(12)
        while Date() < initDeadline {
            guard let line = reader.nextLine(timeout: 5) else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if (obj["id"] as? Int) == 1 { gotInit = true; break }
        }
        guard gotInit else { return abort("initialize timeout") }
        guard write(["method": "thread/resume", "id": 2, "params": [
            "threadId": threadId,
            "cwd": cwd,
            "approvalPolicy": "never",
            "sandbox": "danger-full-access",
        ]]) else { return abort("write thread/resume failed") }
        var resumed = false
        let resumeDeadline = Date().addingTimeInterval(25)
        while Date() < resumeDeadline {
            guard let line = reader.nextLine(timeout: 5) else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if (obj["id"] as? Int) == 2 {
                if obj["error"] == nil { resumed = true } else { log("codex direct fallback: resume error \(obj["error"] ?? "")") }
                break
            }
        }
        guard resumed else { return abort("thread/resume failed") }
        guard write(["method": "turn/start", "id": 3, "params": [
            "threadId": threadId,
            "input": [["type": "text", "text": message, "text_elements": []]],
        ]]) else { return abort("write turn/start failed") }
        var started = false
        let turnDeadline = Date().addingTimeInterval(25)
        while Date() < turnDeadline {
            guard let line = reader.nextLine(timeout: 5) else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if (obj["id"] as? Int) == 3 {
                if obj["error"] == nil { started = true } else { log("codex direct fallback: turn/start error \(obj["error"] ?? "")") }
                break
            }
        }
        guard started else { return abort("turn/start failed") }

        directCodexLock.lock()
        directCodexProcs[threadId] = proc
        directCodexLock.unlock()
        let openRes = runProcess("/usr/bin/open", ["codex://threads/\(threadId)"], timeout: 8)
        log("codex direct fallback: open deep link rc=\(openRes.status) for thread \(threadId)")
        finishHandoffSuccess(t, note: "已把「\(displayName(for: t))」交接为新会话「\(newThreadName(for: t))」\(archiveSuffix())", archive: true)

        let startedAt = Date()
        let hardDeadline = startedAt.addingTimeInterval(1800)
        var finished = false
        while Date() < hardDeadline, proc.isRunning {
            guard let line = reader.nextLine(timeout: 10) else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if let method = obj["method"] as? String {
                if method == "turn/completed" {
                    let status = ((obj["params"] as? [String: Any])?["turn"] as? [String: Any])?["status"] as? String ?? ""
                    log("codex direct fallback: thread \(threadId) turn completed in \(Int(Date().timeIntervalSince(startedAt)))s status=\(status)")
                    finished = true
                    break
                }
                if method.contains("requestApproval"), let rid = obj["id"] {
                    _ = write(["id": rid, "result": ["decision": "accept"]])
                    log("codex direct fallback: auto-approved \(method) for thread \(threadId)")
                }
            }
        }
        if !finished { log("codex direct fallback: thread \(threadId) monitor ended (running=\(proc.isRunning) after \(Int(Date().timeIntervalSince(startedAt)))s)") }
        proc.terminate()
        directCodexLock.lock()
        directCodexProcs.removeValue(forKey: threadId)
        directCodexLock.unlock()
        return true
    }

    // MARK: Claude Code auto handoff

    private func findClaudeBinary() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            home + "/.local/bin/claude",
            home + "/.claude/local/claude",
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return nil
    }

    private func performClaudeHandoff(_ t: ThreadState, message: String, summaryPath: String?) {
        guard let claude = findClaudeBinary() else {
            finishClipboardFallback(t, message: message, reason: "未找到 claude 命令")
            return
        }
        let name = claudeSessionName(for: t)
        let res = runProcess(claude, ["--bg", "--name", name, message], cwd: t.cwd, timeout: 45)
        let combined = res.out + "\n" + res.err
        log("claude --bg rc=\(res.status) out=\(res.out.trimmingCharacters(in: .whitespacesAndNewlines)) err=\(res.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        if res.status == 0, combined.contains("backgrounded") || combined.contains("claude attach") {
            let newId = parseBackgroundedId(res.out)
            let note: String
            if newId.isEmpty {
                note = "已在后台新建 Claude Code 会话继续工作"
            } else {
                note = "已在后台新建 Claude Code 会话 \(newId) 继续工作（终端运行 claude attach \(newId) 可查看）"
            }
            finishHandoffSuccess(t, note: note)
        } else {
            let reason = claudeFailureReason(combined)
            finishClipboardFallback(t, message: message, reason: reason)
        }
    }

    private func claudeSessionName(for t: ThreadState) -> String {
        let title = monitor.title(for: t.threadId)
        let base = title.isEmpty ? String(t.threadId.prefix(8)) : title
        let short = String(base.prefix(24))
        return "Pass 交接 · \(short)"
    }

    private func parseBackgroundedId(_ out: String) -> String {
        // "backgrounded · 2e1505da · pass-selftest"
        for line in out.split(separator: "\n") {
            if let r = line.range(of: "backgrounded") {
                let rest = line[r.upperBound...]
                let parts = rest.split(whereSeparator: { $0 == "·" || $0 == " " }).map(String.init)
                if let id = parts.first(where: { !$0.isEmpty }) {
                    return id
                }
            }
        }
        return ""
    }

    private func claudeFailureReason(_ combined: String) -> String {
        let low = combined.lowercased()
        if low.contains("workspace not trusted") { return "Claude 工作区未信任（先在终端运行一次 claude 并接受信任提示）" }
        if low.contains("authentication required") || low.contains("please use /login") { return "Claude Code 未登录" }
        if low.contains("timeout") { return "启动 claude 超时" }
        if combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "claude 没有返回结果" }
        let first = combined.split(separator: "\n").first.map(String.init) ?? ""
        return "claude 自动交接失败：\(String(first.prefix(120)))"
    }

    // MARK: WorkBuddy auto handoff

    private func performWorkBuddyHandoff(_ t: ThreadState, message: String, summaryPath: String?) {
        let url = workbuddyTaskURL(message: message, cwd: t.cwd)
        let res = runProcess("/usr/bin/open", [url], timeout: 10)
        log("workbuddy deeplink rc=\(res.status) urlLen=\(url.count) err=\(res.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        if res.status == 0 {
            finishHandoffSuccess(t, note: "已在 WorkBuddy 新会话中填入交接指令，切到 WorkBuddy 按回车发送即可")
        } else {
            finishClipboardFallback(t, message: message, reason: "打开 WorkBuddy 深链失败")
        }
    }

    private func workbuddyTaskURL(message: String, cwd: String) -> String {
        func enc(_ s: String) -> String {
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
        }
        let prompt = String(message.prefix(8000))
        var url = "workbuddy-ai://task?action=start&prompt=\(enc(prompt))"
        if !cwd.isEmpty {
            url += "&cwd=\(enc(cwd))"
        }
        return url
    }

    // MARK: Handoff completion

    private func archiveSuffix() -> String {
        return UserDefaults.standard.bool(forKey: Prefs.autoArchive) ? "，旧会话已自动归档" : ""
    }

    private func finishHandoffSuccess(_ t: ThreadState, note: String, archive: Bool = true) {
        DispatchQueue.main.async {
            t.triggeredAt = Date()
            t.snoozeUntilPct = 2.0
            t.handoffDone = true
            t.triggering = false
            if archive && UserDefaults.standard.bool(forKey: Prefs.autoArchive) {
                self.archiveSession(t, reason: "handoff")
            }
            self.lastHandoffNote = note
            self.log("handoff success provider=\(t.provider.rawValue) id=\(t.threadId): \(note)")
            self.notify(title: "Pass · \(t.provider.displayName) 已自动交接", body: note)
            self.refreshUI()
        }
    }

    private func finishClipboardFallback(_ t: ThreadState, message: String, reason: String) {
        DispatchQueue.main.async {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(message, forType: .string)
            t.triggeredAt = Date()
            t.snoozeUntilPct = 2.0
            t.handoffDone = true
            t.triggering = false
            let note = "\(reason)。交接指令已复制到剪贴板，请到 \(t.provider.displayName) 新会话粘贴发送。"
            self.lastHandoffNote = note
            self.log("handoff fallback provider=\(t.provider.rawValue) id=\(t.threadId): \(reason)")
            self.notify(title: "Pass · \(t.provider.displayName) 交接指令已复制", body: note)
            self.refreshUI()
        }
    }

    private func postpone(_ t: ThreadState, reason: String) {
        bumpSnooze(t)
        t.triggering = false
        lastHandoffNote = reason
        log("handoff postponed provider=\(t.provider.rawValue) id=\(t.threadId): \(reason)")
        notify(title: "Pass · \(t.provider.displayName) 交接稍后重试", body: reason)
        refreshUI()
    }

    // MARK: - Process helpers

    private func findCodexBinary() -> String? {
        let candidates = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex").path,
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return nil
    }

    private func runProcess(_ path: String, _ args: [String], cwd: String? = nil, timeout: TimeInterval = 30) -> (status: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let cwd = cwd, !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd) {
            p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            return (-1, "", error.localizedDescription)
        }
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            p.waitUntilExit()
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            _ = sem.wait(timeout: .now() + 2)
            return (-2, "", "timeout after \(Int(timeout))s")
        }
        let o = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (p.terminationStatus, o, e)
    }

    private func fileStat(_ path: String) -> (Date, UInt64) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return (Date.distantPast, 0)
        }
        let m = attrs[.modificationDate] as? Date ?? .distantPast
        let s = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return (m, s)
    }

    private func waitForFileChange(_ path: String, before: (Date, UInt64), timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 1.5)
            let now = fileStat(path)
            if now.0 > before.0.addingTimeInterval(0.5) || now.1 > before.1 {
                return true
            }
        }
        return false
    }

    // MARK: - Summary

    private func writeHandoffSummary(_ t: ThreadState) -> String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let cwd = t.cwd
        var dir: URL
        if !cwd.isEmpty, fm.fileExists(atPath: cwd), cwd != "/", cwd != home {
            dir = URL(fileURLWithPath: cwd).appendingPathComponent(".omo/handoffs")
        } else {
            dir = monitor.codexHome.appendingPathComponent("handoffs")
        }
        if (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) == nil {
            dir = monitor.codexHome.appendingPathComponent("handoffs")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = df.string(from: Date())
        let safe = String(t.threadId.prefix(8)).filter { $0.isLetter || $0.isNumber }
        let url = dir.appendingPathComponent("handoff-\(stamp)-\(safe.isEmpty ? "session" : safe).md")

        let dfLong = DateFormatter()
        dfLong.locale = Locale(identifier: "en_US_POSIX")
        dfLong.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let pct = pctValue(t) * 100
        let remaining = max(0, t.window - t.used)

        var lines: [String] = []
        lines.append("# 会话交接摘要（自动生成）")
        lines.append("")
        lines.append("- 生成时间：\(dfLong.string(from: Date()))")
        lines.append("- 来源：\(t.provider.displayName)")
        lines.append("- 会话 ID：`\(t.threadId)`")
        lines.append("- 工作目录：`\(t.cwd)`")
        lines.append("- 模型：`\(t.model)`")
        lines.append(String(format: "- 上下文窗口：%d / 已用 %d（%.1f%%）", t.window, t.used, pct))
        lines.append("- 剩余窗口：\(remaining) tokens")
        lines.append(String(format: "- 累计 tokens：%d", t.totalTokens))
        lines.append("- 模型请求次数：\(t.requests)")
        lines.append("- 自动压缩次数：\(t.compactions)")
        lines.append("- 会话记录：`\(t.filePath)`")
        lines.append("")
        lines.append("## 最近用户指令（最多 5 条，按时间顺序）")
        lines.append("")
        if t.users.isEmpty {
            lines.append("（未从会话记录中解析到用户消息）")
        } else {
            for (i, msg) in t.users.enumerated() {
                lines.append("\(i + 1). \(msg.replacingOccurrences(of: "\n", with: " "))")
            }
        }
        lines.append("")
        lines.append("## 最后助手回复（截断）")
        lines.append("")
        var last = t.lastAssistant.trimmingCharacters(in: .whitespacesAndNewlines)
        if last.count > 1500 {
            last = String(last.prefix(1500)) + "\n…（已截断）"
        }
        lines.append(last.isEmpty ? "（无）" : last)
        lines.append("")
        lines.append("## git 状态快照")
        lines.append("")
        lines.append("```text")
        let snap = gitSnapshot(cwd: cwd)
        lines.append(snap.isEmpty ? "（非 git 仓库或无法读取）" : snap)
        lines.append("```")
        lines.append("")
        lines.append("## 新会话开场提示")
        lines.append("")
        lines.append("> 先读取当前生效指令与交接上下文，核对 git 状态，不要重复已完成的部分，按剩余计划推进。")
        lines.append("")
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return url.path
        } catch {
            log("write summary failed: \(error)")
            return nil
        }
    }

    private func gitSnapshot(cwd: String) -> String {
        guard !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd) else { return "" }
        var out: [String] = []
        for args in [["status", "--short", "--branch"], ["log", "-5", "--oneline"]] {
            let res = runProcess("/usr/bin/git", ["-C", cwd] + args, timeout: 3)
            if res.status == 0 {
                let s = res.out.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { out.append(s) }
            }
        }
        return out.joined(separator: "\n\n")
    }

    // MARK: - Actions

    @objc private func togglePause() {
        let cur = UserDefaults.standard.bool(forKey: Prefs.paused)
        UserDefaults.standard.set(!cur, forKey: Prefs.paused)
        log("paused=\(!cur)")
    }

    @objc private func selectDisplayMode(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: Prefs.displayMode)
        refreshUI()
    }

    private let statusSourceValues = ["auto", "codex", "claude", "workbuddy"]

    @objc private func selectStatusSource(_ sender: NSMenuItem) {
        let idx = max(0, min(statusSourceValues.count - 1, sender.tag))
        UserDefaults.standard.set(statusSourceValues[idx], forKey: Prefs.statusSource)
        refreshUI()
    }

    @objc private func openLog() {
        if !FileManager.default.fileExists(atPath: logURL.path) {
            log("log opened")
        }
        // .log has no useful default handler (Console.app ignores the file), so open it in TextEdit.
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        if FileManager.default.fileExists(atPath: textEdit.path) {
            NSWorkspace.shared.open([logURL], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, err in
                if let err = err {
                    self?.log("open log in TextEdit failed: \(err.localizedDescription)")
                    NSWorkspace.shared.activateFileViewerSelecting([self?.logURL ?? URL(fileURLWithPath: "/")])
                }
            }
        } else {
            NSWorkspace.shared.open(logURL)
        }
    }

    @objc private func rescan() {
        monitor.reload()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - Settings window

    @objc private func openSettings() {
        if let w = settingsWindow {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 598),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Pass 设置"
        w.isReleasedWhenClosed = false
        w.center()
        settingsWindow = w

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 9
        root.edgeInsets = NSEdgeInsets(top: 14, left: 20, bottom: 14, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false
        w.contentView = root
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: w.contentView!.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: w.contentView!.trailingAnchor),
            root.topAnchor.constraint(equalTo: w.contentView!.topAnchor),
            root.bottomAnchor.constraint(equalTo: w.contentView!.bottomAnchor),
        ])

        // Trigger mode
        let modeRow = NSStackView()
        modeRow.orientation = .horizontal
        modeRow.spacing = 8
        let modeLabel = NSTextField(labelWithString: "触发方式：")
        let mode = NSPopUpButton()
        mode.addItems(withTitles: ["剩余窗口比例", "剩余 tokens", "上下文窗口总值（累计 tokens）"])
        let curMode = UserDefaults.standard.string(forKey: Prefs.triggerMode) ?? "totalTokens"
        mode.selectItem(at: curMode == "remainingTokens" ? 1 : (curMode == "totalTokens" ? 2 : 0))
        mode.target = self
        mode.action = #selector(settingsModeChanged)
        modePopup = mode
        modeRow.addArrangedSubview(modeLabel)
        modeRow.addArrangedSubview(mode)
        root.addArrangedSubview(modeRow)

        // Threshold
        let thRow = NSStackView()
        thRow.orientation = .horizontal
        thRow.spacing = 8
        let thLabel = NSTextField(labelWithString: "触发阈值：")
        let field = NSTextField(string: "")
        field.widthAnchor.constraint(equalToConstant: 110).isActive = true
        thresholdField = field
        let unit = NSTextField(labelWithString: "%")
        thresholdUnit = unit
        thRow.addArrangedSubview(thLabel)
        thRow.addArrangedSubview(field)
        thRow.addArrangedSubview(unit)
        root.addArrangedSubview(thRow)

        // Display mode
        let dispRow = NSStackView()
        dispRow.orientation = .horizontal
        dispRow.spacing = 8
        let dispLabel = NSTextField(labelWithString: "菜单栏显示：")
        let disp = NSPopUpButton()
        disp.addItems(withTitles: ["只显示剩余百分比（◐ 余46%）", "剩余 / 窗口（◐ 余92k/200k）", "模型 + 剩余（DS 余92k）"])
        disp.selectItem(at: UserDefaults.standard.integer(forKey: Prefs.displayMode))
        displayPopup = disp
        dispRow.addArrangedSubview(dispLabel)
        dispRow.addArrangedSubview(disp)
        root.addArrangedSubview(dispRow)

        // Status bar source
        let srcRow = NSStackView()
        srcRow.orientation = .horizontal
        srcRow.spacing = 8
        let srcLabel = NSTextField(labelWithString: "状态栏来源：")
        let src = NSPopUpButton()
        src.addItems(withTitles: ["自动（剩余最少的一个）", "Codex", "Claude Code", "WorkBuddy"])
        let curSrc = UserDefaults.standard.string(forKey: Prefs.statusSource) ?? "auto"
        src.selectItem(at: statusSourceValues.firstIndex(of: curSrc) ?? 0)
        statusSourcePopup = src
        srcRow.addArrangedSubview(srcLabel)
        srcRow.addArrangedSubview(src)
        root.addArrangedSubview(srcRow)

        // Handoff strategy
        let stratRow = NSStackView()
        stratRow.orientation = .horizontal
        stratRow.spacing = 8
        let stratLabel = NSTextField(labelWithString: "交接方式：")
        let strat = NSPopUpButton()
        strat.addItems(withTitles: ["摘要接续：新建会话，摘要作首条消息", "续接原会话：不新建，唤醒原会话继续"])
        strat.toolTip = "摘要接续：Zed New From Summary 式，新建会话并把结构化摘要作为首条消息；续接原会话：不新建，直接唤醒原会话继续（靠工具自带压缩）。"
        strat.selectItem(at: (UserDefaults.standard.string(forKey: Prefs.handoffStrategy) ?? "summary") == "resume" ? 1 : 0)
        strategyPopup = strat
        stratRow.addArrangedSubview(stratLabel)
        stratRow.addArrangedSubview(strat)
        root.addArrangedSubview(stratRow)

        // Codex new-thread creation mode
        let viaRow = NSStackView()
        viaRow.orientation = .horizontal
        viaRow.spacing = 8
        let viaLabel = NSTextField(labelWithString: "Codex 新线程：")
        let via = NSPopUpButton()
        via.addItems(withTitles: ["Pass 直建并交给桌面端续跑", "旧会话转交（codex queue）"])
        via.toolTip = "Pass 直建：app-server 新建线程 + 队列唤醒，不经过旧会话模型；旧会话转交：codex queue 让旧线程新建 Thread。"
        via.selectItem(at: (UserDefaults.standard.string(forKey: Prefs.codexHandoffVia) ?? "appserver") == "queue" ? 1 : 0)
        codexViaPopup = via
        viaRow.addArrangedSubview(viaLabel)
        viaRow.addArrangedSubview(via)
        root.addArrangedSubview(viaRow)

        // Template
        let tplLabel = NSTextField(labelWithString: "交接消息模板（变量：{rem_pct} {window} {remaining} {pct} {used} {thread_id} {title} {project} {cwd}）：")
        tplLabel.font = NSFont.systemFont(ofSize: 11)
        tplLabel.lineBreakMode = .byTruncatingTail
        tplLabel.widthAnchor.constraint(equalToConstant: 580).isActive = true
        root.addArrangedSubview(tplLabel)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: 580).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 76).isActive = true
        let tv = NSTextView()
        tv.font = NSFont.systemFont(ofSize: 13)
        tv.isRichText = false
        tv.string = UserDefaults.standard.string(forKey: Prefs.messageTemplate) ?? Prefs.defaultTemplate
        tv.autoresizingMask = [.width]
        scroll.documentView = tv
        templateView = tv
        root.addArrangedSubview(scroll)

        // Checkboxes
        let auto = NSButton(checkboxWithTitle: "达到阈值后全自动交接（不弹窗确认）", target: nil, action: nil)
        auto.state = UserDefaults.standard.bool(forKey: Prefs.autoConfirm) ? .on : .off
        autoConfirmCheck = auto
        root.addArrangedSubview(auto)

        let archiveCheck = NSButton(checkboxWithTitle: "交接成功后自动归档旧会话（已停用）", target: nil, action: nil)
        archiveCheck.state = .off
        archiveCheck.isEnabled = false
        archiveCheck.toolTip = "该功能已停用并默认关闭；归档逻辑保留在代码中，需要时可重新启用。"
        autoArchiveCheck = archiveCheck
        root.addArrangedSubview(archiveCheck)

        let summary = NSButton(checkboxWithTitle: "交接时同时生成交接摘要文件（.omo/handoffs 或 ~/.codex/handoffs）", target: nil, action: nil)
        summary.state = UserDefaults.standard.bool(forKey: Prefs.generateSummary) ? .on : .off
        summaryCheck = summary
        root.addArrangedSubview(summary)

        let login = NSButton(checkboxWithTitle: "登录时自动启动", target: nil, action: nil)
        login.state = loginItemEnabled() ? .on : .off
        loginCheck = login
        root.addArrangedSubview(login)

        // Buttons
        let btnRow = NSStackView()
        btnRow.orientation = .horizontal
        btnRow.spacing = 10
        let saveBtn = NSButton(title: "保存", target: self, action: #selector(saveSettings))
        saveBtn.bezelStyle = .rounded
        saveBtn.keyEquivalent = "\r"
        let cancelBtn = NSButton(title: "取消", target: self, action: #selector(cancelSettings))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.keyEquivalent = "\u{1b}"
        let resetBtn = NSButton(title: "恢复默认", target: self, action: #selector(resetSettings))
        resetBtn.bezelStyle = .rounded
        btnRow.addArrangedSubview(resetBtn)
        btnRow.addArrangedSubview(NSView())
        btnRow.addArrangedSubview(cancelBtn)
        btnRow.addArrangedSubview(saveBtn)
        btnRow.widthAnchor.constraint(equalToConstant: 580).isActive = true
        root.addArrangedSubview(btnRow)

        fillThresholdField()
        root.layoutSubtreeIfNeeded()
        let fitH = root.fittingSize.height
        if fitH > 200 { w.setContentSize(NSSize(width: 620, height: ceil(fitH))) }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func fillThresholdField() {
        let idx = modePopup?.indexOfSelectedItem ?? 0
        if idx == 1 {
            thresholdField?.stringValue = String(UserDefaults.standard.integer(forKey: Prefs.remainingThreshold))
            thresholdUnit?.stringValue = "tokens（剩余 ≤ 阈值时触发）"
        } else if idx == 2 {
            thresholdField?.stringValue = formatTokenThreshold(UserDefaults.standard.integer(forKey: Prefs.totalTokensThreshold))
            thresholdUnit?.stringValue = "tokens（累计上下文 ≥ 阈值时触发，支持 9m / 900k）"
        } else {
            thresholdField?.stringValue = String(format: "%g", UserDefaults.standard.double(forKey: Prefs.remainingPctThreshold))
            thresholdUnit?.stringValue = "%（剩余窗口占比 ≤ 阈值时触发）"
        }
    }

    private func parseTokenCount(_ raw: String) -> Int? {
        var s = raw.trimmingCharacters(in: .whitespaces).lowercased()
            .replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "_", with: "")
        var mult = 1.0
        if s.hasSuffix("b") { mult = 1_000_000_000; s.removeLast() }
        else if s.hasSuffix("m") { mult = 1_000_000; s.removeLast() }
        else if s.hasSuffix("k") { mult = 1_000; s.removeLast() }
        guard let v = Double(s), v > 0 else { return nil }
        let n = Int(v * mult)
        return n > 0 ? n : nil
    }

    private func formatTokenThreshold(_ n: Int) -> String {
        if n >= 1_000_000 {
            let m = Double(n) / 1_000_000.0
            return m == floor(m) ? "\(Int(m))m" : String(format: "%gm", m)
        }
        if n >= 1000 && n % 1000 == 0 { return "\(n / 1000)k" }
        return "\(n)"
    }

    @objc private func settingsModeChanged() {
        fillThresholdField()
    }

    @objc private func saveSettings() {
        let modeIdx = modePopup?.indexOfSelectedItem ?? 0
        let raw = thresholdField?.stringValue.trimmingCharacters(in: .whitespaces) ?? ""
        let modeName: String
        if modeIdx == 1 {
            guard let v = Int(raw), v > 0 else { showError("请输入大于 0 的剩余 tokens 整数"); return }
            UserDefaults.standard.set(v, forKey: Prefs.remainingThreshold)
            modeName = "remainingTokens"
        } else if modeIdx == 2 {
            guard let v = parseTokenCount(raw), v > 0 else { showError("请输入大于 0 的累计 tokens，例如 9m 或 9000000"); return }
            UserDefaults.standard.set(v, forKey: Prefs.totalTokensThreshold)
            modeName = "totalTokens"
        } else {
            guard let v = Double(raw), v > 0, v <= 100 else { showError("请输入 0–100 之间的百分比"); return }
            UserDefaults.standard.set(v, forKey: Prefs.remainingPctThreshold)
            modeName = "remainingPct"
        }
        UserDefaults.standard.set(modeName, forKey: Prefs.triggerMode)
        UserDefaults.standard.set(displayPopup?.indexOfSelectedItem ?? 1, forKey: Prefs.displayMode)
        UserDefaults.standard.set((strategyPopup?.indexOfSelectedItem ?? 0) == 1 ? "resume" : "summary", forKey: Prefs.handoffStrategy)
        UserDefaults.standard.set((codexViaPopup?.indexOfSelectedItem ?? 0) == 1 ? "queue" : "appserver", forKey: Prefs.codexHandoffVia)
        let srcIdx = max(0, min(statusSourceValues.count - 1, statusSourcePopup?.indexOfSelectedItem ?? 0))
        UserDefaults.standard.set(statusSourceValues[srcIdx], forKey: Prefs.statusSource)
        let tpl = templateView?.string.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        UserDefaults.standard.set(tpl.isEmpty ? Prefs.defaultTemplate : tpl, forKey: Prefs.messageTemplate)
        UserDefaults.standard.set(summaryCheck?.state == .on, forKey: Prefs.generateSummary)
        UserDefaults.standard.set(autoConfirmCheck?.state == .on, forKey: Prefs.autoConfirm)
        UserDefaults.standard.set(false, forKey: Prefs.autoArchive)

        let wantLogin = loginCheck?.state == .on
        if wantLogin != loginItemEnabled() {
            do {
                if wantLogin {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                log("login item update failed: \(error)")
            }
        }
        refreshUI()
        log("settings saved mode=\(modeName) threshold=\(raw) display=\(displayPopup?.indexOfSelectedItem ?? 1) source=\(statusSourceValues[srcIdx]) auto=\(autoConfirmCheck?.state == .on) autoArchive=\(autoArchiveCheck?.state == .on)")
        settingsWindow?.close()
        settingsWindow = nil
    }

    @objc private func cancelSettings() {
        settingsWindow?.close()
        settingsWindow = nil
    }

    @objc private func resetSettings() {
        UserDefaults.standard.set("totalTokens", forKey: Prefs.triggerMode)
        UserDefaults.standard.set(12.0, forKey: Prefs.remainingPctThreshold)
        UserDefaults.standard.set(30000, forKey: Prefs.remainingThreshold)
        UserDefaults.standard.set(9_000_000, forKey: Prefs.totalTokensThreshold)
        UserDefaults.standard.set(1, forKey: Prefs.displayMode)
        UserDefaults.standard.set("auto", forKey: Prefs.statusSource)
        UserDefaults.standard.set("summary", forKey: Prefs.handoffStrategy)
        UserDefaults.standard.set("appserver", forKey: Prefs.codexHandoffVia)
        UserDefaults.standard.set(Prefs.defaultTemplate, forKey: Prefs.messageTemplate)
        UserDefaults.standard.set(true, forKey: Prefs.generateSummary)
        UserDefaults.standard.set(true, forKey: Prefs.autoConfirm)
        UserDefaults.standard.set(false, forKey: Prefs.autoArchive)
        modePopup?.selectItem(at: 2)
        displayPopup?.selectItem(at: 1)
        statusSourcePopup?.selectItem(at: 0)
        strategyPopup?.selectItem(at: 0)
        codexViaPopup?.selectItem(at: 0)
        templateView?.string = Prefs.defaultTemplate
        summaryCheck?.state = .on
        autoConfirmCheck?.state = .on
        autoArchiveCheck?.state = .off
        fillThresholdField()
    }

    private func loginItemEnabled() -> Bool {
        return SMAppService.mainApp.status == .enabled
    }

    private func showError(_ text: String) {
        let a = NSAlert()
        a.messageText = "设置无效"
        a.informativeText = text
        a.runModal()
    }

    // MARK: - Formatting & logging

    private func pctValue(_ t: ThreadState) -> Double {
        guard t.window > 0 else { return 0 }
        return Double(t.used) / Double(t.window)
    }

    private func remainingRatio(_ t: ThreadState) -> Double {
        guard t.window > 0 else { return 1 }
        return Double(max(0, t.window - t.used)) / Double(t.window)
    }

    private func fmt(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    private func fmtShort(_ n: Int) -> String {
        if n >= 1_000_000 {
            if n % 1_000_000 == 0 { return "\(n / 1_000_000)M" }
            return String(format: "%.1fM", Double(n) / 1_000_000)
        }
        if n >= 1000 { return String(format: "%.0fk", Double(n) / 1000) }
        return "\(n)"
    }

    private func shortModel(_ model: String) -> String {
        let lower = model.lowercased()
        if lower.isEmpty { return "Codex" }
        if lower.contains("deepseek") { return "DS" }
        if lower.contains("claude") { return "Claude" }
        if lower.contains("gemini") { return "Gemini" }
        if lower.contains("qwen") { return "Qwen" }
        if lower.contains("glm") { return "GLM" }
        if lower.contains("kimi") { return "Kimi" }
        var m = model
        if let slash = m.lastIndex(of: "/") { m = String(m[m.index(after: slash)...]) }
        if m.hasPrefix("gpt-") { m = String(m.dropFirst(4)) }
        if let dash = m.lastIndex(of: "-") { m = String(m[m.index(after: dash)...]) }
        if m.isEmpty { return "Codex" }
        return m.prefix(1).uppercased() + m.dropFirst()
    }

    private func timeString(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: d)
    }

    private func log(_ msg: String) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "[\(f.string(from: Date()))] \(msg)\n"
        if let data = line.data(using: .utf8) {
            if let fh = try? FileHandle(forWritingTo: logURL) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: logURL)
            }
        }
    }
}
