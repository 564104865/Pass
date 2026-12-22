import Foundation

extension AppDelegate {
    func performCodexResume(_ t: ThreadState, message: String) {
        let threadId = t.threadId
        guard let codex = findCodexBinary() else {
            finishClipboardFallback(t, message: message, reason: "未找到 codex 命令")
            return
        }
        enqueue(t, codex: codex, target: threadId, file: t.filePath, message: message)
    }

    // MARK: Codex auto handoff

    func performCodexHandoff(_ t: ThreadState, filePath: String, message: String, direct: Bool) {
        let threadId = t.threadId
        guard let codex = findCodexBinary() else {
            finishClipboardFallback(t, message: message, reason: "未找到 codex 命令")
            return
        }
        if direct {
            guard maySend(t) else { return }
            if !performCodexDirectHandoff(t, codex: codex, message: message) {
                finishClipboardFallback(t, message: message, reason: "新会话创建未确认，未向旧会话发送。")
            }
            return
        }
        enqueue(t, codex: codex, target: threadId, file: filePath, message: message)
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
        let res = runProcess("/usr/bin/sqlite3", ["-readonly", db, "SELECT project_id, path FROM project_roots ORDER BY length(path) DESC;"], timeout: 3)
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
    /// Returns false on any setup failure.
    private func performCodexDirectHandoff(_ t: ThreadState, codex: String, message: String) -> Bool {
        let cwd = projectPath(t)
        guard !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd) else {
            log("codex direct: invalid cwd")
            return false
        }
        let freshName = newThreadName(for: t)
        guard let (newId, rollout) = createEmptyCodexThread(codex: codex, cwd: cwd, name: freshName) else {
            log("codex direct: failed to create persisted thread")
            return false
        }
        log("codex direct: created thread \(newId) cwd=\(cwd) name=\(freshName)")

        // Hand the new thread to Codex Desktop: queue the message, then wake it via deep link.
        enqueue(t, codex: codex, target: newId, file: rollout, message: message)
        return true
    }

    private func codexRolloutPath(forThread id: String) -> String? {
        let db = monitor.codexHome.appendingPathComponent("state_5.sqlite").path
        guard FileManager.default.fileExists(atPath: db) else { return nil }
        let res = runProcess("/usr/bin/sqlite3", ["-readonly", db, "SELECT rollout_path FROM threads WHERE id='\(id)' LIMIT 1;"], timeout: 3)
        guard res.status == 0 else { return nil }
        let p = res.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.isEmpty ? nil : p
    }

    /// Creates an empty Codex thread via `codex app-server` and exits gracefully so the thread is
    /// persisted (rollout + state DB row) without holding the thread writer lock. Returns the id and verified rollout path.
    private func createEmptyCodexThread(codex: String, cwd: String, name: String) -> (String, String)? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: codex)
        proc.arguments = ["app-server"]
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let inPipe = Pipe(), outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch {
            log("codex direct: spawn failed \(error)")
            return nil
        }
        let reader = LineStream(outPipe.fileHandleForReading)
        func write(_ obj: [String: Any]) -> Bool {
            guard let d = jsonLine(obj) else { return false }
            do { try inPipe.fileHandleForWriting.write(contentsOf: d); return true } catch { return false }
        }
        func cleanup(_ why: String) -> (String, String)? {
            log("codex direct: \(why)")
            proc.terminate()
            return nil
        }
        // 1. initialize
        guard write(["method": "initialize", "id": 1, "params": [
            "clientInfo": ["name": "pass", "title": "Pass", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.5.10"],
            "capabilities": ["experimentalApi": true, "requestAttestation": false],
        ]]) else { return cleanup("write initialize failed") }
        var gotInit = false
        let initDeadline = Date().addingTimeInterval(12)
        while proc.isRunning && Date() < initDeadline {
            guard let line = reader.nextLine(timeout: 5) else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if (obj["id"] as? Int) == 1 { gotInit = true; break }
        }
        guard gotInit else { return cleanup("initialize timeout") }

        // Inherit the user's configured sandbox and approval policy.
        var startParams: [String: Any] = ["cwd": cwd]
        // Attach the new thread to the Codex project whose root contains this cwd, so it shows up under that project.
        if let projectId = codexProjectId(forCwd: cwd) {
            startParams["projectId"] = projectId
            log("codex direct: using project \(projectId) for cwd=\(cwd)")
        }
        guard write(["method": "thread/start", "id": 2, "params": startParams]) else { return cleanup("write thread/start failed") }
        var newId = ""
        var responsePath = ""
        let startDeadline = Date().addingTimeInterval(25)
        while proc.isRunning && Date() < startDeadline {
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
        guard UUID(uuidString: newId) != nil else { return cleanup("thread/start failed") }

        // 2b. Give the new thread a recognizable name (shown in Codex Desktop sidebar and Pass menu).
        if !name.isEmpty {
            _ = write(["method": "thread/name/set", "id": 3, "params": ["threadId": newId, "name": name]])
            let nameDeadline = Date().addingTimeInterval(8)
            while proc.isRunning && Date() < nameDeadline {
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
                return (newId, p)
            }
            usleep(150_000)
        }
        log("codex direct: thread \(newId) rollout not persisted in time")
        return nil
    }

    private func findCodexBinary() -> String? {
        let candidates = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex").path,
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return nil
    }
}
