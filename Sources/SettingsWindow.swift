import AppKit
import ServiceManagement
import SwiftUI

extension AppDelegate {
    func syncRingSetting(_ source: String) {
        guard let window = settingsWindow as? PassSettingsWindow else { return }
        window.updateRing(source, choices: ringChoices())
    }

    @objc func openSettings() {
        if let settingsWindow, settingsWindow.isVisible {
            settingsWindow.makeKeyAndOrderFront(nil)
        } else {
            let statusSourceValues = ringChoices()
            let window = PassSettingsWindow(
                english: dashboard.model.english, statusSources: statusSourceValues,
                draft: SettingsDraft(defaults: .standard, login: SMAppService.mainApp.status == .enabled,
                                     statusSources: statusSourceValues),
                save: { [weak self] draft, threshold in self?.saveSettings(draft, threshold: threshold) },
                didClose: { [weak self] in self?.settingsWindow = nil }
            )
            settingsWindow = window
            window.center()
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func saveSettings(_ draft: SettingsDraft, threshold: SettingsThreshold) {
        draft.save(to: .standard, threshold: threshold)
        fallbackMessage = nil
        if draft.login != (SMAppService.mainApp.status == .enabled) {
            do {
                if draft.login {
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
    }
}

private enum SettingsPage: String, CaseIterable {
    case general, handoff, privacy, platforms

    var identifier: NSToolbarItem.Identifier { .init(rawValue) }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .handoff: return "arrow.left.arrow.right"
        case .privacy: return "hand.raised"
        case .platforms: return "square.grid.2x2"
        }
    }

    func title(english: Bool) -> String {
        switch self {
        case .general: return english ? "General" : "通用"
        case .handoff: return english ? "Handoff" : "交接"
        case .privacy: return english ? "Privacy" : "隐私"
        case .platforms: return english ? "Platforms" : "平台"
        }
    }
}

private enum SettingsTrigger: String {
    case remainingPct, remainingTokens, totalTokens

    var key: String {
        switch self {
        case .remainingPct: return Prefs.remainingPctThreshold
        case .remainingTokens: return Prefs.remainingThreshold
        case .totalTokens: return Prefs.totalTokensThreshold
        }
    }

    func validate(_ input: String) -> SettingsThreshold? {
        let raw = input.trimmingCharacters(in: .whitespaces)
        switch self {
        case .remainingPct:
            guard let value = Double(raw), value > 0, value <= 100 else { return nil }
            return .percentage(value)
        case .remainingTokens:
            guard let value = Int(raw), value > 0 else { return nil }
            return .tokens(value)
        case .totalTokens:
            var number = raw.lowercased().replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "_", with: "")
            let multiplier: Double
            switch number.last {
            case "b": multiplier = 1_000_000_000
            case "m": multiplier = 1_000_000
            case "k": multiplier = 1_000
            default: multiplier = 1
            }
            if multiplier != 1 { number.removeLast() }
            guard let value = Double(number) else { return nil }
            let scaled = value * multiplier
            guard scaled >= 1, scaled < Double(Int.max) else { return nil }
            return .tokens(Int(scaled))
        }
    }
}

private enum SettingsThreshold {
    case percentage(Double)
    case tokens(Int)

    func save(to defaults: UserDefaults, key: String) {
        switch self {
        case .percentage(let value): defaults.set(value, forKey: key)
        case .tokens(let value): defaults.set(value, forKey: key)
        }
    }
}

private struct SettingsDraft {
    static let retentionDays = [7, 30, 90, 0]
    static let providers: [ProviderKind] = [.codex, .claude, .workbuddy, .antigravity]

    var trigger = SettingsTrigger.totalTokens
    private var thresholds: [SettingsTrigger: String] = [
        .remainingPct: "12", .remainingTokens: "30000", .totalTokens: "9m"
    ]
    var displayMode = 1
    var statusSource = "auto"
    var resume = false
    var useQueue = false
    var template = Prefs.defaultTemplate
    var summary = true
    var history = true
    var project = false
    var retention = 30
    var login: Bool
    var disabledProviders: Set<String> = []
    private var resetPending = false

    var threshold: String {
        get { thresholds[trigger, default: ""] }
        set { thresholds[trigger] = newValue }
    }

    private init(login: Bool) {
        self.login = login
    }

    init(defaults: UserDefaults, login: Bool, statusSources: [RingChoice]) {
        self.init(login: login)
        trigger = SettingsTrigger(rawValue: defaults.string(forKey: Prefs.triggerMode) ?? "totalTokens") ?? .remainingPct
        thresholds = [
            .remainingPct: String(format: "%g", defaults.double(forKey: Prefs.remainingPctThreshold)),
            .remainingTokens: String(defaults.integer(forKey: Prefs.remainingThreshold)),
            .totalTokens: Self.formatTokenThreshold(defaults.integer(forKey: Prefs.totalTokensThreshold))
        ]
        let display = defaults.integer(forKey: Prefs.displayMode)
        displayMode = (0...2).contains(display) ? display : 1
        let source = defaults.string(forKey: Prefs.statusSource) ?? "auto"
        statusSource = statusSources.contains(where: { $0.id == source }) ? source : "auto"
        resume = defaults.string(forKey: Prefs.handoffStrategy) == "resume"
        useQueue = defaults.string(forKey: Prefs.codexHandoffVia) == "queue"
        template = defaults.string(forKey: Prefs.messageTemplate) ?? Prefs.defaultTemplate
        summary = defaults.bool(forKey: Prefs.generateSummary)
        history = defaults.bool(forKey: Privacy.history)
        project = defaults.bool(forKey: Privacy.project)
        let days = defaults.integer(forKey: Privacy.retention)
        retention = Self.retentionDays.contains(days) ? days : 30
        disabledProviders = Set(defaults.stringArray(forKey: "disabledProviders") ?? [])
    }

    mutating func restoreDefaults() {
        self = SettingsDraft(login: login)
        resetPending = true
    }

    func save(to defaults: UserDefaults, threshold: SettingsThreshold) {
        if resetPending { TriggerRules.reset(in: defaults) }
        threshold.save(to: defaults, key: trigger.key)
        defaults.set(trigger.rawValue, forKey: Prefs.triggerMode)
        defaults.set(displayMode, forKey: Prefs.displayMode)
        defaults.set(resume ? "resume" : "summary", forKey: Prefs.handoffStrategy)
        defaults.set(useQueue ? "queue" : "appserver", forKey: Prefs.codexHandoffVia)
        defaults.set(statusSource, forKey: Prefs.statusSource)
        let trimmedTemplate = template.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(trimmedTemplate.isEmpty ? Prefs.defaultTemplate : trimmedTemplate, forKey: Prefs.messageTemplate)
        defaults.set(summary, forKey: Prefs.generateSummary)
        defaults.set(history, forKey: Privacy.history)
        defaults.set(project, forKey: Privacy.project)
        defaults.set(retention, forKey: Privacy.retention)
        defaults.set(disabledProviders.sorted(), forKey: "disabledProviders")
    }

    private static func formatTokenThreshold(_ count: Int) -> String {
        if count >= 1_000_000, count % 1_000_000 == 0 { return "\(count / 1_000_000)m" }
        if count >= 1_000, count % 1_000 == 0 { return "\(count / 1_000)k" }
        return String(count)
    }
}

private final class SettingsModel: ObservableObject {
    @Published var page = SettingsPage.general
    @Published var draft: SettingsDraft

    @Published var choices: [RingChoice]

    init(draft: SettingsDraft, choices: [RingChoice]) {
        self.choices = choices
        self.draft = draft
    }
}

private final class PassSettingsWindow: NSWindow, NSToolbarDelegate, NSWindowDelegate {
    private let model: SettingsModel
    private let english: Bool
    private let didClose: () -> Void

    init(english: Bool, statusSources: [RingChoice], draft: SettingsDraft,
         save: @escaping (SettingsDraft, SettingsThreshold) -> Void, didClose: @escaping () -> Void) {
        self.english = english
        self.didClose = didClose
        model = SettingsModel(draft: draft, choices: statusSources)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 650, height: 495),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = english ? "Pass Settings" : "Pass 设置"
        titleVisibility = .hidden
        isReleasedWhenClosed = false
        delegate = self

        let toolbar = NSToolbar(identifier: "PassSettings")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        if #available(macOS 26, *) {
            toolbarStyle = .unified
        } else {
            toolbarStyle = .preference
        }
        self.toolbar = toolbar
        toolbar.selectedItemIdentifier = SettingsPage.general.identifier

        contentView = NSHostingView(rootView: SettingsForm(
            model: model, english: english,
            selectPage: { [weak self] in self?.selectPage($0) },
            commitEditing: { [weak self] in _ = self?.makeFirstResponder(nil) },
            save: { [weak self] draft, threshold in
                save(draft, threshold)
                self?.close()
            },
            cancel: { [weak self] in self?.close() }
        ))
        setContentSize(NSSize(width: 650, height: 495))
    }

