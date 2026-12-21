import Foundation
import CoreServices

enum ProviderKind: String {
    case codex = "codex"
    case claude = "claude"
    case workbuddy = "workbuddy"
    case zcode = "zcode"

    var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .workbuddy: return "WorkBuddy"
        case .zcode: return "ZCode"
        }
    }

    /// Only Codex Desktop exposes a CLI to inject a message into an open thread.
    var supportsAutoInject: Bool { self == .codex }

    var supportsAutoHandoff: Bool { self != .zcode }

    var handoffDescription: String {
        switch self {
        case .codex: return "通过 Codex 队列投递指令"
        case .claude: return "通过 Claude Code 后台执行"
        case .workbuddy: return "打开客户端，需手动发送"
        case .zcode: return "复制交接指令到剪贴板"
        }
    }
}

final class ThreadState {
    let filePath: String
    var provider: ProviderKind = .codex
    var threadId: String = ""
    var originator: String = ""
    var sourceIsDict: Bool = false
    var parentId: String? = nil
    var isDesktopMain: Bool = false
    var isSidechain: Bool = false
    var cwd: String = ""
    var model: String = ""
    var window: Int = 0
    var used: Int = 0
    var totalTokens: Int = 0
    var requests: Int = 0
    var compactions: Int = 0
    var lastEvent: String = ""
    var lastAssistant: String = ""
    var users: [String] = []
    var customTitle: String = ""
    var createdThread: Bool = false
    var lastActivity: Date = Date.distantPast
    var handoffDone: Bool = false
    var snoozeUntilPct: Double = 0
    var snoozeUntilTotal: Int = 0
    var triggeredAt: Date? = nil
    var triggering: Bool = false

    init(filePath: String) {
        self.filePath = filePath
    }

    func detachedCopy() -> ThreadState {
        let copy = ThreadState(filePath: filePath)
        copy.provider = provider
        copy.threadId = threadId
        copy.originator = originator
        copy.sourceIsDict = sourceIsDict
        copy.parentId = parentId
        copy.isDesktopMain = isDesktopMain
        copy.isSidechain = isSidechain
        copy.cwd = cwd
        copy.model = model
        copy.window = window
        copy.used = used
        copy.totalTokens = totalTokens
        copy.requests = requests
        copy.compactions = compactions
        copy.lastEvent = lastEvent
        copy.lastAssistant = lastAssistant
        copy.users = users
        copy.customTitle = customTitle
        copy.createdThread = createdThread
        copy.lastActivity = lastActivity
        copy.handoffDone = handoffDone
        copy.snoozeUntilPct = snoozeUntilPct
        copy.snoozeUntilTotal = snoozeUntilTotal
        copy.triggeredAt = triggeredAt
        copy.triggering = triggering
        return copy
    }
}

private struct FileCursor {
    var offset: UInt64 = 0
    var size: UInt64 = 0
    var mtime: Date = Date.distantPast
    var needsHeadMeta = false
}

final class RolloutMonitor {
    static let shared = RolloutMonitor()

    let codexHome: URL
    let sessionsDir: URL
    let claudeProjectsDir: URL
    let workbuddyProjectsDir: URL
    private let queue = DispatchQueue(label: "io.passapp.Pass.monitor", qos: .utility)

    private var cursors: [String: FileCursor] = [:]
    private var states: [String: ThreadState] = [:]
    private var titles: [String: String] = [:]
    private var indexMtime: Date = Date.distantPast
    private var lastCleanup: Date = Date.distantPast
    private var fseventStream: FSEventStreamRef?
    private let fractionalISOFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private let isoFormatter = ISO8601DateFormatter()

    // Register and invoke the update handler on the main thread.
    var onUpdate: (([ThreadState]) -> Void)?

    // Coalescing: at most one reload queued/running and one UI refresh scheduled,
    // so a 1s tick plus bursts of FSEvents can never flood the queue.
    private let stateLock = NSLock()
    private var reloadPending = false
    private var updateScheduled = false
    // Published copies are read-only within the monitor. Each consumer gets its own copy.
    private var publishedSnapshot: [ThreadState] = []
    private var publishedTitles: [String: String] = [:]
    private var publishedSubagentParents: [String: Date] = [:]

    var snapshot: [ThreadState] {
        let published = stateLock.withLock { publishedSnapshot }
        return published.map { $0.detachedCopy() }
    }

