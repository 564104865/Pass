import AppKit
import SwiftUI

final class OverviewPanel: NSPanel {
    private weak var anchor: NSStatusBarButton?
    private var monitors: [Any] = []

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool { true }

    func show(_ view: QuickOverview, below button: NSStatusBarButton) {
        guard button.window?.screen != nil else { return }
        anchor = button
        let host = NSHostingView(rootView: view.background {
            GeometryReader { [weak self] geometry in
                Color.clear.onChange(of: geometry.size) { size in
                    DispatchQueue.main.async { self?.reposition(size: size) }
                }
            }
        })
        host.wantsLayer = true
        host.layer?.cornerRadius = 13
        host.layer?.cornerCurve = .continuous
        host.layer?.masksToBounds = true
        contentView = host
        reposition()
        makeKeyAndOrderFront(nil)
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            self?.dismiss()
        }) { monitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown), handler: { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 && event.window === self {
                    self.dismiss()
                    return nil
                }
            } else if event.window !== self && event.window !== self.anchor?.window {
                self.dismiss()
            }
            return event
        }) { monitors.append(monitor) }
    }

    private func reposition(size: NSSize? = nil) {
        guard let anchor, let window = anchor.window, let screen = window.screen,
              let contentView else { return }
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let next = Self.placement(size: size ?? contentView.fittingSize, anchor: rect, screen: screen.frame)
        if frame != next { setFrame(next, display: true) }
    }

    static func placement(size: NSSize, anchor: NSRect, screen: NSRect) -> NSRect {
        let left = min(max(screen.minX + 6, anchor.midX - size.width / 2), screen.maxX - size.width - 6)
        return NSRect(x: left.rounded(), y: anchor.minY - 3 - size.height, width: size.width, height: size.height)
    }

    func dismiss() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        orderOut(nil)
        contentView = nil
        anchor = nil
    }
}