    func updateRing(_ source: String, choices: [RingChoice]) {
        model.choices = choices
        model.draft.statusSource = source
    }

    func windowWillClose(_ notification: Notification) {
        didClose()
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace] + toolbarSelectableItemIdentifiers(toolbar) + [.flexibleSpace]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsPage.allCases.map(\.identifier)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let page = SettingsPage(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = page.title(english: english)
        item.image = NSImage(systemSymbolName: page.symbol, accessibilityDescription: item.label)
        item.target = self
        item.action = #selector(activatePage(_:))
        return item
    }

    @objc private func activatePage(_ item: NSToolbarItem) {
        guard let page = SettingsPage(rawValue: item.itemIdentifier.rawValue) else { return }
        makeFirstResponder(nil)
        selectPage(page)
    }

    private func selectPage(_ page: SettingsPage) {
        model.page = page
        toolbar?.selectedItemIdentifier = page.identifier
    }
}

private struct SettingsForm: View {
    @ObservedObject var model: SettingsModel
    let english: Bool
    private var statusSources: [RingChoice] { model.choices }
    let selectPage: (SettingsPage) -> Void
    let commitEditing: () -> Void
    let save: (SettingsDraft, SettingsThreshold) -> Void
    let cancel: () -> Void
    @State private var invalidThreshold = false
    @FocusState private var thresholdFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Form {
                switch model.page {
                case .general: general
                case .handoff: handoff
                case .privacy: privacy
                case .platforms: platforms
                }
            }
            .formStyle(.grouped)
            .id(model.page)