    private convenience init() {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        let codexHome: URL
        if let custom = env["CODEX_HOME"], !custom.isEmpty {
            codexHome = URL(fileURLWithPath: custom)
        } else {
            codexHome = home.appendingPathComponent(".codex")
        }
        self.init(
            codexHome: codexHome,
            claudeProjectsDir: home.appendingPathComponent(".claude/projects"),
            workbuddyProjectsDir: home.appendingPathComponent(".workbuddy-ai/projects")
        )
    }

    init(codexHome: URL, claudeProjectsDir: URL, workbuddyProjectsDir: URL) {
        self.codexHome = codexHome
        sessionsDir = codexHome.appendingPathComponent("sessions")
        self.claudeProjectsDir = claudeProjectsDir
        self.workbuddyProjectsDir = workbuddyProjectsDir
        loadTitles()
        publishedTitles = titles
    }

    func start() {
        startFSEvents()
    }

    private func startFSEvents() {
        let fm = FileManager.default
        var watch: [String] = []
        for dir in [sessionsDir, claudeProjectsDir, workbuddyProjectsDir] {
            if fm.fileExists(atPath: dir.path) { watch.append(dir.path) }
        }
        if watch.isEmpty { watch.append(codexHome.path) }
        let paths = watch as CFArray
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info = info else { return }
            let monitor = Unmanaged<RolloutMonitor>.fromOpaque(info).takeUnretainedValue()
            monitor.queue.asyncAfter(deadline: .now() + 0.35) {
                monitor.reload()
            }
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes)
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            paths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.4,
            flags
        ) else { return }
        fseventStream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    func reload() {
        stateLock.lock()
        if reloadPending {
            stateLock.unlock()
            return
        }
        reloadPending = true
        stateLock.unlock()
        queue.async { [weak self] in
            guard let self = self else { return }
            self.reloadLocked()
            self.stateLock.lock()
            self.reloadPending = false
            self.stateLock.unlock()
        }
    }

    func reloadSync() -> [ThreadState] {
        let published = queue.sync { reloadLocked() }
        return published.map { $0.detachedCopy() }
    }

    private func loadTitles() {
        let idx = codexHome.appendingPathComponent("session_index.jsonl")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: idx.path),
              let m = attrs[.modificationDate] as? Date else { return }
        if m == indexMtime { return }
        guard let data = try? Data(contentsOf: idx),
              let text = String(data: data, encoding: .utf8) else { return }
        var map: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let d = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let id = obj["id"] as? String,
                  let name = obj["thread_name"] as? String else { continue }
            map[id] = name
        }
        titles = map
        indexMtime = m
    }

    func title(for threadId: String) -> String {
        stateLock.withLock { publishedTitles[threadId] ?? "" }
    }

    @discardableResult
    private func reloadLocked() -> [ThreadState] {
        loadTitles()
        let now = Date()
        let subagentParents = scanCodex(now: now)
        scanProjectDir(provider: .claude, root: claudeProjectsDir, now: now)
        scanProjectDir(provider: .workbuddy, root: workbuddyProjectsDir, now: now)

        // Cleanup old files.
        if now.timeIntervalSince(lastCleanup) > 600 {
            lastCleanup = now
            for (path, cur) in cursors where now.timeIntervalSince(cur.mtime) > 48 * 3600 {
                cursors.removeValue(forKey: path)
                states.removeValue(forKey: path)
            }
        }

        let snap = states.values.lazy.filter { s in
            if s.provider == .codex {
                return (s.originator == "Codex Desktop" || s.originator == "pass") && !s.sourceIsDict
            }
            return !s.isSidechain && !s.threadId.isEmpty && (s.used > 0 || s.window > 0)
        }.map { $0.detachedCopy() }
        let published = Array(snap)
        stateLock.lock()
        publishedSnapshot = published
        publishedTitles = titles
        publishedSubagentParents = subagentParents
        let needSchedule = !updateScheduled
        if needSchedule { updateScheduled = true }
        stateLock.unlock()
        if needSchedule {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let published = self.stateLock.withLock {
                    self.updateScheduled = false
                    return self.publishedSnapshot
                }
                self.onUpdate?(published.map { $0.detachedCopy() })
            }
        }
        return published
    }

    // MARK: - Codex (nested sessions/YYYY/MM/DD/*.jsonl)

    private func scanCodex(now: Date) -> [String: Date] {
        var recentDirs: [URL] = []
        let cal = Calendar.current
        for off in 0...2 {
            if let d = cal.date(byAdding: .day, value: -off, to: now) {
                let comps = cal.dateComponents([.year, .month, .day], from: d)
                if let y = comps.year, let mo = comps.month, let da = comps.day {
                    let dir = sessionsDir.appendingPathComponent(String(format: "%04d/%02d/%02d", y, mo, da))
                    if FileManager.default.fileExists(atPath: dir.path) {
                        recentDirs.append(dir)
                    }
                }
            }
        }

        var activeSubagentParents: [String: Date] = [:]

        for dir in recentDirs {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { continue }
            for url in files where url.pathExtension == "jsonl" {
                let path = url.path
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let mtime = values?.contentModificationDate ?? Date.distantPast
                let size = UInt64(values?.fileSize ?? 0)
                // Skip files untouched for more than 24h unless we already track them recently.
                if now.timeIntervalSince(mtime) > 24 * 3600 { continue }

                var cursor = cursors[path] ?? FileCursor()
                let state: ThreadState
                if let existing = states[path], size >= max(cursor.size, cursor.offset) {
                    state = existing
                } else {
                    // File was truncated or replaced.
                    cursor = FileCursor()
                    state = ThreadState(filePath: path)
                }
                if (size != cursor.size || mtime != cursor.mtime),
                   parseNewLines(url: url, state: state, cursor: &cursor) {
                    cursor.size = size
                    cursor.mtime = mtime
                    cursors[path] = cursor
                    states[path] = state
                }
                if state.lastActivity == Date.distantPast {
                    state.lastActivity = mtime
                }
                // Subagent metadata: track active subagents per parent.
                if state.originator == "Codex Desktop", state.sourceIsDict {
                    if let parent = state.parentId, now.timeIntervalSince(mtime) < 150 {
                        activeSubagentParents[parent] = max(activeSubagentParents[parent] ?? .distantPast, mtime)
                    }
                }
            }
        }
        return activeSubagentParents
    }

    // MARK: - Claude Code / WorkBuddy (flat <projects>/<project>/<session>.jsonl)

    private func scanProjectDir(provider: ProviderKind, root: URL, now: Date) {
        let fm = FileManager.default
        guard let projects = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) else { return }
        for proj in projects {
            let values = try? proj.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isDirectory != true {
                // Preserve linked project directories.
                var isDir: ObjCBool = false
                guard values?.isSymbolicLink == true,
                      fm.fileExists(atPath: proj.path, isDirectory: &isDir), isDir.boolValue else { continue }
            }
            guard let files = try? fm.contentsOfDirectory(at: proj, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { continue }
            for url in files where url.pathExtension == "jsonl" {
                let path = url.path
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let mtime = values?.contentModificationDate ?? Date.distantPast
                let size = UInt64(values?.fileSize ?? 0)
                if now.timeIntervalSince(mtime) > 24 * 3600 { continue }

                func freshState() -> ThreadState {
                    let s = ThreadState(filePath: path)
                    s.provider = provider
                    s.threadId = url.deletingPathExtension().lastPathComponent
                    return s
                }
                var cursor = cursors[path] ?? FileCursor()
                var state = states[path] ?? freshState()
                if state.provider != provider || size < max(cursor.size, cursor.offset) {
                    cursor = FileCursor()
                    state = freshState()
                }
                if cursor.offset == 0 && size > 4_000_000 {
                    // Large session logs: only read the tail on first load (keeps startup fast; current context lives at the end).
                    cursor.offset = size - 2_000_000
                    cursor.needsHeadMeta = true
                }
                if size != cursor.size || mtime != cursor.mtime {
                    guard parseNewLines(url: url, state: state, cursor: &cursor) else { continue }
                    cursor.size = size
                    cursor.mtime = mtime
                }
                if state.lastActivity == Date.distantPast {
                    state.lastActivity = mtime
                }
                if cursor.needsHeadMeta {
                    cursor.needsHeadMeta = state.customTitle.isEmpty && !loadHeadMeta(url: url, state: state)
                }
                cursors[path] = cursor
                states[path] = state
                if !state.customTitle.isEmpty && titles[state.threadId] == nil {
                    titles[state.threadId] = state.customTitle
                }
            }
        }
    }

    /// Reads only the first 256 KB to recover title metadata that lives at the top of the log
    /// (needed when the initial cursor starts from the tail of a very large file).
    private func loadHeadMeta(url: URL, state: ThreadState) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: 262_144) else { return false }
        guard let lastNewline = data.lastIndex(of: 0x0A) else { return true }
        for slice in data[..<lastNewline].split(separator: 0x0A) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(slice)) as? [String: Any] else { continue }
            if state.provider == .workbuddy, (obj["type"] as? String) == "ai-title", let t = obj["aiTitle"] as? String, !t.isEmpty {
                state.customTitle = t
                titles[state.threadId] = t
                return true
            }
            if state.provider == .claude, (obj["type"] as? String) == "user", (obj["isSidechain"] as? Bool) != true, (obj["isMeta"] as? Bool) != true {
                let t = claudeText(obj["message"]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && !t.hasPrefix("<") && !t.hasPrefix("[Request interrupted") && !t.hasPrefix("Caveat:") {
                    state.customTitle = String(t.prefix(40))
                    titles[state.threadId] = state.customTitle
                    return true
                }
            }
        }
        return true
    }

    // MARK: - Line parsing

    private func parseNewLines(url: URL, state: ThreadState, cursor: inout FileCursor) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: cursor.offset)
        } catch { return false }
        let data: Data
        do {
            guard let bytes = try fh.readToEnd() else { return true }
            data = bytes
        } catch { return false }
        // Process only complete lines; leave partial trailing line for next read.
        let lastNewline = data.lastIndex(of: 0x0A)
        guard let lastNL = lastNewline else { return true }
        let processLen = data.distance(from: data.startIndex, to: lastNL) + 1
        let chunk = data.prefix(processLen)
        let lines = chunk.split(separator: 0x0A)
        for lineSlice in lines {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(lineSlice)) as? [String: Any] else { continue }
            switch state.provider {
            case .codex: applyCodex(obj: obj, to: state)
            case .claude: applyClaude(obj: obj, to: state)
            case .workbuddy: applyWorkBuddy(obj: obj, to: state)
            case .zcode: break
            }
        }
        cursor.offset += UInt64(processLen)
        return true
    }

    // MARK: Codex parser

    private func applyCodex(obj: [String: Any], to state: ThreadState) {
        guard let type = obj["type"] as? String else { return }
        let payload = obj["payload"] as? [String: Any] ?? [:]
        if let ts = obj["timestamp"] as? String {
            state.lastActivity = parseISO(ts) ?? state.lastActivity
        }
        switch type {
        case "session_meta":
            state.threadId = (payload["id"] as? String) ?? (payload["session_id"] as? String) ?? state.threadId
            state.originator = (payload["originator"] as? String) ?? state.originator
            if let src = payload["source"] {
                if let srcDict = src as? [String: Any] {
                    state.sourceIsDict = true
                    if let sub = srcDict["subagent"] as? [String: Any],
                       let spawn = sub["thread_spawn"] as? [String: Any],
                       let parent = spawn["parent_thread_id"] as? String {
                        state.parentId = parent
                    }
                } else if let s = src as? String {
                    state.sourceIsDict = false
                    state.isDesktopMain = ((state.originator == "Codex Desktop" || state.originator == "pass") && s == "vscode")
                }
            }
            state.cwd = (payload["cwd"] as? String) ?? state.cwd
        case "turn_context":
            if let m = payload["model"] as? String, !m.isEmpty {
                state.model = m
            }
        case "token_usage_record":
            state.requests += 1
        case "event_msg":
            guard let ptype = payload["type"] as? String else { return }
            switch ptype {
            case "token_count":
                if let info = payload["info"] as? [String: Any] {
                    if let lu = info["last_token_usage"] as? [String: Any] {
                        if let inp = lu["input_tokens"] as? Int { state.used = inp }
                    }
                    if let win = info["model_context_window"] as? Int, win > 0 {
                        state.window = win
                    }
                    if let tu = info["total_token_usage"] as? [String: Any], let tot = tu["total_tokens"] as? Int {
                        state.totalTokens = max(state.totalTokens, tot)
                    }
                }
            case "task_started":
                state.lastEvent = "task_started"
            case "task_complete":
                state.lastEvent = "task_complete"
                if let msg = payload["last_agent_message"] as? String, !msg.isEmpty {
                    state.lastAssistant = msg
                    if msg.contains("::created-thread") {
                        state.createdThread = true
                        state.handoffDone = true
                    }
                }
            case "turn_aborted":
                // User interrupted the turn: treat as idle again so it can be handed off later.
                state.lastEvent = "task_complete"
            case "context_compacted", "compacted":
                state.compactions += 1
            default:
                break
            }
        case "response_item":
            guard let ptype = payload["type"] as? String else { return }
            if ptype == "message", let role = payload["role"] as? String, role == "assistant" || role == "user" {
                let text = extractText(payload["content"])
                if role == "assistant" {
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        state.lastAssistant = text
                    }
                    if text.contains("::created-thread") {
                        state.createdThread = true
                        state.handoffDone = true
                    }
                } else if role == "user" {
                    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let skip = t.isEmpty || t.hasPrefix("# AGENTS.md") || t.hasPrefix("<environment_context>") || t.hasPrefix("<subagent_notification>") || t.hasPrefix("<skill>") || t.hasPrefix("This is an app-generated request") || t.hasPrefix("<permissions instructions>") || t.hasPrefix("<hook_prompt") || t.hasPrefix("<turn_aborted>")
                    if !skip {
                        state.users.append(String(t.prefix(400)))
                        if state.users.count > 5 { state.users.removeFirst(state.users.count - 5) }
                    }
                }
            }
        default:
            break
        }
    }

    // MARK: Claude Code parser

    private func claudeText(_ message: Any?) -> String {
        guard let msg = message as? [String: Any] else { return "" }
        let content = msg["content"]
        if let s = content as? String { return s }
        if let arr = content as? [[String: Any]] {
            return arr.compactMap { item -> String? in
                guard (item["type"] as? String) == "text" else { return nil }
                return item["text"] as? String
            }.joined(separator: "\n")
        }
        return ""
    }

    private func applyClaude(obj: [String: Any], to state: ThreadState) {
        if let ts = obj["timestamp"] as? String, let d = parseISO(ts) {
            state.lastActivity = d
        }
        if (obj["isSidechain"] as? Bool) == true { return }
        if let cwd = obj["cwd"] as? String, !cwd.isEmpty { state.cwd = cwd }
        if let sid = obj["sessionId"] as? String, !sid.isEmpty { state.threadId = sid }
        let type = obj["type"] as? String ?? ""
        switch type {
        case "user":
            guard (obj["isMeta"] as? Bool) != true else { return }
            let t = claudeText(obj["message"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            if t.hasPrefix("<") || t.hasPrefix("[Request interrupted") || t.hasPrefix("Caveat:") { return }
            state.users.append(String(t.prefix(400)))
            if state.users.count > 5 { state.users.removeFirst(state.users.count - 5) }
            if state.customTitle.isEmpty { state.customTitle = String(t.prefix(40)) }
            // A new user turn started: defer handoff until the assistant finishes replying.
            state.lastEvent = "task_started"
        case "assistant":
            let msg = obj["message"] as? [String: Any] ?? [:]
            if let m = msg["model"] as? String, !m.isEmpty, m != state.model {
                state.model = m
                state.window = RolloutMonitor.windowForClaude(model: m)
            }
            if let usage = msg["usage"] as? [String: Any] {
                let inp = usage["input_tokens"] as? Int ?? 0
                let cr = usage["cache_read_input_tokens"] as? Int ?? 0
                let cc = usage["cache_creation_input_tokens"] as? Int ?? 0
                let out = usage["output_tokens"] as? Int ?? 0
                let ctx = inp + cr + cc
                if ctx > 0 { state.used = ctx }
                state.totalTokens += ctx + out
                state.requests += 1
            }
            let text = claudeText(msg)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                state.lastAssistant = text
            }
            let stop = msg["stop_reason"] as? String ?? ""
            if stop == "tool_use" || stop == "pause_turn" {
                state.lastEvent = "task_started"
            } else if !stop.isEmpty {
                state.lastEvent = "task_complete"
            }
        case "system":
            if (obj["subtype"] as? String) == "compact_boundary" { state.compactions += 1 }
        default:
            break
        }
    }

    // MARK: WorkBuddy parser

    private func wbText(_ content: Any?) -> String {
        if let s = content as? String { return s }
        if let arr = content as? [[String: Any]] {
            return arr.compactMap { item -> String? in
                let t = item["type"] as? String
                if t == "text" || t == "input_text" || t == "output_text" { return item["text"] as? String }
                return nil
            }.joined(separator: "\n")
        }
        return ""
    }

    private func cleanWBUserText(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = t.range(of: "<user_query>") {
            let after = t[r.upperBound...]
            if let end = after.range(of: "</user_query>") {
                t = String(after[..<end.lowerBound])
            } else {
                t = String(after)
            }
        }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("<") || t.hasPrefix("This is an app-generated request") { return "" }
        return t
    }

    private func applyWorkBuddy(obj: [String: Any], to state: ThreadState) {
        if let ts = obj["timestamp"] as? Double {
            state.lastActivity = Date(timeIntervalSince1970: ts / 1000.0)
        } else if let ts = obj["timestamp"] as? Int {
            state.lastActivity = Date(timeIntervalSince1970: Double(ts) / 1000.0)
        }
        let type = obj["type"] as? String ?? ""
        switch type {
        case "context-usage":
            if let ct = obj["contextTokens"] as? Int, ct > 0 { state.used = ct }
            if let cwd = obj["cwd"] as? String, !cwd.isEmpty { state.cwd = cwd }
            if state.window == 0 { state.window = RolloutMonitor.windowForWorkBuddy(model: state.model) }
        case "ai-title":
            if let t = obj["aiTitle"] as? String, !t.isEmpty {
                state.customTitle = t
                titles[state.threadId] = t
            }
            if let cwd = obj["cwd"] as? String, !cwd.isEmpty, state.cwd.isEmpty { state.cwd = cwd }
            if let sid = obj["sessionId"] as? String, !sid.isEmpty { state.threadId = sid }
        case "message":
            let role = obj["role"] as? String ?? ""
            if role == "assistant" {
                let pd = obj["providerData"] as? [String: Any] ?? [:]
                if let m = pd["model"] as? String, !m.isEmpty, m != state.model {
                    state.model = m
                    state.window = RolloutMonitor.windowForWorkBuddy(model: m)
                }
                if let ru = pd["rawUsage"] as? [String: Any] {
                    if let pt = ru["prompt_tokens"] as? Int, pt > 0 { state.used = pt }
                    if let tt = ru["total_tokens"] as? Int { state.totalTokens += tt }
                    state.requests += 1
                }
                let text = wbText(obj["content"])
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    state.lastAssistant = text
                }
                state.lastEvent = "task_complete"
            } else if role == "user" {
                let t = cleanWBUserText(wbText(obj["content"]))
                guard !t.isEmpty else { return }
                state.users.append(String(t.prefix(400)))
                if state.users.count > 5 { state.users.removeFirst(state.users.count - 5) }
                if state.customTitle.isEmpty { state.customTitle = String(t.prefix(40)) }
                state.lastEvent = "task_started"
            }
        case "reasoning", "function_call":
            state.lastEvent = "task_started"
        default:
            break
        }
    }

    // MARK: - Context window heuristics

    static func windowForClaude(model: String) -> Int {
        let m = model.lowercased()
        if m.contains("[1m]") || m.contains("1m]") || m.contains("context-1m") { return 1_000_000 }
        if m.contains("deepseek") || m.contains("gpt-") || m.contains("gemini") { return 1_000_000 }
        return 200_000
    }

    static func windowForWorkBuddy(model: String) -> Int {
        let m = model.lowercased()
        if m.contains("deepseek") { return 1_000_000 }
        if m.contains("[1m]") || m.contains("1m]") { return 1_000_000 }
        if m.contains("claude") { return 200_000 }
        if m.contains("gpt-") { return 400_000 }
        return 200_000
    }

    // MARK: - Misc helpers

    private func extractText(_ content: Any?) -> String {
        if let s = content as? String { return s }
        if let arr = content as? [[String: Any]] {
            return arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        return ""
    }

    private func parseISO(_ s: String) -> Date? {
        fractionalISOFormatter.date(from: s) ?? isoFormatter.date(from: s)
    }

    func isSubagentActive(parentId: String) -> Bool {
        guard let t = stateLock.withLock({ publishedSubagentParents[parentId] }) else { return false }
        return Date().timeIntervalSince(t) < 150
    }
}
