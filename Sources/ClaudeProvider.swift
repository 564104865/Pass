import Foundation

extension AppDelegate {
    func performClaudeResume(_ t: ThreadState, message: String) {
        guard let claude = findClaudeBinary() else {
            finishClipboardFallback(t, message: message, reason: "未找到 claude 命令")
            return
        }
        let name = claudeSessionName(for: t)
        guard maySend(t) else { return }
        let res = runProcess(claude, ["--bg", "--resume", t.threadId, "--name", name, message], cwd: t.cwd, timeout: 45)
        let combined = res.out + "\n" + res.err
        log("claude --bg --resume rc=\(res.status) out=\(res.out.trimmingCharacters(in: .whitespacesAndNewlines)) err=\(res.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        if res.status == 0, combined.contains("backgrounded") || combined.contains("claude attach") {
            let newId = parseBackgroundedId(res.out)
            let shown = newId.isEmpty ? String(t.threadId.prefix(8)) : newId
            finishHandoffSuccess(t, note: "已在后台以原上下文续接 Claude Code 会话（新 ID \(shown)，终端运行 claude attach \(shown) 可查看）")
        } else {
            finishClipboardFallback(t, message: message, reason: claudeFailureReason(combined))
        }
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

    func performClaudeHandoff(_ t: ThreadState, message: String) {
        guard let claude = findClaudeBinary() else {
            finishClipboardFallback(t, message: message, reason: "未找到 claude 命令")
            return
        }
        let name = claudeSessionName(for: t)
        guard maySend(t) else { return }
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
        return "Pass 交接 · " + HandoffCoordinator.token(t.threadId).prefix(6)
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
}