            Divider()
            HStack(spacing: 8) {
                Button(t("恢复默认", "Restore Defaults")) {
                    commitEditing()
                    model.draft.restoreDefaults()
                }
                .passPointer()
                Spacer()
                Button(t("取消", "Cancel"), action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .passPointer()
                Button(t("保存", "Save"), action: saveDraft)
                    .keyboardShortcut(.defaultAction)
                    .passPointer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .alert(t("设置无效", "Invalid Setting"), isPresented: $invalidThreshold) {
            Button(t("好", "OK")) {}
                .passPointer()
        } message: {
            Text(thresholdError)
        }
        .onChange(of: invalidThreshold) { isInvalid in
            if !isInvalid { thresholdFocused = true }
        }
    }

    private var general: some View {
        Group {
            Section(t("菜单栏", "Menu Bar")) {
                Picker(t("菜单摘要样式", "Menu summary style"), selection: $model.draft.displayMode) {
                    Text(t("剩余百分比（余46%）", "Remaining percentage (46%)")).tag(0)
                    Text(t("剩余 / 窗口（余92k/200k）", "Remaining / window (92k/200k)")).tag(1)
                    Text(t("模型 + 剩余（DS 余92k）", "Model + remaining (DS 92k)")).tag(2)
                }
                .passPointer()
                Picker(t("进度环来源", "Progress ring source"), selection: $model.draft.statusSource) {
                    ForEach(statusSources.filter { !$0.isSession }) { Text($0.title).tag($0.id) }
                    if statusSources.contains(where: { $0.isSession }) {
                        Section(t("固定会话", "Pin a session")) {
                            ForEach(statusSources.filter(\.isSession)) { Text($0.title).tag($0.id) }
                        }
                    }
                }
                .passPointer()
            }

            Section(t("启动", "Startup")) {
                Toggle(t("登录时自动启动", "Open at login"), isOn: $model.draft.login)
                    .toggleStyle(.switch)
                    .passPointer()
            }
        }
    }

    private var handoff: some View {
        Group {
            Section {
                Picker(t("触发方式", "Trigger"), selection: $model.draft.trigger) {
                    Text(t("剩余窗口比例", "Remaining window percentage")).tag(SettingsTrigger.remainingPct)
                    Text(t("剩余 tokens", "Remaining tokens")).tag(SettingsTrigger.remainingTokens)
                    Text(t("累计上下文 tokens", "Cumulative context tokens")).tag(SettingsTrigger.totalTokens)
                }
                .passPointer()
                LabeledContent {
                    TextField(t("触发阈值", "Threshold"), text: $model.draft.threshold)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 100)
                        .focused($thresholdFocused)
                } label: {
                    rowLabel(t("触发阈值", "Threshold"), detail: thresholdHelp)
                }
                Picker(t("交接方式", "Handoff strategy"), selection: $model.draft.resume) {
                    Text(t("新建会话并附上摘要", "Start a session with a summary")).tag(false)
                    Text(t("唤醒并续接原会话", "Resume the original session")).tag(true)
                }
                .help(t("新建会话时以结构化摘要为首条消息。续接原会话时由工具压缩上下文。",
                        "A new session starts with a structured summary. Resuming uses the tool’s own context compaction."))
                .passPointer()
                Picker(t("Codex 新线程", "New Codex thread"), selection: $model.draft.useQueue) {
                    Text(t("Pass 直建并交给桌面端", "Create directly and open in Codex")).tag(false)
                    Text(t("旧会话转交（codex queue）", "Delegate via codex queue")).tag(true)
                }
                .help(t("直建通过 app-server 新建线程并唤醒桌面端。队列转交让原线程创建新线程。",
                        "Direct creation uses app-server and wakes the desktop app. Queue delegation asks the original thread to create the new one."))
                .passPointer()
            } header: {
                Text(t("交接规则", "Handoff Rules"))
            } footer: {
                Text(t("达到阈值时始终询问。仅「立即交接此会话」可跳过确认。",
                       "Threshold handoffs always ask for confirmation. Only “Handoff now” can skip it."))
            }

            Section {
                TextEditor(text: $model.draft.template)
                    .font(.body)
                    .frame(minHeight: 78)
                    .accessibilityLabel(t("交接消息模板", "Handoff Message Template"))
            } header: {
                Text(t("交接消息模板", "Handoff Message Template"))
            } footer: {
                Text(t("变量", "Variables") + "  {rem_pct} {window} {remaining} {pct} {used} {thread_id} {title} {project} {cwd}")
            }
        }
    }

