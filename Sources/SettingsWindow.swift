import AppKit
import ServiceManagement

extension AppDelegate {
    @objc func openSettings() {
        if let settingsWindow, settingsWindow.isVisible {
            settingsWindow.makeKeyAndOrderFront(nil)
        } else {
            let window = PassSettingsWindow(
                owner: self, english: dashboard.model.english, statusSources: statusSourceValues)
            settingsWindow = window
            window.center()
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc fileprivate func saveSettings() {
        guard let window = settingsWindow as? PassSettingsWindow else { return }
        window.makeFirstResponder(nil)
        let defaults = UserDefaults.standard
        guard window.saveThreshold(to: defaults) else { return }

        defaults.set(window.display.indexOfSelectedItem, forKey: Prefs.displayMode)
        defaults.set(window.strategy.indexOfSelectedItem == 1 ? "resume" : "summary", forKey: Prefs.handoffStrategy)
        defaults.set(window.codexVia.indexOfSelectedItem == 1 ? "queue" : "appserver", forKey: Prefs.codexHandoffVia)
        defaults.set(statusSourceValues[window.statusSource.indexOfSelectedItem], forKey: Prefs.statusSource)
        let template = window.template.string.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(template.isEmpty ? Prefs.defaultTemplate : template, forKey: Prefs.messageTemplate)
        defaults.set(window.summary.state == .on, forKey: Prefs.generateSummary)
        defaults.set(window.history.state == .on, forKey: Privacy.history)
        defaults.set(window.project.state == .on, forKey: Privacy.project)
        defaults.set(PassSettingsWindow.retentionDays[window.retention.indexOfSelectedItem], forKey: Privacy.retention)
        defaults.set(window.disabledProviders, forKey: "disabledProviders")

        fallbackMessage = nil
        let wantLogin = window.login.state == .on
        if wantLogin != (SMAppService.mainApp.status == .enabled) {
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

        applyProviderSettings()
        refreshUI()
        cancelSettings()
    }

    @objc fileprivate func cancelSettings() {
        settingsWindow?.close()
        settingsWindow = nil
    }

    @objc fileprivate func resetSettings() {
        guard let window = settingsWindow as? PassSettingsWindow else { return }
        window.makeFirstResponder(nil)
        window.restoreDefaults()
    }
}

private final class PassSettingsWindow: NSWindow {
    static let retentionDays = [7, 30, 90, 0]
    private static let providers: [ProviderKind] = [.codex, .claude, .workbuddy, .antigravity]

    private let english: Bool
    private let statusSources: [String]
    private let tabs = NSTabView()
    private let handoffTab = NSTabViewItem(identifier: "handoff")
    private let mode = NSPopUpButton()
    private let threshold = NSTextField(string: "")
    private let thresholdHelp = NSTextField(wrappingLabelWithString: "")
    private var providerSwitches: [ProviderKind: NSSwitch] = [:]
    private var resetPending = false

    let display = NSPopUpButton()
    let statusSource = NSPopUpButton()
    let strategy = NSPopUpButton()
    let codexVia = NSPopUpButton()
    let template = NSTextView()
    let summary = NSSwitch()
    let history = NSSwitch()
    let project = NSSwitch()
    let retention = NSPopUpButton()
    let login = NSSwitch()

    var disabledProviders: [String] {
        Self.providers.filter { providerSwitches[$0]?.state == .off }.map(\.rawValue)
    }

    init(owner: AppDelegate, english: Bool, statusSources: [String]) {
        self.english = english
        self.statusSources = statusSources
        super.init(contentRect: NSRect(x: 0, y: 0, width: 650, height: 498),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = t("Pass 设置", "Pass Settings")
        isReleasedWhenClosed = false

        let content = NSView()
        contentView = content
        let footer = makeFooter(owner: owner)
        let root = column([tabs, footer], spacing: 12)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            footer.heightAnchor.constraint(equalToConstant: 28)
        ])

        addTab(t("通用", "General"), page: generalPage())
        addTab(t("交接", "Handoff"), page: handoffPage(), item: handoffTab)
        addTab(t("隐私", "Privacy"), page: privacyPage())
        addTab(t("平台", "Platforms"), page: platformsPage())

        loadPreferences(from: .standard)
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    private func loadPreferences(from defaults: UserDefaults) {
        let triggerModes = ["remainingPct", "remainingTokens", "totalTokens"]
        mode.selectItem(at: triggerModes.firstIndex(of: defaults.string(forKey: Prefs.triggerMode) ?? "totalTokens") ?? 0)
        let displayIndex = defaults.integer(forKey: Prefs.displayMode)
        display.selectItem(at: (0..<display.numberOfItems).contains(displayIndex) ? displayIndex : 1)
        statusSource.selectItem(at: statusSources.firstIndex(of: defaults.string(forKey: Prefs.statusSource) ?? "auto") ?? 0)
        strategy.selectItem(at: defaults.string(forKey: Prefs.handoffStrategy) == "resume" ? 1 : 0)
        codexVia.selectItem(at: defaults.string(forKey: Prefs.codexHandoffVia) == "queue" ? 1 : 0)
        template.string = defaults.string(forKey: Prefs.messageTemplate) ?? Prefs.defaultTemplate
        summary.state = defaults.bool(forKey: Prefs.generateSummary) ? .on : .off
        history.state = defaults.bool(forKey: Privacy.history) ? .on : .off
        project.state = defaults.bool(forKey: Privacy.project) ? .on : .off
        retention.selectItem(at: Self.retentionDays.firstIndex(of: defaults.integer(forKey: Privacy.retention)) ?? 1)
        let disabled = Set(defaults.stringArray(forKey: "disabledProviders") ?? [])
        for (provider, control) in providerSwitches {
            control.state = disabled.contains(provider.rawValue) ? .off : .on
        }
        fillThresholdField(from: defaults)
    }

    func restoreDefaults() {
        resetPending = true
        mode.selectItem(at: 2)
        display.selectItem(at: 1)
        statusSource.selectItem(at: 0)
        strategy.selectItem(at: 0)
        codexVia.selectItem(at: 0)
        template.string = Prefs.defaultTemplate
        summary.state = .on
        history.state = .on
        project.state = .off
        retention.selectItem(at: 1)
        for control in providerSwitches.values { control.state = .on }
        fillThresholdField(from: .standard)
    }

    func saveThreshold(to defaults: UserDefaults) -> Bool {
        let raw = threshold.stringValue.trimmingCharacters(in: .whitespaces)
        let setting: (mode: String, key: String, value: Any)
        switch mode.indexOfSelectedItem {
        case 1:
            guard let value = Int(raw), value > 0 else {
                return showThresholdError(t("请输入大于 0 的剩余 tokens 整数。", "Enter a whole number of remaining tokens greater than 0."))
            }
            setting = ("remainingTokens", Prefs.remainingThreshold, value)
        case 2:
            guard let value = parseTokenCount(raw) else {
                return showThresholdError(t("请输入大于 0 的累计 tokens，例如 9m 或 9000000。",
                                            "Enter a cumulative token count greater than 0, such as 9m or 9000000."))
            }
            setting = ("totalTokens", Prefs.totalTokensThreshold, value)
        default:
            guard let value = Double(raw), value > 0, value <= 100 else {
                return showThresholdError(t("请输入大于 0 且不超过 100 的百分比。", "Enter a percentage greater than 0 and at most 100."))
            }
            setting = ("remainingPct", Prefs.remainingPctThreshold, value)
        }
        if resetPending { TriggerRules.reset(in: defaults) }
        defaults.set(setting.value, forKey: setting.key)
        defaults.set(setting.mode, forKey: Prefs.triggerMode)
        return true
    }

    private func generalPage() -> NSStackView {
        display.addItems(withTitles: [
            t("剩余百分比（余46%）", "Remaining percentage (46%)"),
            t("剩余 / 窗口（余92k/200k）", "Remaining / window (92k/200k)"),
            t("模型 + 剩余（DS 余92k）", "Model + remaining (DS 92k)")
        ])
        statusSource.addItems(withTitles: [
            t("自动（剩余最少的一个）", "Automatic (least remaining)"),
            ProviderKind.codex.displayName, ProviderKind.claude.displayName, ProviderKind.workbuddy.displayName
        ])
        return column([
            heading(t("菜单栏", "Menu Bar")),
            group([
                row(t("显示方式", "Display"), control: display),
                row(t("状态来源", "Status source"), control: statusSource)
            ]),
            heading(t("启动", "Startup")),
            group([row(t("登录时自动启动", "Open at login"), control: login)])
        ], spacing: 10)
    }

    private func handoffPage() -> NSStackView {
        mode.addItems(withTitles: [
            t("剩余窗口比例", "Remaining window percentage"),
            t("剩余 tokens", "Remaining tokens"),
            t("累计上下文 tokens", "Cumulative context tokens")
        ])
        mode.target = self
        mode.action = #selector(settingsModeChanged)
        threshold.widthAnchor.constraint(equalToConstant: 96).isActive = true
        styleHelp(thresholdHelp)

        strategy.addItems(withTitles: [
            t("新建会话并附上摘要", "Start a session with a summary"),
            t("唤醒并续接原会话", "Resume the original session")
        ])
        strategy.toolTip = t("新建会话时以结构化摘要为首条消息。续接原会话时由工具压缩上下文。",
                             "A new session starts with a structured summary. Resuming uses the tool’s own context compaction.")
        codexVia.addItems(withTitles: [
            t("Pass 直建并交给桌面端", "Create directly and open in Codex"),
            t("旧会话转交（codex queue）", "Delegate via codex queue")
        ])
        codexVia.toolTip = t("直建通过 app-server 新建线程并唤醒桌面端。队列转交让原线程创建新线程。",
                             "Direct creation uses app-server and wakes the desktop app. Queue delegation asks the original thread to create the new one.")

        return column([
            group([
                row(t("触发方式", "Trigger"), control: mode),
                row(t("触发阈值", "Threshold"), detail: thresholdHelp, control: threshold),
                row(t("交接方式", "Handoff strategy"), control: strategy),
                row(t("Codex 新线程", "New Codex thread"), control: codexVia)
            ]),
            help(t("达到阈值时始终询问。仅「立即交接此会话」可跳过确认。",
                   "Threshold handoffs always ask for confirmation. Only “Handoff now” can skip it.")),
            templateEditor()
        ], spacing: 9)
    }

    private func privacyPage() -> NSStackView {
        retention.addItems(withTitles: [
            t("7 天", "7 days"), t("30 天", "30 days"), t("90 天", "90 days"),
            t("不自动清理", "Keep indefinitely")
        ])
        return column([
            heading(t("交接摘要", "Handoff Summaries")),
            group([
                row(t("保存交接摘要文件", "Save summary files"),
                    detail: help(t("默认存放在 Pass 应用数据目录。", "Stored in the Pass application data folder by default.")),
                    control: summary),
                row(t("附带历史对话与 Git 状态", "Include conversation history and Git status"),
                    detail: help(t("关闭后不保存摘要。", "Turning this off disables saving summaries.")),
                    control: history),
                row(t("存放到项目 .omo/handoffs", "Store in the project’s .omo/handoffs folder"),
                    detail: help(t("文件可能被 Git 跟踪，且不自动清理。", "Git may track these files. Pass keeps them indefinitely.")),
                    control: project),
                row(t("私有摘要保留时长", "Private summary retention"), control: retention)
            ])
        ], spacing: 10)
    }

    private func platformsPage() -> NSStackView {
        let rows = Self.providers.map { provider in
            let control = NSSwitch()
            providerSwitches[provider] = control
            let icon = NSImageView(image: ProviderIcon.image(for: provider.displayName))
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.widthAnchor.constraint(equalToConstant: 24).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 24).isActive = true
            return row(provider.displayName, control: control, icon: icon)
        }
        return column([
            heading(t("会话平台", "Session Platforms")),
            group(rows),
            help(t("选择 Pass 要监控的平台。切换后点按「保存」生效。",
                   "Choose which platforms Pass monitors. Click Save to apply your changes."))
        ], spacing: 10)
    }

    private func templateEditor() -> NSStackView {
        let label = heading(t("交接消息模板", "Handoff Message Template"))
        let variables = help(t("变量", "Variables") + "  {rem_pct} {window} {remaining} {pct} {used} {thread_id} {title} {project} {cwd}")
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.heightAnchor.constraint(equalToConstant: 76).isActive = true
        template.font = .systemFont(ofSize: 13)
        template.isRichText = false
        template.textContainerInset = NSSize(width: 6, height: 5)
        template.isVerticallyResizable = true
        template.autoresizingMask = [.width]
        template.textContainer?.widthTracksTextView = true
        template.setAccessibilityLabel(label.stringValue)
        scroll.documentView = template
        return column([label, variables, scroll], spacing: 5)
    }

    private func makeFooter(owner: AppDelegate) -> NSView {
        let reset = NSButton(title: t("恢复默认", "Restore Defaults"), target: owner, action: #selector(AppDelegate.resetSettings))
        let cancel = NSButton(title: t("取消", "Cancel"), target: owner, action: #selector(AppDelegate.cancelSettings))
        let save = NSButton(title: t("保存", "Save"), target: owner, action: #selector(AppDelegate.saveSettings))
        for button in [reset, cancel, save] { button.bezelStyle = .rounded }
        cancel.keyEquivalent = "\u{1b}"
        save.keyEquivalent = "\r"
        let actions = NSStackView(views: [cancel, save])
        actions.spacing = 8
        let footer = NSView()
        for view in [reset, actions] {
            view.translatesAutoresizingMaskIntoConstraints = false
            footer.addSubview(view)
            view.centerYAnchor.constraint(equalTo: footer.centerYAnchor).isActive = true
        }
        reset.leadingAnchor.constraint(equalTo: footer.leadingAnchor).isActive = true
        actions.trailingAnchor.constraint(equalTo: footer.trailingAnchor).isActive = true
        return footer
    }

    private func addTab(_ title: String, page: NSStackView, item: NSTabViewItem = NSTabViewItem(identifier: nil)) {
        let content = NSView()
        page.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(page)
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            page.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            page.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            page.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -12)
        ])
        item.label = title
        item.view = content
        tabs.addTabViewItem(item)
    }

    private func group(_ rows: [NSView]) -> NSView {
        var views: [NSView] = []
        for row in rows {
            if !views.isEmpty {
                let divider = NSBox()
                divider.boxType = .separator
                views.append(divider)
            }
            views.append(row)
        }
        let stack = column(views, spacing: 6)
        let box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.borderColor = .separatorColor
        box.borderWidth = 1
        box.cornerRadius = 8
        box.fillColor = .controlBackgroundColor
        let content = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(box)
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            box.topAnchor.constraint(equalTo: content.topAnchor),
            box.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 7),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -7)
        ])
        return content
    }

    private func row(_ title: String, detail: NSTextField? = nil, control: NSControl, icon: NSImageView? = nil) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        let labels = NSStackView(views: [label] + (detail.map { [$0] } ?? []))
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        labels.setHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setAccessibilityLabel(title)
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)

        var views: [NSView] = [labels, control]
        if let icon { views.insert(icon, at: 0) }
        let row = NSStackView(views: views)
        row.alignment = .centerY
        row.spacing = 10
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 26).isActive = true
        return row
    }

    private func column(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        for view in views { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    private func heading(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        return label
    }

    private func help(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        styleHelp(label)
        return label
    }

    private func styleHelp(_ label: NSTextField) {
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
    }

    private func t(_ zh: String, _ en: String) -> String {
        english ? en : zh
    }

    @objc private func settingsModeChanged() {
        fillThresholdField(from: .standard)
    }

    private func fillThresholdField(from defaults: UserDefaults) {
        switch mode.indexOfSelectedItem {
        case 1:
            let count = resetPending ? 30_000 : defaults.integer(forKey: Prefs.remainingThreshold)
            threshold.stringValue = String(count)
            thresholdHelp.stringValue = t("剩余 tokens ≤ 阈值时触发。", "Triggers at or below this many remaining tokens.")
        case 2:
            let count = resetPending ? 9_000_000 : defaults.integer(forKey: Prefs.totalTokensThreshold)
            threshold.stringValue = formatTokenThreshold(count)
            thresholdHelp.stringValue = t("累计 tokens ≥ 阈值时触发，支持 9m / 900k。",
                                          "Triggers at or above this token count. Accepts 9m or 900k.")
        default:
            let percent = resetPending ? 12.0 : defaults.double(forKey: Prefs.remainingPctThreshold)
            threshold.stringValue = String(format: "%g", percent)
            thresholdHelp.stringValue = t("剩余窗口百分比 ≤ 阈值时触发。", "Triggers at or below this remaining percentage.")
        }
    }

    private func parseTokenCount(_ raw: String) -> Int? {
        var number = raw.lowercased().replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "_", with: "")
        let multiplier: Double
        switch number.last {
        case "b": multiplier = 1_000_000_000
        case "m": multiplier = 1_000_000
        case "k": multiplier = 1_000
        default: multiplier = 1
        }
        if multiplier != 1 { number.removeLast() }
        guard let value = Double(number), value > 0 else { return nil }
        let scaled = value * multiplier
        guard scaled >= 1, scaled < Double(Int.max) else { return nil }
        return Int(scaled)
    }

    private func formatTokenThreshold(_ count: Int) -> String {
        if count >= 1_000_000 {
            let millions = Double(count) / 1_000_000
            return millions == floor(millions) ? "\(Int(millions))m" : String(format: "%gm", millions)
        }
        if count >= 1000 && count % 1000 == 0 { return "\(count / 1000)k" }
        return String(count)
    }

    private func showThresholdError(_ message: String) -> Bool {
        tabs.selectTabViewItem(handoffTab)
        let alert = NSAlert()
        alert.messageText = t("设置无效", "Invalid Setting")
        alert.informativeText = message
        alert.addButton(withTitle: t("好", "OK"))
        alert.beginSheetModal(for: self) { [weak self] _ in
            guard let self else { return }
            self.makeFirstResponder(self.threshold)
        }
        return false
    }
}
