import Foundation
import CoreServices
import Darwin

import PassCore
typealias ProviderKind = PassCore.ProviderKind

final class ThreadState {
    let filePath: String
    var parsedVersion: FileVersion?
    func isCurrent() -> Bool {
        var info = stat()
        return stat(filePath, &info) == 0 && parsedVersion == FileVersion(info)
    }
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
    var firstRequest = ""
    var completedTurns = 0
    func remember(_ text: String) {
        if firstRequest.isEmpty && !HandoffDraft.injected(text) { firstRequest = String(text.prefix(1200)) }
        users.append(String(text.prefix(400)))
        if users.count > 5 { users.removeFirst(users.count - 5) }
    }
    var stepCount: Int?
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
        copy.parsedVersion = parsedVersion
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
        copy.firstRequest = firstRequest
        copy.completedTurns = completedTurns
        copy.users = users
        copy.stepCount = stepCount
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

struct FileVersion: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: UInt64
    let mtime: Date
    let ctime: Date

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = UInt64(info.st_size)
        mtime = Self.date(info.st_mtimespec)
        ctime = Self.date(info.st_ctimespec)
    }

    private static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000)
    }
}

private struct FileCheckpoint: Equatable {
    let head: Data
    let tail: Data

    init(handle: FileHandle, size: UInt64) throws {
        let count = Int(min(size, 4096))
        try handle.seek(toOffset: 0)
        head = try handle.read(upToCount: count) ?? Data()
        try handle.seek(toOffset: size - UInt64(count))
        tail = try handle.read(upToCount: count) ?? Data()
        guard head.count == count, tail.count == count else { throw CocoaError(.fileReadUnknown) }
    }
}

private struct FileCursor {
    let version: FileVersion
    let checkpoint: FileCheckpoint
    let partialLine: Data
}

private final class MonitorEventContext {
    weak var monitor: RolloutMonitor?

    init(_ monitor: RolloutMonitor) {
        self.monitor = monitor
    }
}

final class RolloutMonitor {
    static let shared = RolloutMonitor()

    let codexHome: URL
    let sessionsDir: URL
    let claudeProjectsDir: URL
    let workbuddyProjectsDir: URL
    let antigravityDB: URL?
    private let queue = DispatchQueue(label: "io.passapp.Pass.monitor", qos: .utility)

