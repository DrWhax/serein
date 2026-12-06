// Keys for a full-window overlay whatever holds the focus. SwiftUI's `onKeyPress` needs the
// view (or a descendant) focused, and on macOS a Button takes focus only with Full Keyboard
// Access on, so behind an overlay the composer would keep the first responder and eat the
// arrows and Escape (upstream's Lightbox listens on `document` instead). While the view is
// in a window, a local monitor offers that window's unmodified key-downs to `handle`; a
// handled key is consumed.

import SwiftUI

/// The keys a `WindowKeyMonitor` offers.
public enum WindowKey: Sendable, Equatable {
    case escape, leftArrow, rightArrow
}

extension View {
    /// `handle` sees Escape, ← and → (no ⌘ ⌃ ⌥) in this view's window while it is shown;
    /// return true to consume the key. Elsewhere (no AppKit) the view is unchanged.
    public func windowKeys(_ handle: @escaping (WindowKey) -> Bool) -> some View {
        #if canImport(AppKit)
        background(WindowKeyMonitor(handle: handle).frame(width: 0, height: 0).accessibilityHidden(true))
        #else
        self
        #endif
    }
}

#if canImport(AppKit)
import AppKit

struct WindowKeyMonitor: NSViewRepresentable {
    let handle: (WindowKey) -> Bool

    /// Which key an AppKit key-down is, if one of ours with no command modifiers.
    static func key(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> WindowKey? {
        guard modifiers.intersection([.command, .control, .option]).isEmpty else { return nil }
        switch keyCode {
        case 53: return .escape
        case 123: return .leftArrow
        case 124: return .rightArrow
        default: return nil
        }
    }

    final class MonitorView: NSView {
        var handle: (WindowKey) -> Bool = { _ in false }
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard monitor == nil else { return }
            // The event's window, not ours (NSView.window is unowned(unsafe)): a key-down
            // counts when this view is inside the key window that received it.
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = event.window, window.isKeyWindow, let root = window.contentView, self.isDescendant(of: root),
                      let key = WindowKeyMonitor.key(keyCode: event.keyCode, modifiers: event.modifierFlags)
                else { return event }
                return MainActor.assumeIsolated { self.handle(key) } ? nil : event
            }
        }

        override func removeFromSuperview() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            super.removeFromSuperview()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> MonitorView {
        let v = MonitorView()
        v.handle = handle
        return v
    }

    func updateNSView(_ v: MonitorView, context: Context) {
        // The latest closures (the selected index changes as the user pages).
        v.handle = handle
    }

    static func dismantleNSView(_ v: MonitorView, coordinator: ()) {
        v.removeFromSuperview()
    }
}
#endif
