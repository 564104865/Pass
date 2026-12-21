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

    static func summary(_ session: ThreadState, share: Bool, git: () -> String) -> String {
        guard share else { return "未附带原对话和 Git 信息，请向用户确认下一步。" }
        let requests = session.users.filter { !injected($0) }
        let first = injected(session.firstRequest) ? "" : session.firstRequest
        let recent = requests.filter { $0 != String(first.prefix(400)) }.suffix(4)
        let status = String(git().prefix(1600))
        let last = String(session.lastAssistant.prefix(1600))
        let lines = [
            "【会话交接摘要】以下为历史记录，先核对当前任务、指令和工作区。",
            "## 最早记录的请求", first.isEmpty ? "未获取" : first,
            "## 最近补充", recent.isEmpty ? "无" : recent.joined(separator: "\n"),
            "## 上轮回复摘录（未独立验证）", last.isEmpty ? "未获取" : last,
            "## 工作区与最近提交", status.isEmpty ? "未获取 Git 状态" : status,
            "## 接续建议", "先核对已完成项、测试结果和未提交改动。若目标或剩余步骤不明确，请向用户确认。"
        ]
        return lines.joined(separator: "\n")
    }

    private static func injected(_ text: String) -> Bool {
        ["【续接", "自动交接：", "【自动交接", "继续当前工作：上一轮上下文即将用尽", "$codex-handoff"].contains { text.hasPrefix($0) }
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
        let alert = NSAlert()
        let queue = t.provider == .codex && !draft.resume && !draft.direct
        alert.messageText = draft.resume ? "是否续接原会话？" : queue ? "是否把交接指令发送到原会话？" : "是否交接到新会话？"
        let reason = source == .threshold ? TriggerRules.reason(t) : "手动续接"
        let window = t.window > 0 ? "剩余 \(max(0, t.window - t.used)) / \(t.window)" : "窗口未知"
        alert.informativeText = (queue ? "原会话将收到下方全文，并按其中的指令执行。\n" : "") + "\(t.provider.displayName) · \(title)\n\(t.cwd)\n\(reason)\n\(window) · 累计 \(t.totalTokens) · 压缩 \(t.compactions) 次"
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        let fileLabel = draft.file.map { $0.path.hasPrefix(Privacy.root.path + "/") ? "保存到私有目录" : "保存到项目目录" } ?? "不写入摘要文件"
        let openOnly = draft.resume && t.provider == .workbuddy
        stack.addArrangedSubview(NSTextField(labelWithString: openOnly ? "仅打开 WorkBuddy，需手动发送。" : "发送预览（可编辑） · " + fileLabel))
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 436, height: 174))
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.font = .systemFont(ofSize: 13)
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.string = draft.message
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = editor
        if !openOnly {
            stack.addArrangedSubview(scroll)
            scroll.widthAnchor.constraint(equalToConstant: 450).isActive = true
            scroll.heightAnchor.constraint(equalToConstant: 174).isActive = true
        }
        let options = NSPopUpButton()
        if source == .threshold {
            options.addItems(withTitles: Reminder.allCases.map { "稍后 · " + $0.title })
            stack.addArrangedSubview(options)
        }
        stack.frame.size = stack.fittingSize
        alert.accessoryView = stack
        alert.addButton(withTitle: source == .threshold ? "稍后" : "取消").keyEquivalent = "\r"
        alert.addButton(withTitle: draft.resume ? "确认续接" : "确认交接").keyEquivalent = ""
        if source == .threshold { alert.addButton(withTitle: "忽略本会话") }
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        reminder = response == .alertThirdButtonReturn ? .ignore : (Reminder(rawValue: options.indexOfSelectedItem) ?? .growth)
        guard response == .alertSecondButtonReturn,
              !editor.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        draft.message = editor.string
        return true
    }
}
