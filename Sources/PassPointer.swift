import SwiftUI
import AppKit

extension View {
    func passPointer() -> some View {
        modifier(PassPointer())
    }
}

private struct PassPointer: ViewModifier {
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.pointerStyle(enabled ? .link : .default)
        } else {
            content.background { if enabled { CursorRegion() } }
        }
    }
}

// Let AppKit balance cursor changes across scrolling, view removal and window switches.
private struct CursorRegion: NSViewRepresentable {
    final class Region: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func resetCursorRects() {
            super.resetCursorRects()
            if !visibleRect.isEmpty { addCursorRect(visibleRect, cursor: .pointingHand) }
        }
    }

    func makeNSView(context: Context) -> Region { Region() }
    func updateNSView(_ view: Region, context: Context) {
        view.window?.invalidateCursorRects(for: view)
    }
}

struct PassButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.68 : 1) : 0.45)
            .passPointer()
    }
}

extension View {
    @ViewBuilder func quietFocus() -> some View {
        if #available(macOS 14, *) { focusEffectDisabled() }
        else { self }
    }
}
