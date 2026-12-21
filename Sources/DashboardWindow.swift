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
            panel.toolbarStyle = .unified
            let toolbar = NSToolbar(identifier: "PassToolbar")
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            panel.toolbar = toolbar
            panel.setContentSize(NSSize(width: 1040, height: 700))
            panel.contentMinSize = NSSize(width: 850, height: 575)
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
        for item in window?.toolbar?.items ?? [] { configure(item) }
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
                let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.5.0"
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

extension DashboardWindow: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace] + ["find","refresh","history","settings","language","update"].map { NSToolbarItem.Identifier($0) }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        configure(item)
        return item
    }

    private func configure(_ item: NSToolbarItem) {
        let config: (String,String,String)
        switch item.itemIdentifier.rawValue {
        case "find": config = ("magnifyingglass","查找会话","Find sessions")
        case "refresh": config = ("arrow.clockwise","刷新","Refresh")
        case "history": config = ("clock.arrow.circlepath","交接历史与每日统计","History and daily usage")
        case "settings": config = ("gearshape","设置","Settings")
        case "language": config = ("globe","Switch to English","切换至中文")
        case "update": config = ("arrow.down.circle","检查更新","Check for updates")
        default: return
        }
        item.label = model.text(config.1,config.2)
        item.toolTip = item.label
        item.image = NSImage(systemSymbolName: config.0, accessibilityDescription: item.label)
        item.target = self
        item.action = #selector(performToolbarAction(_:))
    }

    @objc private func performToolbarAction(_ sender: NSToolbarItem) {
        switch sender.itemIdentifier.rawValue {
        case "find": model.findRequested.toggle()
        case "history": model.historyRequested.toggle()
        case "refresh": model.send(.refresh)
        case "settings": model.send(.settings)
        case "language": model.send(.language)
        case "update": model.send(.update)
        default: break
        }
    }
}
