import AppKit
import SwiftUI

final class DashboardWindow: NSObject, NSWindowDelegate {
    let model = DashboardModel()
    let shortcut = DashboardShortcut()
    private var window: NSWindow?
    private var checking = false
    var visible: Bool { window?.isVisible == true }

    func show() {
        if window == nil {
            let controller = NSHostingController(rootView: DashboardView(model: model))
            let panel = NSWindow(contentViewController: controller)
            panel.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            panel.isReleasedWhenClosed = false
            panel.setContentSize(NSSize(width: 1130, height: 710))
            panel.contentMinSize = NSSize(width: 1000, height: 620)
            panel.setFrameAutosaveName("PassDashboard")
            panel.delegate = self
            panel.center()
            window = panel
        }
        updateTitle()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func updateTitle() {
        window?.title = model.text("Pass · 会话管理中心", "Pass · Session Center")
    }

    func windowWillClose(_ notification: Notification) {
        // Drop the dashboard's snapshot, search state and preview data on close.
        window = nil
        model.rows = []
        model.history = []
        model.notice = ""
        model.releasePage = nil
    }

    func toggleShortcut() {
        if shortcut.enabled { shortcut.disable() }
        else if !shortcut.enable() { reportConflict() }
        UserDefaults.standard.set(shortcut.enabled, forKey: "dashboardShortcut")
    }

    func reportConflict() {
        let alert = NSAlert()
        alert.messageText = model.text("无法注册 ⌃⌥⌘P，请检查快捷键冲突。", "Could not register ⌃⌥⌘P. Check for a shortcut conflict.")
        alert.runModal()
    }

    func checkUpdate() {
        guard !checking else { return }
        checking = true
        model.releasePage = nil
        model.notice = model.text("正在检查更新…", "Checking for updates…")
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.checking = false }
            let id: Int64 = 1505254580
            do {
                let (tag, page) = try await UpdateChecker.latest(repositoryID: id)
                let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.3.0"
                guard UpdateChecker.isNewer(tag, than: current) else {
                    self.model.notice = self.model.text("当前已是最新版本 · ", "Up to date · ") + current
                    return
                }
                self.model.notice = self.model.text("可用版本 ", "Available version ") + tag
                self.model.releasePage = page
            } catch {
                self.model.notice = self.model.text("暂时无法检查更新，请稍后重试。", "Update check failed. Try again later.")
            }
        }
    }
}
