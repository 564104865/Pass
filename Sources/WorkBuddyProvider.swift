import Foundation

extension AppDelegate {
    func performWorkBuddyResume(_ t: ThreadState, message: String) {
        let url = "workbuddy-ai://chat/\(t.threadId)"
        guard maySend(t) else { return }
        let res = runProcess("/usr/bin/open", [url], timeout: 10)
        log("workbuddy resume deeplink rc=\(res.status) url=\(url) err=\(res.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        if res.status == 0 {
            finishPending(t, note: "已打开原 WorkBuddy 会话，直接输入继续即可（上下文接近上限时 WorkBuddy 会自动压缩）")
        } else {
            finishClipboardFallback(t, message: message, reason: "打开 WorkBuddy 原会话失败")
        }
    }

    // MARK: WorkBuddy auto handoff

    func performWorkBuddyHandoff(_ t: ThreadState, message: String) {
        guard message.count <= 8000 else {
            finishClipboardFallback(t, message: message, reason: "指令超过 WorkBuddy 深链长度限制")
            return
        }
        let url = workbuddyTaskURL(message: message, cwd: t.cwd)
        guard maySend(t) else { return }
        let res = runProcess("/usr/bin/open", [url], timeout: 10)
        log("workbuddy deeplink rc=\(res.status) urlLen=\(url.count) err=\(res.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        if res.status == 0 {
            finishPending(t, note: "已在 WorkBuddy 新会话中填入交接指令，切到 WorkBuddy 按回车发送即可")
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
        let prompt = message
        var url = "workbuddy-ai://task?action=start&prompt=\(enc(prompt))"
        if !cwd.isEmpty {
            url += "&cwd=\(enc(cwd))"
        }
        return url
    }
}