    private var cursors: [String: FileCursor] = [:]
    private var states: [String: ThreadState] = [:]
    private var titles: [String: String] = [:]
    private var indexMtime: Date = Date.distantPast
    private var lastHistoricalScan = Date.distantPast
    private var codexEventPaths: Set<String> = []
    private var scanHistoryForEvents = false
    private var eventReloadScheduled = false
    private var eventsPending = false
    private var onlyCodexAppends = true
    private var antigravitySessions: [ThreadState] = []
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
    private var reloadAgain = false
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
            workbuddyProjectsDir: home.appendingPathComponent(".workbuddy-ai/projects"),
            antigravityDB: home.appendingPathComponent(".gemini/antigravity/conversation_summaries.db"),
            disabled: Set(UserDefaults.standard.stringArray(forKey: "disabledProviders") ?? [])
        )
    }

    init(codexHome: URL, claudeProjectsDir: URL, workbuddyProjectsDir: URL, antigravityDB: URL? = nil, disabled: Set<String> = []) {
        self.disabled = disabled
        self.antigravityDB = antigravityDB
        self.codexHome = codexHome
        sessionsDir = codexHome.appendingPathComponent("sessions")
        self.claudeProjectsDir = claudeProjectsDir
        self.workbuddyProjectsDir = workbuddyProjectsDir
        if !disabled.contains("codex") { loadTitles() }
        publishedTitles = titles
    }

    deinit { stopEvents() }

    private var watching = false
    private func stopEvents() {
        if let stream = fseventStream {
            fseventStream = nil
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private var disabled: Set<String>

    func setDisabled(_ providers: Set<String>) {
        queue.async {
            guard providers != self.disabled else { return }
            self.disabled = providers
            self.codexEventPaths.removeAll()
            if self.watching {
                self.stopEvents()
                self.startFSEvents()
            }
            self.scanHistoryForEvents = true
            self.reloadLocked(searchHistory: true)
        }
    }

    func start() {
        queue.sync { watching = true; startFSEvents() }
    }

    private func startFSEvents() {
        guard fseventStream == nil else { return }
        let fm = FileManager.default
        var watch: [String] = []
        for (name, dir) in [("codex",sessionsDir), ("claude",claudeProjectsDir), ("workbuddy",workbuddyProjectsDir)] where !disabled.contains(name) {
            if fm.fileExists(atPath: dir.path) { watch.append(dir.resolvingSymlinksInPath().path) }
        }
        if watch.isEmpty && !disabled.contains("codex") { watch.append(codexHome.resolvingSymlinksInPath().path) }
        guard !watch.isEmpty else { return }
        let paths = watch as CFArray
        let eventContext = MonitorEventContext(self)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(eventContext).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                return UnsafeRawPointer(Unmanaged<MonitorEventContext>.fromOpaque(info).retain().toOpaque())
            },
            release: { info in
                if let info { Unmanaged<MonitorEventContext>.fromOpaque(info).release() }
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info,
                  let monitor = Unmanaged<MonitorEventContext>.fromOpaque(info).takeUnretainedValue().monitor else { return }
            let eventPaths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray
            let events = zip(eventPaths, UnsafeBufferPointer(start: flags, count: count)).compactMap { path, flags in
                (path as? String).map { (path: $0, flags: flags) }
            }
            monitor.receiveFileEvents(events)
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
        FSEventStreamSetDispatchQueue(stream, queue)
        if FSEventStreamStart(stream) {
            fseventStream = stream
        } else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    func receiveFileEvents(_ events: [(path: String, flags: FSEventStreamEventFlags)]) {
        queue.async { [weak self] in self?.mergeFileEvents(events) }
    }

    // Use the same root for FSEvents and enumeration, including /var aliases.
    private var resolvedSessionsPath: String {
        guard let resolved = realpath(sessionsDir.path, nil) else { return sessionsDir.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func mergeFileEvents(_ events: [(path: String, flags: FSEventStreamEventFlags)]) {
        let configuredRoot = sessionsDir.standardizedFileURL.path
        let resolvedRoot = disabled.contains("codex") ? configuredRoot : resolvedSessionsPath
        if disabled.contains("codex") { onlyCodexAppends = false }
        for (path, flags) in events where !disabled.contains("codex") {
            if flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                scanHistoryForEvents = true
            }
            guard let root = [configuredRoot, resolvedRoot].first(where: { path == $0 || path.hasPrefix($0 + "/") }) else {
                onlyCodexAppends = false
                continue
            }
            if flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 || path == root {
                scanHistoryForEvents = true
            } else if path.hasSuffix(".jsonl") {
                codexEventPaths.insert(resolvedRoot + path.dropFirst(root.count))
            } else {
                onlyCodexAppends = false
            }
        }
        eventsPending = true
        guard !eventReloadScheduled else { return }
        eventReloadScheduled = true
        queue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            self.eventReloadScheduled = false
            guard self.eventsPending else { return }
            // A queued explicit reload still performs a full reconciliation.
            if self.onlyCodexAppends && !self.scanHistoryForEvents && !self.codexEventPaths.isEmpty
                && self.lastHistoricalScan != .distantPast {
                self.reloadLocked(codexChangesOnly: true)
            } else {
                self.reload()
            }
        }
    }

    func reload() {
        let enqueue = stateLock.withLock {
            if reloadPending {
                reloadAgain = true
                return false
            }
            reloadPending = true
            return true
        }
        if enqueue { enqueueReload() }
    }

    private func enqueueReload() {
        queue.async { [weak self] in
            guard let self else { return }
            // Requests already queued are covered by this pass.
            self.stateLock.withLock { self.reloadAgain = false }
            self.reloadLocked()
            let again = self.stateLock.withLock {
                self.reloadPending = self.reloadAgain
                return self.reloadAgain
            }
            if again { self.enqueueReload() }
        }
    }

    func reloadSync() -> [ThreadState] {
        let published = queue.sync { reloadLocked(searchHistory: true) }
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
    private func reloadLocked(searchHistory: Bool = false, codexChangesOnly: Bool = false) -> [ThreadState] {
        eventsPending = false
        onlyCodexAppends = true
        if !disabled.contains("codex") { loadTitles() }
        let now = Date()
        if codexChangesOnly {
            for path in codexEventPaths { _ = refreshFile(path: path, provider: .codex, now: now) }
            codexEventPaths.removeAll()
        } else {
            if !disabled.contains("codex") { scanCodex(now: now, searchHistory: searchHistory) }
            if !disabled.contains("claude") { scanProjectDir(provider: .claude, root: claudeProjectsDir, now: now) }
            if !disabled.contains("workbuddy") { scanProjectDir(provider: .workbuddy, root: workbuddyProjectsDir, now: now) }
            antigravitySessions = disabled.contains("antigravity") ? [] : AntigravityProvider.sessions(at: antigravityDB)
        }
        let subagentParents = disabled.contains("codex") ? [:] : activeSubagents(now: now)

        // Cleanup old files.
        if now.timeIntervalSince(lastCleanup) > 600 {
            lastCleanup = now
            for (path, cur) in cursors where now.timeIntervalSince(cur.version.mtime) > 48 * 3600 {
                cursors.removeValue(forKey: path)
                states.removeValue(forKey: path)
            }
        }

        let snap = states.values.lazy.filter { s in
            if self.disabled.contains(s.provider.rawValue) { return false }
            if s.provider == .codex {
                return (s.originator == "Codex Desktop" || s.originator == "pass") && !s.sourceIsDict
            }
            return !s.isSidechain && !s.threadId.isEmpty && (s.totalTokens > 0 || s.used > 0 || s.window > 0)
        }.map { $0.detachedCopy() }
        let published = Array(snap) + antigravitySessions
        var currentTitles = disabled.contains("codex") ? [:] : titles
        for state in states.values where !disabled.contains(state.provider.rawValue) && !state.customTitle.isEmpty && currentTitles[state.threadId] == nil {
            currentTitles[state.threadId] = state.customTitle
        }
        stateLock.lock()
        publishedSnapshot = published
        publishedTitles = currentTitles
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

    private func scanCodex(now: Date, searchHistory: Bool) {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: resolvedSessionsPath, isDirectory: true)
        var paths = codexEventPaths
        codexEventPaths.removeAll()
        for (path, state) in states where state.provider == .codex {
            paths.insert(path)
        }
        // FSEvents discovers appends in old date directories between periodic scans.
        if searchHistory || scanHistoryForEvents || now.timeIntervalSince(lastHistoricalScan) >= 60 {
            scanHistoryForEvents = false
            lastHistoricalScan = now
            if let files = fm.enumerator(at: root, includingPropertiesForKeys: [], options: [.skipsHiddenFiles]) {
                for case let url as URL in files where url.pathExtension == "jsonl" {
                    paths.insert(url.path)
                }
            }
        } else {
            let cal = Calendar.current
            for off in 0...2 {
                guard let date = cal.date(byAdding: .day, value: -off, to: now) else { continue }
                let parts = cal.dateComponents([.year, .month, .day], from: date)
                guard let y = parts.year, let m = parts.month, let d = parts.day else { continue }
                let dir = root.appendingPathComponent(String(format: "%04d/%02d/%02d", y, m, d))
                paths.formUnion(sessionPaths(in: dir))
            }
        }

        for path in paths { _ = refreshFile(path: path, provider: .codex, now: now) }
    }

    private func activeSubagents(now: Date) -> [String: Date] {
        var activeSubagentParents: [String: Date] = [:]
        for (path, state) in states where state.provider == .codex {
            guard state.originator == "Codex Desktop", state.sourceIsDict,
                  let parent = state.parentId, let mtime = cursors[path]?.version.mtime,
                  now.timeIntervalSince(mtime) < 150 else { continue }
            activeSubagentParents[parent] = max(activeSubagentParents[parent] ?? .distantPast, mtime)
        }
        return activeSubagentParents
    }

    // MARK: - Claude Code / WorkBuddy (flat <projects>/<project>/<session>.jsonl)

    private func sessionPaths(in dir: URL) -> [String] {
        let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [], options: [.skipsHiddenFiles])
        return (files ?? []).filter { $0.pathExtension == "jsonl" }.map(\.path)
    }

    private func scanProjectDir(provider: ProviderKind, root: URL, now: Date) {
        let fm = FileManager.default
        let projects = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
        var paths = Set(states.values.lazy.filter { $0.provider == provider }.map(\.filePath))
        for proj in projects {
            let values = try? proj.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isDirectory != true {
                // Preserve linked project directories.
                var isDir: ObjCBool = false
                guard values?.isSymbolicLink == true,
                      fm.fileExists(atPath: proj.path, isDirectory: &isDir), isDir.boolValue else { continue }
            }
            paths.formUnion(sessionPaths(in: proj))
        }
        for path in paths { _ = refreshFile(path: path, provider: provider, now: now) }
    }

    private func removeFile(at path: String) {
        cursors.removeValue(forKey: path)
        states.removeValue(forKey: path)
    }

    private func refreshFile(path: String, provider: ProviderKind, now: Date) -> ThreadState? {
        var info = stat()
        guard stat(path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { removeFile(at: path) }
            return nil
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            removeFile(at: path)
            return nil
        }
        let version = FileVersion(info)
        guard now.timeIntervalSince(version.mtime) <= 24 * 3600 else { return nil }
        let existing = states[path]
        let previous = cursors[path]
        if existing?.provider == provider, previous?.version == version { return existing }

        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        // The path may have changed between stat and open.
        guard fstat(handle.fileDescriptor, &info) == 0,
              info.st_dev == version.device, info.st_ino == version.inode,
              UInt64(info.st_size) >= version.size else { return nil }

        do {
            var offset: UInt64 = 0
            var partial = Data()
            let state: ThreadState
            if let previous, let existing, existing.provider == provider,
               previous.version.device == version.device, previous.version.inode == version.inode,
               version.size > previous.version.size,
               try FileCheckpoint(handle: handle, size: previous.version.size) == previous.checkpoint {
                offset = previous.version.size
                partial = previous.partialLine
                state = existing.detachedCopy()
            } else {
                // Replay a truncated, replaced or rewritten file from an empty state.
                state = ThreadState(filePath: path)
                state.provider = provider
                if provider != .codex {
                    state.threadId = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                }
            }
            let checkpoint = try FileCheckpoint(handle: handle, size: version.size)
            try parseNewLines(handle: handle, from: offset, through: version.size, state: state, partial: &partial)
            guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
            if FileVersion(info) != version {
                // Accept a concurrent append when this version's checkpoints still match.
                guard UInt64(info.st_size) > version.size,
                      try FileCheckpoint(handle: handle, size: version.size) == checkpoint else { return nil }
            }
            if state.lastActivity == .distantPast { state.lastActivity = version.mtime }
            state.parsedVersion = partial.isEmpty ? version : nil
            cursors[path] = FileCursor(version: version, checkpoint: checkpoint, partialLine: partial)
            states[path] = state
            return state
        } catch {
            // Keep state and cursor paired so a retry never counts the same rows twice.
            return nil
        }
    }

    // MARK: - Line parsing

    private func parseNewLines(handle: FileHandle, from offset: UInt64, through size: UInt64,
                               state: ThreadState, partial: inout Data) throws {
        try handle.seek(toOffset: offset)
        var remaining = size - offset
        while remaining > 0 {
            try autoreleasepool {
                let count = Int(min(remaining, 256 * 1024))
                guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else {
                    throw CocoaError(.fileReadUnknown)
                }
                // Only the last valid ISO timestamp in file order survives a batch.
                // Bound candidates to this chunk and keep the previous date on malformed input.
                var timestamps: [String] = []
                chunk.withUnsafeBytes { bytes in
                    guard let start = bytes.baseAddress else { return }
                    var index = 0
                    while index < bytes.count {
                        guard let newline = memchr(start + index, 0x0A, bytes.count - index) else {
                            partial.append(chunk[index...])
                            break
                        }
                        let end = start.distance(to: UnsafeRawPointer(newline))
                        if !partial.isEmpty {
                            partial.append(chunk[index..<end])
                            applyLine(partial, to: state, timestamps: &timestamps)
                            partial = Data()
                        } else if index < end {
                            applyLine(chunk[index..<end], to: state, timestamps: &timestamps)
                        }
                        index = end + 1
                    }
                }
                for timestamp in timestamps.reversed() {
                    if let date = parseISO(timestamp) {
                        state.lastActivity = date
                        break
                    }
                }
                remaining -= UInt64(chunk.count)
            }
        }
    }

    private func applyLine(_ line: Data, to state: ThreadState, timestamps: inout [String]) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        switch state.provider {
        case .codex:
            guard let type = obj["type"] as? String else { return }
            if let ts = obj["timestamp"] as? String { timestamps.append(ts) }
            applyCodex(type: type, obj: obj, to: state)
        case .claude:
            if let ts = obj["timestamp"] as? String { timestamps.append(ts) }
            applyClaude(obj: obj, to: state)
        case .workbuddy: applyWorkBuddy(obj: obj, to: state)
        case .antigravity, .zcode: break
        }
    }

    // MARK: Codex parser

    private func applyCodex(type: String, obj: [String: Any], to state: ThreadState) {
        let payload = obj["payload"] as? [String: Any] ?? [:]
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
                state.completedTurns += 1
                state.lastEvent = "task_complete"
                if let msg = payload["last_agent_message"] as? String, !msg.isEmpty {
                    state.lastAssistant = msg
                    if msg.contains("::created-thread") {
                        state.createdThread = true
                        state.handoffDone = true
                    }
                }
            case "turn_aborted":
                state.lastEvent = "turn_aborted"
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
                        state.remember(t)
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
            state.remember(t)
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
                state.completedTurns += 1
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
                state.completedTurns += 1
                state.lastEvent = "task_complete"
            } else if role == "user" {
                let t = cleanWBUserText(wbText(obj["content"]))
                guard !t.isEmpty else { return }
                state.remember(t)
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
