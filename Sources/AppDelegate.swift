import SwiftUI
import AppKit
import ServiceManagement
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    var monitor: RolloutMonitor { RolloutMonitor.shared }
    private var threads: [ThreadState] = []
    private var timer: Timer?
    private var isPrompting = false {
        didSet { if oldValue != isPrompting { scheduleDashboardRefresh() } }
    }
    let dashboard = DashboardWindow()
    private let insights = SessionInsights()
    private var dashboardRefreshPending = false
    var settingsWindow: NSWindow?
    private var lastHandoffNote: String = ""
    var fallbackMessage: String?
    @objc private func copyFallback() {
        guard let text = fallbackMessage else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        if pb.setString(text, forType: .string) {
            fallbackMessage = nil
            lastHandoffNote = "交接指令已复制，请到目标会话粘贴。"
        }
    }

    private var sessions = SessionList()
    private let coordinator = HandoffCoordinator()
    private var nextScan = Date.distantPast
    private var automaticSources = [String: (Date, UInt64)]()
    private var busyUntil = [String: Date]()
    private var deliveries = [String: PendingDelivery]() {
        didSet {
            scheduleDashboardRefresh()
            if let data = try? JSONEncoder().encode(deliveries) {
                UserDefaults.standard.set(data, forKey: "pendingDeliveries")
            }
        }
    }
    private var checking = Set<String>()
    private var nextCheck = Date.distantPast
    private let logLock = NSLock()
    private let daily = DailyUsage()
    private let overview = NSPopover()
    private var disabled = Set<String>()

    func applyProviderSettings() {
        disabled = Set(UserDefaults.standard.stringArray(forKey: "disabledProviders") ?? [])
        dashboard.model.disabled = Set(disabled.compactMap { ProviderKind(rawValue: $0)?.displayName })
        threads.removeAll { disabled.contains($0.provider.rawValue) }
        daily.stopMonitoring(disabled)
        monitor.setDisabled(disabled)
        scheduleDashboardRefresh()
    }
    private var archivedKeys: Set<String> = []

    private let logURL = Privacy.logURL

    func applicationDidFinishLaunching(_ notification: Notification) {
        Prefs.register()
        dashboard.model.onAction = { [weak self] action, key in self?.dashboardAction(action, key: key) }
        dashboard.shortcut.action = { [weak self] in self?.openDashboard() }
        if UserDefaults.standard.bool(forKey: "dashboardShortcut"), !dashboard.shortcut.enable() {
            UserDefaults.standard.set(false, forKey: "dashboardShortcut")
            dashboard.model.notice = dashboard.model.text("快捷键被占用，已关闭。", "Shortcut unavailable. Disabled.")
        }
        DispatchQueue.global(qos: .utility).async {
            Privacy.expire(in: Privacy.root.appendingPathComponent("handoffs"),
                           days: UserDefaults.standard.integer(forKey: Privacy.retention))
        }
        if let data = UserDefaults.standard.data(forKey: "pendingDeliveries"),
           let records = try? JSONDecoder().decode([String: PendingDelivery].self, from: data) {
            deliveries = records
        }
        archivedKeys = Set(UserDefaults.standard.stringArray(forKey: Prefs.archivedSessions) ?? [])
        monitor.onUpdate = { [weak self] snap in
            guard let self else { return }
            self.threads = self.sessions.update(snap).filter { !self.disabled.contains($0.provider.rawValue) }
            self.daily.observe(snap.filter { !self.disabled.contains($0.provider.rawValue) && !self.isArchived($0) })
            self.insights.observe(self.threads.filter { $0.provider.supportsAutoHandoff && !self.isArchived($0) })
            self.refreshUI()
        }
        applyProviderSettings()
        monitor.start()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(rescan),
            name: NSWorkspace.didWakeNotification, object: nil)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleNone
            button.title = ""
            button.toolTip = nil
            button.setAccessibilityLabel("Pass")
            button.target = self
            button.action = #selector(statusClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        refreshUI()
        monitor.reload()

        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer!, forMode: .common)
        requestNotificationAuth()
        let d = UserDefaults.standard
        log("app started prefs display=\(d.integer(forKey: Prefs.displayMode)) source=\(d.string(forKey: Prefs.statusSource) ?? "auto") archived=\(archivedKeys.count)")
        if CommandLine.arguments.contains("--dashboard") { openDashboard() }
        if CommandLine.arguments.contains("--settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.openSettings()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        dashboard.shortcut.disable()
        log("app terminated")
    }

    // MARK: - Notifications

    private func requestNotificationAuth() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, err in
            if let err = err { self.log("notification auth failed: \(err)") }
            else { self.log("notification auth granted=\(granted)") }
        }
    }

    private func notify(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { [weak self] err in
            if let err = err { self?.log("notify failed: \(err)") }
        }
    }

    @objc private func openDashboard() {
        guard NSApp.modalWindow == nil else { return }
        dashboard.show()
        reloadDashboard()
        monitor.reload()
    }

    @objc private func statusClicked() {
        let event = NSApp.currentEvent
        let options = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if overview.isShown {
            overview.performClose(nil)
            if !options { return }
        }
        if options { showOptions() } else { showOverview() }
    }

    @objc private func showOverview() {
        guard let button = statusItem.button, NSApp.modalWindow == nil else { return }
        reloadDashboard(force: true)
        overview.behavior = .transient
        overview.contentViewController = NSHostingController(rootView: QuickOverview(model: dashboard.model) { [weak self] id in
            guard let self else { return }
            self.overview.performClose(nil)
            self.openDashboard()
            DispatchQueue.main.async { self.dashboard.model.focusID = id }
        })
        overview.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        monitor.reload()
    }

    @objc private func toggleShortcut() {
        dashboard.toggleShortcut()
    }

    private func scheduleDashboardRefresh() {
        guard dashboard.visible || overview.isShown, !dashboardRefreshPending else { return }
        dashboardRefreshPending = true
        DispatchQueue.main.async { [weak self] in
            self?.dashboardRefreshPending = false
            self?.reloadDashboard()
        }
    }

    private func reloadDashboard(force: Bool = false) {
        guard force || dashboard.visible || overview.isShown else { return }
        let live = threads.filter { !$0.threadId.isEmpty && $0.provider != .zcode && !isArchived($0) }
        let sources: [(ProviderKind, URL?)] = [(.codex, monitor.sessionsDir), (.claude, monitor.claudeProjectsDir),
            (.workbuddy, monitor.workbuddyProjectsDir), (.antigravity, monitor.antigravityDB)]
        dashboard.model.missingSources = Set(sources.compactMap { provider, url in
            guard !disabled.contains(provider.rawValue), let url else { return nil }
            return FileManager.default.isReadableFile(atPath: url.path) ? nil : provider.displayName
        })
        dashboard.model.days = daily.totals()
        dashboard.model.reload(live, insights: insights, coordinator: coordinator, deliveries: deliveries,
                               locked: isPrompting, title: displayName(for:), project: projectPath)
    }

    private func dashboardAction(_ action: DashboardAction, key: String) {
        let model = dashboard.model
        defer { scheduleDashboardRefresh() }
        switch action {
        case .moreOptions: showOptions()
        case .chooseSource: showOptions(sourceOnly: true)
        case .language:
            model.english.toggle()
            model.notice = ""
            UserDefaults.standard.set(model.english, forKey: "dashboardEnglish")
            dashboard.updateTitle()
        case .shortcut: toggleShortcut()
        case .refresh: monitor.reload()
        case .settings: openSettings()
        case .update: dashboard.checkUpdate()
        case .clearHistory: clearHistory()
        default:
            guard let t = threads.first(where: { sessionKey($0) == key }), !isArchived(t), t.provider != .zcode else {
                model.notice = model.text("会话已不可用，请刷新。", "Session unavailable. Refresh and try again.")
                return
            }
            switch action {
            case .toggleStatusSession:
                guard t.provider.supportsAutoHandoff else { return }
                let choice = StatusSelection.source(for: key)
                setRingSource(ringSource == choice ? "auto" : choice)
            case .favorite: insights.toggleFavorite(key)
            case .pin: insights.togglePin(key)
            case .ignore:
                if coordinator.reminder(key) == .ignore { coordinator.clear(key) }
                else { coordinator.postpone(key, session: t, choice: .ignore) }
            case .reviewDelivery(let id):
                guard !t.triggering, let pending = deliveries.pending(for: key, file: t.filePath),
                      pending.id == id, pending.phase == .uncertain || pending.phase == .failed,
                      let source = deliveries.first(where: { $0.value.id == id })?.key else { return }
                confirmClearDelivery(source)
            case .immediate, .resume:
                guard !isPrompting, !t.triggering, deliveries.pending(for: key, file: t.filePath) == nil, NSApp.modalWindow == nil else {
                    model.notice = model.text("正在处理交接，请稍后再试。", "A handoff is pending.")
                    return
                }
                model.notice = ""
                requestHandoff(t, source: action == .immediate ? .immediate : .resume)
            default: break
            }
        }
    }

    // MARK: - Menu

    private func showOptions(sourceOnly: Bool = false) {
        guard let button = statusItem.button else { return }
        overview.performClose(nil)
        let menu = sourceOnly ? ringMenu() : NSMenu()
        menu.autoenablesItems = false
        if !sourceOnly { populateOptions(menu) }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY + 3 : button.bounds.minY - 3), in: button)
    }

    private func populateOptions(_ menu: NSMenu) {
        monitor.reload()
        menu.removeAllItems()
        let text = dashboard.model.text
        @discardableResult
        func item(_ title: String, _ symbol: String, _ action: Selector? = nil,
                  key: String = "", in parent: NSMenu) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            entry.target = self
            parent.addItem(entry)
            return entry
        }
        item(text("会话中心", "Session Center"), "rectangle.split.2x1", #selector(openDashboard), in: menu)
        item(text("进度环来源", "Progress Ring"), "circle.dotted", in: menu).submenu = ringMenu()
        let sessions = NSMenu()
        sessions.autoenablesItems = false
        let live = threads.filter { ($0.window > 0 || $0.used > 0 || $0.provider == .antigravity) && !isArchived($0) }
        let mode = UserDefaults.standard.integer(forKey: Prefs.displayMode)
        if !live.isEmpty {
            // Level 1: one entry per tool; level 2: its sessions; level 3: session details / actions.
            for provider in [ProviderKind.codex, .claude, .workbuddy, .antigravity, .zcode] {
                let list = live.filter { $0.provider == provider }
                if list.isEmpty { continue }
                let pending = list.filter { !$0.handoffDone && !$0.createdThread }
                let rep = pending.first ?? list.first!
                let toolItem = NSMenuItem(title: "\(provider.displayName) · \(compactStatus(for: rep, mode: mode))（\(list.count)）", action: nil, keyEquivalent: "")
                toolItem.image = menuIcon(provider.displayName)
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
                    addInfo("\(label)（\(g.items.count)）", to: toolSub, color: .secondaryLabelColor, weight: .semibold, size: 12)
                    for cur in g.items {
                        let it = sessionMenuItem(for: cur)
                        it.indentationLevel = 1
                        toolSub.addItem(it)
                    }
                }
                toolItem.submenu = toolSub
                sessions.addItem(toolItem)
            }
        }

        let archivedList = threads.filter { ($0.window > 0 || $0.used > 0 || $0.provider == .antigravity) && isArchived($0) }
            .sorted { $0.lastActivity > $1.lastActivity }
        if !archivedKeys.isEmpty {
            let archItem = NSMenuItem(title: "已归档（\(archivedKeys.count)）", action: nil, keyEquivalent: "")
            let archSub = NSMenu()
            archSub.autoenablesItems = false
            for cur in archivedList {
                archSub.addItem(sessionMenuItem(for: cur, archivedView: true))
            }
            for key in archivedKeys.subtracting(archivedList.map(sessionKey)).sorted() {
                let item = NSMenuItem(title: "在 Pass 中取消归档 · \(key)", action: #selector(unarchiveSessionAction(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = key
                archSub.addItem(item)
            }
            archItem.submenu = archSub
            sessions.addItem(archItem)
        }

        if !sessions.items.isEmpty {
            item(text("浏览会话", "Browse Sessions"), "folder", in: menu).submenu = sessions
        }
        let paused = UserDefaults.standard.bool(forKey: Prefs.paused)
        item(paused ? text("恢复自动交接", "Resume Auto Handoff") : text("暂停自动交接", "Pause Auto Handoff"),
             paused ? "play" : "pause", #selector(togglePause), in: menu)
        let tools = NSMenu()
        tools.autoenablesItems = false
        item(text("交接与工具", "Handoff & Tools"), "slider.horizontal.3", in: menu).submenu = tools
        item(text("分平台触发规则…", "Platform Rules…"), "switch.2", #selector(editRules), in: tools)
        let history = item(text("交接历史", "Handoff History"), "clock.arrow.circlepath", in: tools)
        let list = NSMenu()
        for entry in coordinator.history {
            list.addItem(NSMenuItem(title: entry, action: nil, keyEquivalent: ""))
        }
        let clearHistory = NSMenuItem(title: "清空本机历史", action: #selector(clearHistory), keyEquivalent: "")
        clearHistory.target = self
        list.addItem(clearHistory)
        history.submenu = list
        for key in deliveries.keys.sorted() {
            let clear = NSMenuItem(title: "\(deliveries[key]?.phase.label ?? "待确认") · \(key.prefix(16))… · 解除防重复发送", action: #selector(clearDelivery(_:)), keyEquivalent: "")
            clear.target = self
            clear.representedObject = key
            tools.addItem(clear)
        }
        if fallbackMessage != nil {
            let copy = NSMenuItem(title: "复制上次未发送的交接指令", action: #selector(copyFallback), keyEquivalent: "")
            copy.target = self
            tools.addItem(copy)
        }
        if !lastHandoffNote.isEmpty {
            addInfo(lastHandoffNote, to: tools, color: .secondaryLabelColor, size: 12)
        }
        let shortcut = item(text("全局快捷键  ⌃⌥⌘P", "Global Shortcut  ⌃⌥⌘P"),
                            "keyboard", #selector(toggleShortcut), in: tools)
        shortcut.state = dashboard.shortcut.enabled ? .on : .off
        item(text("重新扫描", "Rescan"), "arrow.clockwise", #selector(rescan), in: tools)
        item(text("打开日志", "Open Log"), "doc.text", #selector(openLog), in: tools)
        menu.addItem(.separator())
        item(text("设置…", "Settings…"), "gearshape", #selector(openSettings), key: ",", in: menu)
        item(text("退出 Pass", "Quit Pass"), "power", #selector(quit), key: "q", in: menu)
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
        menu.addItem(item)
        return item
    }

    private func menuIcon(_ name: String) -> NSImage? {
        let icon = ProviderIcon.image(for: name).copy() as? NSImage
        icon?.size = NSSize(width: 17, height: 17)
        return icon
    }

    private func sessionMenuItem(for cur: ThreadState, archivedView: Bool = false) -> NSMenuItem {
        let stored = cur.provider == .antigravity ? cur.customTitle : monitor.title(for: cur.threadId)
        let title = stored.isEmpty ? cur.customTitle : stored
        let name = title.isEmpty ? "会话 \(cur.threadId.prefix(8))" : title
        let doneSuffix = archivedView ? "" : ((cur.handoffDone || cur.createdThread) ? "（已交接）" : "")
        let item = NSMenuItem(title: name + doneSuffix, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false

        addInfo(name, to: sub, weight: .semibold)

        let projPath = projectPath(cur)
        addInfo("项目 \(projPath.isEmpty ? "未知" : projPath)", to: sub, color: .secondaryLabelColor)

        if cur.provider == .antigravity && !archivedView {
            addInfo("仅会话信息 · 用量不可用", to: sub, color: .secondaryLabelColor)
            let copy = NSMenuItem(title: "复制交接指令", action: #selector(handoffSession(_:)), keyEquivalent: "")
            copy.target = self
            copy.representedObject = sessionKey(cur)
            sub.addItem(copy)
            item.submenu = sub
            return item
        }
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
        if archivedView {
            let restore = NSMenuItem(title: "在 Pass 中取消归档", action: #selector(unarchiveSessionAction(_:)), keyEquivalent: "")
            restore.target = self
            restore.representedObject = sessionKey(cur)
            sub.addItem(restore)
            item.submenu = sub
            return item
        }
        let reminder = coordinator.reminder(sessionKey(cur))
        let mute = NSMenuItem(title: reminder == nil ? "忽略此会话的自动提醒" : "恢复自动提醒（\(reminder!.title)）",
                              action: #selector(toggleReminder(_:)), keyEquivalent: "")
        mute.representedObject = sessionKey(cur)
        mute.target = self
        sub.addItem(mute)
        let pending = deliveries.pending(for: sessionKey(cur), file: cur.filePath) != nil
        let actionItem = NSMenuItem(title: pending ? "等待投递回执…" : cur.triggering ? "正在交接…" : "立即交接此会话", action: #selector(handoffSession(_:)), keyEquivalent: "")
        actionItem.target = self
        actionItem.isEnabled = !cur.triggering && !pending
        actionItem.representedObject = "\(cur.provider.rawValue):\(cur.threadId)"
        sub.addItem(actionItem)

        let resumeItem = NSMenuItem(title: "续接原会话（保留上下文）", action: #selector(resumeSessionAction(_:)), keyEquivalent: "")
        resumeItem.target = self
        resumeItem.isEnabled = !cur.triggering && !pending
        resumeItem.representedObject = "\(cur.provider.rawValue):\(cur.threadId)"
        sub.addItem(resumeItem)

        item.submenu = sub
        return item
    }

    func refreshUI() {
        scheduleDashboardRefresh()
        guard let button = statusItem?.button else { return }
        let source = ringSource
        let selected = StatusSelection.session(
            threads.filter { !isArchived($0) },
            source: source
        )
        let paused = UserDefaults.standard.bool(forKey: Prefs.paused)
        let provider = selected?.provider.displayName
        let used = selected?.used ?? 0
        let window = selected?.window ?? 0
        button.image = StatusRing.image(provider: provider, used: used, window: window, paused: paused)
        let model = dashboard.model
        let selectedID = selected.map(sessionKey)
        let pinned = source.hasPrefix("session:")
        let fixedID = pinned ? selectedID : nil
        if model.ringSessionID != selectedID { model.ringSessionID = selectedID }
        if model.statusSessionID != fixedID { model.statusSessionID = fixedID }
        if model.ringPinned != pinned { model.ringPinned = pinned }
        var value = provider ?? model.text("暂无会话", "No sessions")
        if window > 0 && used >= 0 {
            value += model.text("，已用 ", ", used ") + (Double(used) / Double(window)).formatted(.percent)
        } else if provider != nil {
            value += model.text("，用量未知", ", usage unavailable")
        }
        if paused { value += model.text("，自动交接已暂停", ", automatic handoff paused") }
        button.setAccessibilityValue(value)
    }

    private func compactStatus(for t: ThreadState, mode: Int) -> String {
        if t.provider == .antigravity { return "仅会话信息" }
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

    func projectPath(_ t: ThreadState) -> String {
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

    private func shortProvider(_ p: ProviderKind) -> String {
        switch p {
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .workbuddy: return "WB"
        case .antigravity: return "Antigravity"
        case .zcode: return "ZCode"
        }
    }

    // MARK: - Trigger engine

    @objc private func clearHistory() {
        let alert = NSAlert()
        alert.messageText = dashboard.model.text("清空交接历史、趋势、每日统计与接续关系？", "Clear handoff history, trends, daily totals and session links?")
        alert.informativeText = dashboard.model.text("保留收藏、置顶和待投递记录。", "Favorites, pins and pending deliveries will be kept.")
        alert.addButton(withTitle: dashboard.model.text("取消", "Cancel"))
        alert.addButton(withTitle: dashboard.model.text("清空", "Clear"))
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        coordinator.clearHistory()
        insights.clearHistory()
        daily.clearHistory()
        scheduleDashboardRefresh()
    }
    @MainActor @objc private func editRules() {
        guard !isPrompting else { return }
        isPrompting = true
        defer { isPrompting = false }
        TriggerRules.edit()
    }
    @objc private func toggleReminder(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String,
              let t = threads.first(where: { sessionKey($0) == key }) else { return }
        defer { scheduleDashboardRefresh() }
        if coordinator.reminder(key) == nil {
            coordinator.postpone(key, session: t, choice: .ignore)
        } else {
            coordinator.clear(key)
        }
    }

    private func tick() {
        if nextScan <= Date() {
            nextScan = Date().addingTimeInterval(30)
            monitor.reload()
        }
        checkDeliveries()
        automaticSources = automaticSources.filter { key, _ in threads.contains { $0.triggering && sessionKey($0) == key } }
        guard !UserDefaults.standard.bool(forKey: Prefs.paused) else { return }
        guard !isPrompting, NSApp.modalWindow == nil else { return }
        let now = Date()
        for t in threads {
            guard t.provider.supportsAutoHandoff else { continue }
            guard !isArchived(t), deliveries.pending(for: sessionKey(t), file: t.filePath) == nil,
                  (busyUntil[sessionKey(t)] ?? .distantPast) <= now else { continue }
            guard !t.handoffDone, !t.createdThread, !t.triggering else { continue }
            // Apply a cooldown to new handoff sessions.
            let title = monitor.title(for: t.threadId)
            let handoffOrigin = title.hasPrefix("Pass 交接") || title.hasPrefix("续 · ") || (t.users.first.map { $0.hasPrefix("【续接") || $0.contains("自动交接") || $0.contains("摘要接续") || $0.hasPrefix("继续当前工作：上一轮上下文即将用尽") } ?? false)
            if handoffOrigin {
                // Skip a session Pass itself just created for a handoff (prevents handoff chains),
                // but only during a short cooldown so the new thread can still be handed off again later.
                let created = (try? FileManager.default.attributesOfItem(atPath: t.filePath))?[.creationDate] as? Date
                if let c = created, now.timeIntervalSince(c) < 120 { continue }
            }
            guard coordinator.canPrompt(sessionKey(t), session: t, now: now) else { continue }
            guard thresholdReached(t) else { continue }
            guard !monitor.isSubagentActive(parentId: t.threadId) else { continue }
            requestHandoff(t, source: .threshold)
            break
        }
    }

    private func thresholdReached(_ t: ThreadState) -> Bool { TriggerRules.matches(t) }

    /// Extra guard: the rollout file is still being written, Codex Desktop records an active turn,
    /// or there are queued messages waiting to be delivered — treat the session as busy and defer.
    private func isThreadBusy(_ t: ThreadState, now: Date) -> Bool {
        guard let m = (try? FileManager.default.attributesOfItem(atPath: t.filePath))?[.modificationDate] as? Date,
              now.timeIntervalSince(m) >= 4 else { return true }
        guard t.provider == .codex else { return false }
        let safe = t.threadId.filter { $0.isHexDigit || $0 == "-" }
        guard !safe.isEmpty, safe == t.threadId else { return true }
        let catalogDB = monitor.codexHome.appendingPathComponent("sqlite/codex.db").path
        if FileManager.default.fileExists(atPath: catalogDB) {
            let nowMs = Int(now.timeIntervalSince1970 * 1000)
            let sql = "SELECT COUNT(*) FROM active_chat_turns WHERE thread_id='\(safe)' AND observed_at_ms > \(nowMs - 45000);"
            let res = runProcess("/usr/bin/sqlite3", ["-readonly", "-cmd", ".timeout 1500", catalogDB, sql], timeout: 3)
            guard res.status == 0, let n = Int(res.out.trimmingCharacters(in: .whitespacesAndNewlines)) else { return true }
            if n > 0 {
                log("thread \(t.threadId): desktop reports active turn, deferring handoff")
                return true
            }
        }
        let queueDB = monitor.codexHome.appendingPathComponent("queue_1.sqlite").path
        if FileManager.default.fileExists(atPath: queueDB) {
            let res = runProcess("/usr/bin/sqlite3", ["-readonly", "-cmd", ".timeout 1500", queueDB, "SELECT COUNT(*) FROM queued_items WHERE thread_id='\(safe)';"], timeout: 3)
            guard res.status == 0, let n = Int(res.out.trimmingCharacters(in: .whitespacesAndNewlines)) else { return true }
            if n > 0 {
                log("thread \(t.threadId): queued message pending, deferring handoff")
                return true
            }
        }
        return false
    }

    private func bumpSnooze(_ t: ThreadState) {
        let key = sessionKey(t)
        if coordinator.reminder(key) != .ignore { coordinator.postpone(key, session: t, choice: .nextTurn) }
    }

    private func requestHandoff(_ t: ThreadState, source: HandoffRequest) {
        guard !isPrompting, !t.triggering, deliveries.pending(for: sessionKey(t), file: t.filePath) == nil else { return }
        if t.provider == .antigravity {
            guard source == .immediate, !isArchived(t) else { return }
            let message = AntigravityProvider.handoff(t, share: UserDefaults.standard.bool(forKey: Privacy.history))
            let board = NSPasteboard.general
            board.clearContents()
            let copied = board.setString(message, forType: .string)
            if copied { coordinator.record(sessionKey(t), "已复制，等待手动发送") }
            let model = dashboard.model
            model.notice = copied ? model.text("已复制，请在 Antigravity 新会话粘贴发送。", "Copied. Paste into a new Antigravity chat.")
                : model.text("复制失败，请重试。", "Copy failed. Please retry.")
            lastHandoffNote = model.notice
            scheduleDashboardRefresh()
            return
        }
        isPrompting = true
        let before = fileStat(t.filePath)
        let resume = source == .resume || UserDefaults.standard.string(forKey: Prefs.handoffStrategy) == "resume"
        DispatchQueue.global(qos: .userInitiated).async {
            let busy = source == .threshold && (!t.isCurrent() || self.isThreadBusy(t, now: Date()))
            let draft = busy ? nil : self.makeDraft(t, resume: resume)
            DispatchQueue.main.async {
                self.isPrompting = false
                guard let draft, let current = self.currentCandidate(t),
                      source != .threshold || (t.isCurrent() && current.isCurrent()),
                      before == self.fileStat(current.filePath),
                      source != .threshold || (!UserDefaults.standard.bool(forKey: Prefs.paused)
                        && self.thresholdReached(current)
                        && self.coordinator.canPrompt(self.sessionKey(current), session: current)) else {
                    self.busyUntil[self.sessionKey(t)] = Date().addingTimeInterval(10)
                    self.lastHandoffNote = "会话状态已变化，未发送。"
                    return
                }
                self.executeRequest(current, source: source, prepared: draft, before: before)
            }
        }
    }

    private func currentCandidate(_ t: ThreadState) -> ThreadState? {
        guard let current = threads.first(where: { sessionKey($0) == sessionKey(t) }),
              current.filePath == t.filePath, current.lastActivity == t.lastActivity,
              current.parsedVersion == t.parsedVersion, deliveries.pending(for: sessionKey(t), file: t.filePath) == nil,
              !current.triggering, !isArchived(current) else { return nil }
        return current
    }

    private func executeRequest(_ t: ThreadState, source: HandoffRequest, prepared: HandoffDraft, before: (Date, UInt64)) {
        var reminder = Reminder.growth
        var draft = prepared
        isPrompting = true
        let approved = source.approved {
            HandoffDialog.present(t, title: displayName(for: t), source: source, draft: &draft, reminder: &reminder)
        }
        let confirmed = draft
        isPrompting = false
        guard approved else {
            if source == .threshold {
                let key = sessionKey(t)
                let latest = threads.first(where: { sessionKey($0) == key }) ?? t
                coordinator.postpone(key, session: latest, choice: reminder)
            }
            return
        }
        guard let current = currentCandidate(t) else { return }
        if source == .threshold {
            guard !UserDefaults.standard.bool(forKey: Prefs.paused),
                  current.lastEvent == "task_complete", !current.handoffDone, !current.createdThread,
                  thresholdReached(current), !monitor.isSubagentActive(parentId: current.threadId),
                  current.isCurrent(), before.0 != .distantPast, before == fileStat(current.filePath) else { return }
            isPrompting = true
            DispatchQueue.global(qos: .utility).async {
                let busy = self.isThreadBusy(current, now: Date())
                DispatchQueue.main.async {
                    defer { self.isPrompting = false }
                    guard !busy, let latest = self.currentCandidate(current),
                          !UserDefaults.standard.bool(forKey: Prefs.paused),
                          latest.lastEvent == "task_complete", !latest.handoffDone, !latest.createdThread,
                          !self.monitor.isSubagentActive(parentId: latest.threadId),
                          self.thresholdReached(latest), latest.isCurrent(), self.fileStat(latest.filePath) == before else {
                        self.busyUntil[self.sessionKey(current)] = Date().addingTimeInterval(10)
                        return
                    }
                    self.performHandoff(for: latest, confirmedSource: before, draft: confirmed)
                }
            }
            return
        }
        performHandoff(for: current, confirmedSource: nil, draft: confirmed)
    }

    @objc private func unarchiveSessionAction(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        archivedKeys.remove(key)
        saveArchived()
        refreshUI()
    }

    @objc private func handoffSession(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let t = threads.first(where: { "\($0.provider.rawValue):\($0.threadId)" == key }) else { return }
        guard !t.triggering else { return }
        requestHandoff(t, source: .immediate)
    }

    @objc private func resumeSessionAction(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let t = threads.first(where: { "\($0.provider.rawValue):\($0.threadId)" == key }) else { return }
        guard !t.triggering else { return }
        requestHandoff(t, source: .resume)
    }

    // MARK: - Handoff orchestration

    private func performHandoff(for t: ThreadState, confirmedSource: (Date, UInt64)?, draft: HandoffDraft) {
        guard !t.triggering else { return }
        t.triggering = true
        automaticSources[sessionKey(t)] = confirmedSource
        coordinator.record(sessionKey(t), confirmedSource == nil ? "手动交接" : "已确认交接")
        log("handoff start")
        DispatchQueue.global(qos: .userInitiated).async {
            if draft.resume {
                self.performResumeHandoff(t, msg: draft.message)
                return
            }
            if let file = draft.file {
                do { try Privacy.write(draft.message, to: file) }
                catch {
                    self.log("write summary failed")
                    DispatchQueue.main.async {
                        self.coordinator.record(self.sessionKey(t), "摘要未保存")
                        self.lastHandoffNote = "摘要文件未保存，请检查目录权限。"
                        self.notify(title: "Pass · 摘要未保存", body: "交接仍按预览内容发送。")
                    }
                }
            }
            switch t.provider {
            case .codex: self.performCodexHandoff(t, filePath: t.filePath, message: draft.message, direct: draft.direct)
            case .claude: self.performClaudeHandoff(t, message: draft.message)
            case .workbuddy: self.performWorkBuddyHandoff(t, message: draft.message)
            case .antigravity, .zcode: self.finishClipboardFallback(t, message: draft.message, reason: "ZCode 暂不支持自动交接")
            }
        }
    }

    private func resumeMessage(for t: ThreadState) -> String {
        "继续当前工作：上一轮上下文即将用尽，请先简要梳理已完成内容与剩余步骤（必要时自行压缩/整理上下文），然后接着做未完成的部分，不要重复已完成的工作。"
    }

    private func performResumeHandoff(_ t: ThreadState, msg: String) {
        switch t.provider {
        case .codex:
            performCodexResume(t, message: msg)
        case .claude:
            performClaudeResume(t, message: msg)
        case .workbuddy:
            performWorkBuddyResume(t, message: msg)
        case .antigravity, .zcode:
            finishClipboardFallback(t, message: msg, reason: "ZCode 暂不支持自动续接")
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
        if t.provider == .antigravity { return t.customTitle.isEmpty ? "Antigravity" : cleanDisplayLine(t.customTitle, max: 48) }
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

    func newThreadName(for t: ThreadState) -> String {
        "Pass 交接 · " + HandoffCoordinator.token(t.threadId).prefix(6)
    }

    private func makeDraft(_ t: ThreadState, resume: Bool) -> HandoffDraft {
        if resume { return HandoffDraft(message: resumeMessage(for: t), resume: true) }
        let forceNewThread = t.provider == .codex && UserDefaults.standard.string(forKey: Prefs.codexHandoffVia) == "appserver"
        let remaining = max(0, t.window - t.used)
        let remPct = t.window > 0 ? Double(remaining) / Double(t.window) * 100 : 0
        let share = UserDefaults.standard.bool(forKey: Privacy.history)
        let title = share ? monitor.title(for: t.threadId) : ""
        let oldName = share ? displayName(for: t) : "Pass"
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
        let brief = HandoffDraft.summary(t, share: share) { gitSnapshot(cwd: proj) }
        if t.provider != .codex || forceNewThread {
            if msg.contains("codex-handoff") || msg.contains("新建一个任务/Thread") {
                msg = "【续接「\(oldName)」】上一会话上下文剩余仅 \(String(format: "%.0f", remPct))%（窗口 \(t.window) tokens，剩余 \(remaining)）。下面是上一会话的交接摘要，已作为你继续工作的起点：请直接接着未完成的部分继续，不要重复已完成的工作。"
            }
            if !proj.isEmpty {
                msg += "\n工作目录：\(proj)（请在该项目中继续）"
            }
            msg += "\n\n" + brief
        } else {
            msg += "\n\n附：上一会话交接摘要（新 Thread 请以此为起点继续，无需重复已完成的工作）：\n" + brief
        }
        let file = share && UserDefaults.standard.bool(forKey: Prefs.generateSummary)
            ? HandoffDraft.destination(cwd: proj, project: UserDefaults.standard.bool(forKey: Privacy.project)) : nil
        return HandoffDraft(message: msg, file: file, direct: forceNewThread)
    }

    // MARK: Handoff completion

    func finishPending(_ t: ThreadState, note: String) {
        DispatchQueue.main.async {
            t.triggering = false
            self.bumpSnooze(t)
            self.coordinator.record(self.sessionKey(t), "等待手动发送")
            self.lastHandoffNote = note
            self.notify(title: "Pass · 待确认", body: note)
            self.refreshUI()
        }
    }

    func finishHandoffSuccess(_ t: ThreadState, note: String) {
        DispatchQueue.main.async {
            self.coordinator.record(self.sessionKey(t), "任务已启动")
            t.triggeredAt = Date()
            t.snoozeUntilPct = 2.0
            t.handoffDone = true
            t.triggering = false
            self.lastHandoffNote = note
            self.log("handoff success provider=\(t.provider.rawValue) id=\(t.threadId): \(note)")
            self.notify(title: "Pass · \(t.provider.displayName) 任务已启动", body: "已收到启动回执，请在客户端查看进度。")
            self.refreshUI()
        }
    }

    func finishClipboardFallback(_ t: ThreadState, message: String, reason: String) {
        DispatchQueue.main.async {
            self.coordinator.record(self.sessionKey(t), "未发送，可手动复制")
            self.fallbackMessage = message
            t.triggering = false
            self.bumpSnooze(t)
            let note = "\(reason)。可在菜单中手动复制交接指令。"
            self.lastHandoffNote = note
            self.log("handoff fallback provider=\(t.provider.rawValue) id=\(t.threadId): \(reason)")
            self.notify(title: "Pass · \(t.provider.displayName) 交接未发送", body: "请从菜单查看详情。")
            self.refreshUI()
        }
    }

    private func postpone(_ t: ThreadState, reason: String) {
        bumpSnooze(t)
        coordinator.record(sessionKey(t), "未启动")
        t.triggering = false
        lastHandoffNote = reason
        log("handoff postponed provider=\(t.provider.rawValue) id=\(t.threadId): \(reason)")
        notify(title: "Pass · \(t.provider.displayName) 交接稍后重试", body: reason)
        refreshUI()
    }

    // MARK: - Process helpers

    func runProcess(_ path: String, _ args: [String], cwd: String? = nil, timeout: TimeInterval = 30) -> (status: Int32, out: String, err: String) {
        ProcessRunner.run(path, args, cwd: cwd, timeout: timeout)
    }

    private func fileStat(_ path: String) -> (Date, UInt64) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return (Date.distantPast, 0)
        }
        let m = attrs[.modificationDate] as? Date ?? .distantPast
        let s = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return (m, s)
    }

    // Called on a worker after slow preparation (Git snapshot or thread creation).
    func maySend(_ t: ThreadState) -> Bool {
        guard let original = DispatchQueue.main.sync(execute: { automaticSources[sessionKey(t)] }) else { return true }
        guard !isThreadBusy(t, now: Date()), !monitor.isSubagentActive(parentId: t.threadId),
              !UserDefaults.standard.bool(forKey: Prefs.paused), original.0 != .distantPast,
              t.isCurrent(), fileStat(t.filePath) == original else {
            DispatchQueue.main.async {
                t.triggering = false
                self.coordinator.record(self.sessionKey(t), "源会话变化，取消发送")
                self.lastHandoffNote = "源会话状态已变化，本次交接已取消。"
                self.notify(title: "Pass · 交接已取消", body: self.lastHandoffNote)
            }
            return false
        }
        return true
    }

    func enqueue(_ t: ThreadState, codex: String, target: String, file: String, message: String) {
        guard var entry = try? PendingDelivery.prepare(file: file, message: message) else {
            finishPending(t, note: "无法读取目标日志，未发送交接指令。")
            return
        }
        guard maySend(t) else { return }
        let key = sessionKey(t)
        if target != t.threadId { entry.destinationToken = HandoffCoordinator.token("codex:" + target) }
        // Record the attempt before invoking the CLI, including across app restarts.
        let reserved = DispatchQueue.main.sync {
            let destination = "codex:" + target
            guard deliveries.pending(for: key, file: t.filePath) == nil,
                  deliveries.pending(for: destination, file: file) == nil,
                  !threads.contains(where: { sessionKey($0) == destination && destination != key && $0.triggering })
            else { return false }
            deliveries[key] = entry
            return true
        }
        guard reserved else {
            finishPending(t, note: "目标会话已有交接，已阻止重复发送。")
            return
        }
        let result = runProcess(codex, ["queue", "--thread", target, "--message", message], cwd: projectPath(t), timeout: 25)
        log("codex queue rc=\(result.status) target=\(target)")
        if result.status == 0 {
            if target != t.threadId {
                _ = runProcess("/usr/bin/open", ["codex://threads/wake/\(target)"], timeout: 8)
            }
            _ = runProcess("/usr/bin/open", ["codex://threads/\(target)"], timeout: 8)
        }
        DispatchQueue.main.async {
            t.triggering = false
            if result.status == -1 {
                self.deliveries.removeValue(forKey: key)
                self.postpone(t, reason: "Codex 入队失败，请检查客户端后重试。")
                return
            }
            self.coordinator.record(key, DeliveryPhase.waiting.label)
            self.lastHandoffNote = "正在等待 Codex 收到交接指令，已阻止重复发送。"
            self.nextCheck = .distantPast
            self.checkDeliveries()
        }
    }

    private func checkDeliveries() {
        guard !disabled.contains("codex"), !deliveries.isEmpty, nextCheck <= Date() else { return }
        nextCheck = Date().addingTimeInterval(5)
        for (key, entry) in deliveries {
            guard entry.phase != .failed, !threads.contains(where: { sessionKey($0) == key && $0.triggering }),
                  checking.insert(key).inserted else { continue }
            DispatchQueue.global(qos: .utility).async {
                var updated = entry
                let phase = updated.poll()
                let result = updated
                DispatchQueue.main.async {
                    self.checking.remove(key)
                    guard !self.disabled.contains("codex"), self.deliveries[key]?.id == entry.id else { return }
                    if phase == .started {
                        self.sessions.markStarted(key)
                        if let token = entry.destinationToken {
                            self.insights.linkConfirmed(from: key, destinationToken: token)
                        }
                        self.deliveries.removeValue(forKey: key)
                        guard let current = self.threads.first(where: { self.sessionKey($0) == key }) else {
                            self.coordinator.record(key, phase.label)
                            self.lastHandoffNote = "Codex 任务已启动。"
                            self.notify(title: "Pass · 任务已启动", body: self.lastHandoffNote)
                            return
                        }
                        current.triggering = true
                        self.finishHandoffSuccess(current, note: "Codex 已启动接续任务。")
                    } else if result != entry {
                        self.deliveries[key] = result
                        if entry.phase != phase {
                            self.coordinator.record(key, phase.label)
                            self.lastHandoffNote = phase.label
                            if phase == .uncertain || phase == .failed {
                                self.notify(title: "Pass · 请核对 Codex", body: phase.label)
                            }
                        }
                    }
                }
            }
        }
    }

    @objc private func clearDelivery(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        confirmClearDelivery(key)
    }

    private func confirmClearDelivery(_ key: String) {
        guard let entry = deliveries[key], NSApp.modalWindow == nil,
              !threads.contains(where: { sessionKey($0) == key && $0.triggering }),
              !isPrompting else { return }
        isPrompting = true
        defer { isPrompting = false }
        let alert = NSAlert()
        let model = dashboard.model
        alert.messageText = model.text("确认解除防重复发送？", "Remove duplicate protection?")
        alert.informativeText = model.text(
            "请先在 Codex 检查交接是否已执行或仍在排队。原消息可能稍后送达。解除只会停止跟踪并恢复按钮，不会重新发送。",
            "Check Codex for queued or completed work first. The original message may still arrive. Removing protection stops tracking and restores the controls without resending.")
        alert.addButton(withTitle: model.text("取消", "Cancel"))
        alert.addButton(withTitle: model.text("解除保护", "Remove Protection"))
        guard alert.runModal() == .alertSecondButtonReturn, deliveries[key]?.id == entry.id else { return }
        deliveries.removeValue(forKey: key)
        coordinator.record(key, "手动解除防重")
        if let t = threads.first(where: { sessionKey($0) == key }) { bumpSnooze(t) }
        lastHandoffNote = "已解除防重复发送，未重发指令。"
    }

    // MARK: - Summary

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
        refreshUI()
        log("paused=\(!cur)")
    }

    private var ringSource: String {
        UserDefaults.standard.string(forKey: Prefs.statusSource) ?? "auto"
    }

    func ringChoices() -> [RingChoice] {
        let text = dashboard.model.text
        var choices = [RingChoice(id: "auto", title: text("自动（已用比例最高）", "Automatic (highest usage %)"))]
        let providers: [ProviderKind] = [.codex, .claude, .workbuddy]
        choices += providers.map { RingChoice(id: $0.rawValue, title: $0.displayName) }
        var seen = Set<String>()
        var labels = Set<String>()
        for t in threads where providers.contains(t.provider) && !t.threadId.isEmpty && !isArchived(t) {
            let id = StatusSelection.source(for: t)
            guard seen.insert(id).inserted else { continue }
            let project = shortProjectName(projectPath(t))
            var name = [t.provider.displayName, String(project.prefix(14)), String(displayName(for: t).prefix(26))]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            if !labels.insert(name).inserted { name += " · " + id.suffix(5) }
            choices.append(RingChoice(id: id, title: name))
        }
        if ringSource.hasPrefix("session:"), !seen.contains(ringSource) {
            choices.append(RingChoice(id: ringSource, title: text("固定会话暂不可用", "Pinned session unavailable")))
        }
        return choices
    }

    private func ringMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        var hasSessions = false
        let source = ringSource
        for choice in ringChoices() {
            if choice.isSession && !hasSessions {
                addInfo(dashboard.model.text("固定会话", "Pin a session"), to: menu, color: .secondaryLabelColor, size: 12)
                hasSessions = true
            }
            let entry = NSMenuItem(title: choice.title, action: #selector(selectStatusSource(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = choice.id
            entry.state = source == choice.id ? .on : .off
            if !choice.isSession && choice.id != "auto" { entry.image = menuIcon(choice.title) }
            menu.addItem(entry)
        }
        return menu
    }

    private func setRingSource(_ source: String) {
        UserDefaults.standard.set(source, forKey: Prefs.statusSource)
        syncRingSetting(source)
        refreshUI()
    }

    @objc private func selectStatusSource(_ sender: NSMenuItem) {
        guard let source = sender.representedObject as? String else { return }
        setRingSource(source)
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

    // MARK: - Formatting & logging

    private func pctValue(_ t: ThreadState) -> Double {
        guard t.window > 0 else { return 0 }
        return Double(t.used) / Double(t.window)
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

    func log(_ msg: String) {
        logLock.lock()
        defer { logLock.unlock() }
        try? Privacy.appendLog(msg)
    }
}
