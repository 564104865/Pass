import AppKit

struct HandoffDraft {
    var message: String
    let file: URL?
    let direct: Bool
    let resume: Bool

    init(message: String, file: URL? = nil, direct: Bool = false, resume: Bool = false) {
        self.message = message
        self.file = file
        self.direct = direct
        self.resume = resume
    }

    static func compose(_ t: ThreadState, template: String, queue: Bool, share: Bool,
                        title: String, cwd: String, project: String, git: () -> String) -> String {
        let known = t.window > 0 && t.used >= 0
        let remaining = known ? max(0, t.window - t.used) : 0
        func percent(_ count: Int) -> String {
            known ? String(format: "%.0f", Double(count) / Double(t.window) * 100) : "未知"
        }
        let fields = [
            "rem_pct": percent(remaining), "pct": percent(t.used),
            "used": known ? String(t.used) : "未知", "window": known ? String(t.window) : "未知",
            "remaining": known ? String(remaining) : "未知", "thread_id": t.threadId,
            "title": share ? title : "Pass", "project": project, "cwd": cwd
        ]
        // Expand only the original template. Braces in a project name or title are data.
        let body = template.replacing(#/\{([a-z_]+)\}/#) { match in
            fields[String(match.1)] ?? String(match.0)
        }
        var sections = ["【续接】请在当前会话继续工作。", body]
        if share && !cwd.isEmpty && !template.contains("{cwd}") {
            sections.append("工作目录\n" + quoted(cwd))
        }
        sections.append(summary(t, share: share, git: git))
        let payload = sections.joined(separator: "\n\n")
        guard queue else { return payload }
        return "【自动交接】原会话只负责转交。请创建一个新会话，将下方以续接标记开头的全文作为首条消息发送一次。不要转发本段指令。\n\n" + payload
    }

    static func summary(_ session: ThreadState, share: Bool, git: () -> String) -> String {
        guard share else { return "未附带原对话和 Git 信息，请向用户确认下一步。" }
        let first = injected(session.firstRequest) ? "" : session.firstRequest
        let requests = session.users.filter { !injected($0) && !$0.isEmpty }
        let recent = requests.filter { $0 != String(first.prefix(400)) }.suffix(4)
        var sections = ["【会话交接摘要】以下是历史摘录，供核对。请以当前用户的最新要求和实际工作区为准。"]
        func add(_ name: String, _ text: String) {
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { sections.append("## " + name + "\n\n" + quoted(clean)) }
        }
        add("最早记录的请求", first)
        if !recent.isEmpty { add("后续要求（从早到晚）", recent.joined(separator: "\n\n")) }
        if first.isEmpty && recent.isEmpty { sections.append("没有可用的用户请求，请先确认任务目标。") }
        add("上次回复（未核实）", excerpt(session.lastAssistant))
        add("工作区与最近提交", excerpt(git()))
        return sections.joined(separator: "\n\n")
    }

    private static func quoted(_ text: String) -> String {
        text.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
    }

    private static func excerpt(_ text: String) -> String {
        guard text.prefix(1601).count > 1600 else { return text }
        return String(text.prefix(1000)) + "\n[…中间省略…]\n" + text.suffix(560)
    }

    static func injected(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["【续接", "自动交接：", "【自动交接", "【会话交接摘要】", "附：上一会话交接摘要",
                "继续当前工作：上一轮上下文即将用尽", "$codex-handoff"].contains { trimmed.hasPrefix($0) }
    }

    static func destination(cwd: String, project: Bool) -> URL {
        let folder = project && cwd.hasPrefix("/") && cwd != "/" && cwd != NSHomeDirectory()
            ? URL(fileURLWithPath: cwd).appendingPathComponent(".omo/handoffs")
            : Privacy.root.appendingPathComponent("handoffs")
        return folder.appendingPathComponent("handoff-\(UUID().uuidString).md")
    }
}

