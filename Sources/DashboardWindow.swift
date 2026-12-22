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
            let panel = SessionWindow(contentViewController: controller)
            panel.toggleSidebar = { [weak self] in self?.model.sidebarRequested.toggle() }
            panel.find = { [weak self] in self?.model.findRequested.toggle() }
            panel.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.titlebarSeparatorStyle = .none
            panel.setContentSize(NSSize(width: 1144, height: 764))
            panel.contentMinSize = NSSize(width: 850, height: 590)
            panel.setFrameAutosaveName("PassLibrary")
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
                let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.5.10"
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

private final class SessionWindow: NSWindow {
    var toggleSidebar: (() -> Void)?
    var find: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if modifiers == [.control, .command], event.charactersIgnoringModifiers == "s" {
            if !event.isARepeat { toggleSidebar?() }
            return true
        }
        if modifiers == .command,
           event.charactersIgnoringModifiers == "f" {
            find?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
