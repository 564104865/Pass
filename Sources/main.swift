import AppKit

if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--migrate-from" {
    let domain = CommandLine.arguments[2]
    guard domain.hasSuffix(".pass"), let values = UserDefaults.standard.persistentDomain(forName: domain) else { exit(1) }
    guard let target = Bundle.main.bundleIdentifier else { exit(1) }
    Privacy.migrate(values, into: .standard, domain: target)
    exit(UserDefaults.standard.synchronize() ? 0 : 1)
}

if CommandLine.arguments.contains("--dump") {
    let snap = RolloutMonitor.shared.reloadSync().sorted { $0.lastActivity > $1.lastActivity }
    let f = ISO8601DateFormatter()
    for t in snap.prefix(10) {
        let pct = t.window > 0 ? Double(t.used) / Double(t.window) * 100 : 0
        print("\(t.provider.rawValue) | \(f.string(from: t.lastActivity)) | used=\(t.used) window=\(t.window) pct=\(pct.rounded())% | total=\(t.totalTokens) requests=\(t.requests) compactions=\(t.compactions)")
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
