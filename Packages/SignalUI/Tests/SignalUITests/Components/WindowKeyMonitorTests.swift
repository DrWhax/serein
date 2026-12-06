#if canImport(AppKit)
import AppKit
import SwiftUI
import Testing
@testable import SignalUI

@Suite struct WindowKeyMonitorTests {
    @Test func keys() {
        // Arrow keys carry .function and .numericPad; Shift is let through.
        #expect(WindowKeyMonitor.key(keyCode: 53, modifiers: []) == .escape)
        #expect(WindowKeyMonitor.key(keyCode: 123, modifiers: [.function, .numericPad]) == .leftArrow)
        #expect(WindowKeyMonitor.key(keyCode: 124, modifiers: [.function, .numericPad, .shift]) == .rightArrow)
        // ⌘← and ⌥→ stay with whoever has the focus; other keys too.
        #expect(WindowKeyMonitor.key(keyCode: 123, modifiers: [.command]) == nil)
        #expect(WindowKeyMonitor.key(keyCode: 124, modifiers: [.option]) == nil)
        #expect(WindowKeyMonitor.key(keyCode: 0, modifiers: []) == nil)
    }

    @MainActor @Test func lightboxKeys() {
        var log: [String] = []
        func box(_ index: Int, count: Int, prev: Bool = false, next: Bool = false) -> Lightbox<EmptyView> {
            Lightbox(media: (0..<count).map { _ in LightboxMediaItem(kind: .image) }, selectedIndex: index, hasPrevMessage: prev, hasNextMessage: next,
                     closeLightbox: { log.append("close") }, onPrevAttachment: { log.append("prev") }, onNextAttachment: { log.append("next") })
        }
        _ = box(0, count: 3).handleKey(.leftArrow)      // first item, no earlier message: nothing
        _ = box(0, count: 3).handleKey(.rightArrow)
        _ = box(2, count: 3).handleKey(.rightArrow)     // last item, no later message: nothing
        _ = box(2, count: 3, next: true).handleKey(.rightArrow)
        _ = box(0, count: 1, prev: true).handleKey(.leftArrow)
        _ = box(1, count: 3).handleKey(.escape)
        #expect(log == ["next", "next", "prev", "close"])
    }
}
#endif
