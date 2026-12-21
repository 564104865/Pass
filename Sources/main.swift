import AppKit

if CommandLine.arguments.contains("--dump") {
    let snap = RolloutMonitor.shared.reloadSync().sorted { $0.lastActivity > $1.lastActivity }
    let f = ISO8601DateFormatter()
    for t in snap.prefix(10) {
        let pct = t.window > 0 ? Double(t.used) / Double(t.window) * 100 : 0
        let title = RolloutMonitor.shared.title(for: t.threadId)
        print(String(format: "%@ | %@ | %@ | model=%@ | used=%d win=%d pct=%.1f%% | total=%d req=%d comp=%d | last=%@ | done=%@ | title=%@",
                     t.provider.rawValue + ":" + String(t.threadId.prefix(8)), f.string(from: t.lastActivity), t.filePath,
                     t.model, t.used, t.window, pct, t.totalTokens, t.requests, t.compactions,
                     t.lastEvent, (t.handoffDone || t.createdThread) ? "1" : "0", title))
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