    private var privacy: some View {
        Section(t("交接摘要", "Handoff Summaries")) {
            Toggle(isOn: $model.draft.summary) {
                rowLabel(t("保存交接摘要文件", "Save summary files"),
                         detail: t("默认存放在 Pass 应用数据目录。", "Stored in the Pass application data folder by default."))
            }
            .toggleStyle(.switch)
            .passPointer()
            Toggle(isOn: $model.draft.history) {
                rowLabel(t("附带历史对话与 Git 状态", "Include conversation history and Git status"),
                         detail: t("关闭后不保存摘要。", "Turning this off disables saving summaries."))
            }
            .toggleStyle(.switch)
            .passPointer()
            Toggle(isOn: $model.draft.project) {
                rowLabel(t("存放到项目 .omo/handoffs", "Store in the project’s .omo/handoffs folder"),
                         detail: t("文件可能被 Git 跟踪，且不自动清理。", "Git may track these files. Pass keeps them indefinitely."))
            }
            .toggleStyle(.switch)
            .passPointer()
            Picker(t("私有摘要保留时长", "Private summary retention"), selection: $model.draft.retention) {
                ForEach(SettingsDraft.retentionDays, id: \.self) { days in
                    Text(days == 0 ? t("不自动清理", "Keep indefinitely") : t("\(days) 天", "\(days) days")).tag(days)
                }
            }
            .passPointer()
        }
    }

    private var platforms: some View {
        Section {
            ForEach(SettingsDraft.providers, id: \.rawValue) { provider in
                Toggle(isOn: providerEnabled(provider)) {
                    Label {
                        Text(provider.displayName)
                    } icon: {
                        Image(nsImage: ProviderIcon.image(for: provider.displayName))
                            .resizable()
                            .scaledToFit()
                            .frame(width: 21, height: 21)
                    }
                }
                .toggleStyle(.switch)
                .passPointer()
            }
        } header: {
            Text(t("会话平台", "Session Platforms"))
        } footer: {
            Text(t("选择 Pass 要监控的平台。切换后点按「保存」生效。",
                   "Choose which platforms Pass monitors. Click Save to apply your changes."))
        }
    }

    private func providerEnabled(_ provider: ProviderKind) -> Binding<Bool> {
        Binding {
            !model.draft.disabledProviders.contains(provider.rawValue)
        } set: { enabled in
            if enabled {
                model.draft.disabledProviders.remove(provider.rawValue)
            } else {
                model.draft.disabledProviders.insert(provider.rawValue)
            }
        }
    }

    private func rowLabel(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var thresholdHelp: String {
        switch model.draft.trigger {
        case .remainingPct:
            return t("剩余窗口百分比 ≤ 阈值时触发。", "Triggers at or below this remaining percentage.")
        case .remainingTokens:
            return t("剩余 tokens ≤ 阈值时触发。", "Triggers at or below this many remaining tokens.")
        case .totalTokens:
            return t("累计 tokens ≥ 阈值时触发，支持 9m / 900k。",
                     "Triggers at or above this token count. Accepts 9m or 900k.")
        }
    }

    private var thresholdError: String {
        switch model.draft.trigger {
        case .remainingPct:
            return t("请输入大于 0 且不超过 100 的百分比。", "Enter a percentage greater than 0 and at most 100.")
        case .remainingTokens:
            return t("请输入大于 0 的剩余 tokens 整数。", "Enter a whole number of remaining tokens greater than 0.")
        case .totalTokens:
            return t("请输入大于 0 的累计 tokens，例如 9m 或 9000000。",
                     "Enter a cumulative token count greater than 0, such as 9m or 9000000.")
        }
    }

    private func saveDraft() {
        commitEditing()
        let draft = model.draft
        guard let threshold = draft.trigger.validate(draft.threshold) else {
            selectPage(.handoff)
            invalidThreshold = true
            return
        }
        save(draft, threshold)
    }

    private func t(_ zh: String, _ en: String) -> String {
        english ? en : zh
    }
}
