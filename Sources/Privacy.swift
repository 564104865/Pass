import Foundation

enum Privacy {
    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Pass")
    static let logURL = root.appendingPathComponent("diagnostics/Pass.log")
    static let history = "shareHistory"
    static let project = "projectSummary"
    static let retention = "retentionDays"

    static func migrate(_ old: [String: Any], into defaults: UserDefaults, domain: String) {
        let keys = [Prefs.triggerMode, Prefs.remainingPctThreshold, Prefs.remainingThreshold,
                    Prefs.totalTokensThreshold, Prefs.displayMode, Prefs.statusSource,
                    Prefs.handoffStrategy, Prefs.codexHandoffVia, Prefs.archivedSessions,
                    Prefs.messageTemplate, Prefs.generateSummary, Prefs.snoozeStepPct,
                    Prefs.paused, Prefs.migratedV2, "pendingDeliveries"]
        let existing = defaults.persistentDomain(forName: domain) ?? [:]
        for key in keys where existing[key] == nil {
            if let value = old[key] { defaults.set(value, forKey: key) }
        }
    }

    // Log only fixed event names. CLI output, paths and conversation text stay in memory.
    static func event(_ message: String) -> String {
        let known = ["app started", "app terminated", "handoff start", "handoff success",
                     "handoff fallback", "handoff postponed", "codex direct", "codex queue",
                     "claude", "workbuddy", "notification auth", "notify failed", "log opened",
                     "write summary failed", "login item update failed", "thread"]
        return known.first { message.hasPrefix($0) } ?? "diagnostic"
    }

    static func write(_ text: String, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        guard dir.standardizedFileURL.path == dir.resolvingSymlinksInPath().path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let fd = open(url.path, O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(text.utf8))
    }

    static func appendLog(_ message: String, at url: URL = logURL, limit: Int = 512 * 1024) throws {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(event(message))\n"
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return try write(line, to: url) }
        let fd = open(url.path, O_WRONLY | O_APPEND | O_NOFOLLOW)
        guard fd >= 0 else { return }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        if try file.seekToEnd() + UInt64(line.utf8.count) > UInt64(limit) {
            try file.truncate(atOffset: 0)
        }
        try file.write(contentsOf: Data(line.utf8))
    }

    static func expire(in dir: URL, days: Int, now: Date = Date()) {
        guard [7, 30, 90].contains(days),
              dir.standardizedFileURL.path == dir.resolvingSymlinksInPath().path,
              let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }
        for url in urls where url.pathExtension == "md" && url.lastPathComponent.hasPrefix("handoff-") {
            guard UUID(uuidString: String(url.deletingPathExtension().lastPathComponent.dropFirst(8))) != nil,
                  let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  info.isRegularFile == true, info.isSymbolicLink != true, let date = info.contentModificationDate,
                  now.timeIntervalSince(date) > Double(days) * 86400 else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }
}