enum HandoffDialog {
    static func present(_ t: ThreadState, title: String, source: HandoffRequest,
                        draft: inout HandoffDraft, reminder: inout Reminder) -> Bool {
        let english = UserDefaults.standard.bool(forKey: "dashboardEnglish")
        func tr(_ zh: String, _ en: String) -> String { english ? en : zh }
        let alert = NSAlert()
        alert.icon = ProviderIcon.image(for: t.provider.displayName)
        let queue = t.provider == .codex && !draft.resume && !draft.direct
        alert.messageText = draft.resume ? tr("是否续接原会话？", "Resume the original session?") : queue ? tr("是否把交接指令发送到原会话？", "Send handoff instructions to the original session?") : tr("是否交接到新会话？", "Hand off to a new session?")
        let reason = source == .threshold ? TriggerRules.reason(t) : tr("手动续接", "Manual resume")
        let window = t.window > 0 ? "剩余 \(max(0, t.window - t.used)) / \(t.window)" : tr("窗口未知", "Window unavailable")
        alert.informativeText = (queue ? "原会话将收到下方全文，并按其中的指令执行。\n" : "") + "\(t.provider.displayName) · \(title)\n\(t.cwd)\n\(reason)\n\(window) · 累计 \(t.totalTokens) · 压缩 \(t.compactions) 次"
        if english {
            let warning = queue ? "The original session will receive and act on the full message below.\n" : ""
            let remaining = t.window > 0 ? "\(max(0,t.window - t.used)) / \(t.window) remaining" : window
            let rule = source == .threshold ? "Usage threshold reached" : reason
            alert.informativeText = warning + "\(t.provider.displayName) · \(title)\n\(t.cwd)\n\(rule)\n\(remaining) · \(t.totalTokens) total · \(t.compactions) compactions"
        }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        let fileLabel = draft.file.map { $0.path.hasPrefix(Privacy.root.path + "/") ? tr("保存到私有目录", "Save privately") : tr("保存到项目目录", "Save in project") } ?? tr("不写入摘要文件", "No summary file")
        let openOnly = draft.resume && t.provider == .workbuddy
        stack.addArrangedSubview(NSTextField(labelWithString: openOnly ? tr("仅打开 WorkBuddy，需手动发送。", "Open WorkBuddy only. Send manually.") : tr("发送预览（可编辑） · ", "Editable preview · ") + fileLabel))
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 436, height: 174))
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.font = .systemFont(ofSize: 13)
        editor.textContainerInset = NSSize(width: 8, height: 10)
        editor.drawsBackground = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.string = draft.message
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.backgroundColor = .controlBackgroundColor
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.documentView = editor
        if !openOnly {
            stack.addArrangedSubview(scroll)
            scroll.widthAnchor.constraint(equalToConstant: 450).isActive = true
            scroll.heightAnchor.constraint(equalToConstant: 228).isActive = true
        }
        let options = NSPopUpButton()
        if source == .threshold {
            options.addItems(withTitles: Reminder.allCases.map { reminder in
                switch reminder {
                case .growth: return tr("用量再增长 5%", "After another 5% usage")
                case .five: return tr("5 分钟后", "In 5 minutes")
                case .fifteen: return tr("15 分钟后", "In 15 minutes")
                case .nextTurn: return tr("下一轮完成时", "After the next turn")
                case .ignore: return tr("忽略此会话", "Ignore session")
                }
            })
            stack.addArrangedSubview(options)
        }
        stack.frame.size = stack.fittingSize
        alert.accessoryView = stack
        alert.addButton(withTitle: source == .threshold ? tr("稍后", "Later") : tr("取消", "Cancel")).keyEquivalent = "\r"
        alert.addButton(withTitle: draft.resume ? tr("确认续接", "Resume") : tr("确认交接", "Hand off")).keyEquivalent = ""
        if source == .threshold { alert.addButton(withTitle: tr("忽略本会话", "Ignore session")) }
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        reminder = response == .alertThirdButtonReturn ? .ignore : (Reminder(rawValue: options.indexOfSelectedItem) ?? .growth)
        guard response == .alertSecondButtonReturn,
              !editor.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        draft.message = editor.string
        return true
    }
}
