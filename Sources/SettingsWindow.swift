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

    var height: CGFloat {
        switch self {
        case .general: return 300
        case .handoff: return 505
        case .privacy: return 330
        case .platforms: return 356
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
    private var hasBecomeKey = false
    private let navigationID = NSToolbarItem.Identifier("SettingsNavigation")

    init(english: Bool, statusSources: [RingChoice], draft: SettingsDraft,
         save: @escaping (SettingsDraft, SettingsThreshold) -> Void, didClose: @escaping () -> Void) {
        self.english = english
        self.didClose = didClose
        model = SettingsModel(draft: draft, choices: statusSources)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 590, height: SettingsPage.general.height),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = english ? "Pass Settings" : "Pass 设置"
        titleVisibility = .hidden
        isReleasedWhenClosed = false
        delegate = self

        let toolbar = NSToolbar(identifier: "PassSettings")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.centeredItemIdentifiers = [navigationID]
        toolbar.showsBaselineSeparator = false
        toolbarStyle = .unified
        self.toolbar = toolbar
        titlebarAppearsTransparent = true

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
        setContentSize(NSSize(width: 590, height: SettingsPage.general.height))
    }

    func updateRing(_ source: String, choices: [RingChoice]) {
        model.choices = choices
        model.draft.statusSource = source
    }

    func windowWillClose(_ notification: Notification) {
        didClose()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard !hasBecomeKey else { return }
        hasBecomeKey = true
        makeFirstResponder(nil)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [navigationID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [navigationID]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard identifier == navigationID else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = title
        let control = NSHostingView(rootView: SettingsNavigation(model: model, english: english) { [weak self] page in
            self?.makeFirstResponder(nil)
            self?.selectPage(page)
        })
        control.setFrameSize(control.fittingSize)
        item.view = control
        return item
    }

    private func selectPage(_ page: SettingsPage) {
        guard model.page != page else { return }
        model.page = page
        // Keep the navigation under the pointer as the page grows.
        var next = frameRect(forContentRect: NSRect(x: 0, y: 0, width: 590, height: page.height))
        next.origin = NSPoint(x: frame.minX, y: frame.maxY - next.height)
        if let screen {
            next.size.height = min(next.height, screen.visibleFrame.height)
            next.origin.y = max(screen.visibleFrame.minY, frame.maxY - next.height)
        }
        setFrame(next, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }
}

private struct SettingsNavigation: View {
    @ObservedObject var model: SettingsModel
    let english: Bool
    let select: (SettingsPage) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Namespace private var selection

    var body: some View {
        HStack(spacing: 4) {
            ForEach(SettingsPage.allCases, id: \.self) { page in
                let active = page == model.page
                Button { select(page) } label: {
                    Text(page.title(english: english))
                        .font(.system(size: 13, weight: active ? .semibold : .medium))
                        .foregroundStyle((scheme == .dark ? Color.white : Color.black)
                            .opacity(active ? 0.95 : 0.65))
                        .drawingGroup()
                        .frame(width: english ? 86 : 68, height: 29)
                        .background {
                            if active {
                                Capsule().fill(Color.white.opacity(scheme == .dark ? 0.16 : 0.94))
                                    .matchedGeometryEffect(id: "selection", in: selection)
                            }
                        }
                }
                .buttonStyle(PassButtonStyle())
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Color.primary.opacity(0.045), in: Capsule())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: model.page)
        .fixedSize()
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
    @StateObject private var templateInput = SettingsTemplateInput()
    @State private var showExample = false
    @State private var invalidThreshold = false
    @FocusState private var thresholdFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if model.page == .handoff || model.page == .platforms {
                    ScrollView {
                        Group {
                            if model.page == .handoff { handoff } else { platforms }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                    }
                } else {
                    Form {
                        switch model.page {
                        case .general: general
                        case .privacy: privacy
                        case .platforms, .handoff: EmptyView()
                        }
                    }
                    .formStyle(.grouped)
                }
            }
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
        VStack(alignment: .leading, spacing: 12) {
            handoffGroup(t("触发规则", "Trigger Rules")) {
                HStack {
                    Text(t("触发方式", "Trigger"))
                    Spacer()
                    Picker(t("触发方式", "Trigger"), selection: $model.draft.trigger) {
                        Text(t("剩余窗口比例", "Remaining window percentage")).tag(SettingsTrigger.remainingPct)
                        Text(t("剩余 tokens", "Remaining tokens")).tag(SettingsTrigger.remainingTokens)
                        Text(t("累计用量", "Cumulative context tokens")).tag(SettingsTrigger.totalTokens)
                    }
                    .labelsHidden().frame(width: 260, alignment: .trailing).passPointer()
                }

                HStack {
                    Text(t("触发阈值", "Threshold"))
                    Spacer()
                    TextField(t("触发阈值", "Threshold"), text: $model.draft.threshold)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 100)
                        .focused($thresholdFocused)
                }
                handoffNote(thresholdHelp)
                handoffNote(t("自动交接前始终询问。只有手动点“立即交接”会跳过确认。",
                              "Threshold handoffs always ask for confirmation. Only “Handoff now” can skip it."))
            }

            handoffGroup(t("会话交接", "Session Handoff")) {
                HStack {
                    Text(t("交接方式", "Strategy"))
                    Spacer()
                    Picker(t("交接方式", "Strategy"), selection: $model.draft.resume) {
                        Text(t("新建会话", "Start a new session")).tag(false)
                        Text(t("续接原会话", "Resume the original session")).tag(true)
                    }
                    .labelsHidden().frame(width: 260, alignment: .trailing).passPointer()
                }

                if model.draft.resume {
                    handoffNote(t("唤醒原会话，由工具压缩上下文后继续。",
                                  "Wake the original session and let the tool compact its context before continuing."))
                } else {
                    HStack {
                        Text(t("Codex 新线程", "New Codex thread"))
                        Spacer()
                        Picker(t("Codex 新线程", "New Codex thread"), selection: $model.draft.useQueue) {
                            Text(t("由 Pass 直接创建", "Create directly from Pass")).tag(false)
                            Text(t("通过 Codex 队列转交", "Delegate via Codex queue")).tag(true)
                        }
                        .labelsHidden().frame(width: 260, alignment: .trailing).passPointer()
                    }

                    if model.draft.useQueue {
                        handoffNote(t("Pass 会自动附加创建新线程的指令，并将消息排入原线程的队列。",
                                      "Pass automatically adds instructions to create a new thread and queues the message in the original thread."))
                    }
                }
            }

            if !model.draft.resume {
                templateSection
            }
        }
    }

    private var templateSection: some View {
        let title = t("交接消息模板", "Handoff Message Template")
        return handoffGroup(title) {
            handoffNote(t("新会话的首条消息由此模板和交接摘要组成。",
                          "The first message in a new session combines this template with the handoff summary."))

            SettingsTemplateEditor(text: $model.draft.template, title: title, input: templateInput)
                .frame(height: 78)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(.primary.opacity(0.10))
                        .allowsHitTesting(false)
                }

            HStack {
                Menu(t("插入变量", "Insert Variable")) {
                    templateVariable("rem_pct", t("剩余百分比", "Remaining percentage"))
                    templateVariable("window", t("上下文窗口", "Context window"))
                    templateVariable("remaining", t("剩余 tokens", "Remaining tokens"))
                    templateVariable("pct", t("已用百分比", "Used percentage"))
                    templateVariable("used", t("已用 tokens", "Used tokens"))
                    Divider()
                    templateVariable("thread_id", t("线程 ID", "Thread ID"))
                    templateVariable("title", t("会话标题", "Session title"))
                    templateVariable("project", t("项目名称", "Project name"))
                    templateVariable("cwd", t("工作目录", "Working directory"))
                }
                .fixedSize()
                .passPointer()

                Spacer()
                Button(t("预览示例", "Preview Example")) {
                    commitEditing()
                    showExample = true
                }
                .passPointer()
                .sheet(isPresented: $showExample) { exampleSheet }
                Button(t("恢复默认模板", "Restore Default Template")) {
                    commitEditing()
                    model.draft.template = Prefs.defaultTemplate
                }
                .passPointer()
            }
        }
    }

    private var exampleSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(t("Codex 交接示例", "Codex Handoff Example")).font(.title2.bold())
            Text(t("仅使用模拟会话，不会发送或保存。", "Sample session only. Nothing is sent or saved."))
                .foregroundStyle(.secondary)
            ScrollView {
                Text(verbatim: exampleMessage)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Spacer()
                Button(t("完成", "Done")) { showExample = false }
                    .keyboardShortcut(.defaultAction).passPointer()
            }
        }.padding(20).frame(width: 550, height: 440)
    }

    private var exampleMessage: String {
        let sample = ThreadState(filePath: "")
        sample.threadId = "demo"
        sample.used = 80000
        sample.window = 100000
        sample.remember("为搜索页增加键盘导航。")
        sample.remember("保留现有快捷键，补充空列表测试。")
        sample.lastAssistant = "已支持方向键切换。空列表测试尚未执行。"
        let template = model.draft.template.trimmingCharacters(in: .whitespacesAndNewlines)
        return HandoffDraft.compose(sample, template: template.isEmpty ? Prefs.defaultTemplate : template,
            queue: model.draft.useQueue, share: model.draft.history,
            title: "搜索页键盘导航", cwd: "/Demo/Atlas", project: "Atlas") { "分支与改动\n## main\n M Search.swift" }
    }

    private func handoffGroup<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 6, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func templateVariable(_ name: String, _ label: String) -> some View {
        let token = "{\(name)}"
        return Button("\(label)  \(token)") {
            templateInput.insert(token)
        }
    }

    private func handoffNote(_ note: String) -> some View {
        Text(note)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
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
        VStack(alignment: .leading, spacing: 12) {
            Text(t("选择要监控的会话平台", "Choose which platforms to monitor"))
                .font(.headline).padding(.leading, 4)
            VStack(spacing: 0) {
                ForEach(SettingsDraft.providers, id: \.rawValue) { provider in
                    Toggle(isOn: providerEnabled(provider)) {
                        HStack(spacing: 12) {
                            Image(nsImage: ProviderIcon.image(for: provider.displayName))
                                .resizable().scaledToFit().frame(width: 32, height: 32)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(provider.displayName).font(.body.weight(.medium))
                                Text(capabilities(provider)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .passPointer()
                    .frame(minHeight: 54)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 4)
            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 13))
            Text(t("保存后生效。关闭监控不会删除原会话。", "Changes apply on save. Turning off monitoring keeps your sessions."))
                .font(.caption).foregroundStyle(.secondary).padding(.leading, 4)
        }
    }

    private func capabilities(_ provider: ProviderKind) -> String {
        switch provider {
        case .codex: return t("上下文用量、会话交接与投递跟踪", "Context usage, handoff and delivery tracking")
        case .claude: return t("上下文用量与后台交接", "Context usage and background handoff")
        case .workbuddy: return t("查看用量，打开客户端后手动发送", "View usage and send manually in WorkBuddy")
        case .antigravity: return t("浏览会话，复制交接指令", "Browse sessions and copy handoff instructions")
        case .zcode: return ""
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

private struct SettingsTemplateEditor: NSViewRepresentable {
    @Binding var text: String
    let title: String
    let input: SettingsTemplateInput

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true

        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = .textColor
        textView.drawsBackground = false
        textView.insertionPointColor = .textColor
        textView.textContainerInset = NSSize(width: 5, height: 6)
        textView.setAccessibilityLabel(title)
        textView.delegate = input
        input.editor = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        input.text = $text
        guard let textView = scrollView.documentView as? NSTextView, textView.string != text else { return }
        textView.string = text
    }
}

private final class SettingsTemplateInput: NSObject, ObservableObject, NSTextViewDelegate {
    weak var editor: NSTextView?
    var text: Binding<String>?

    func insert(_ token: String) {
        guard let editor, let window = editor.window else { return }
        let selection = editor.selectedRange()
        guard window.makeFirstResponder(editor) else { return }
        editor.insertText(token, replacementRange: selection)
        editor.scrollRangeToVisible(editor.selectedRange())
    }

    func textDidChange(_ notification: Notification) {
        guard let editor = notification.object as? NSTextView else { return }
        text?.wrappedValue = editor.string
    }

    func textView(_ textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertTab(_:)):
            textView.window?.selectNextKeyView(textView)
        case #selector(NSResponder.insertBacktab(_:)):
            textView.window?.selectPreviousKeyView(textView)
        default:
            return false
        }
        return true
    }
}
