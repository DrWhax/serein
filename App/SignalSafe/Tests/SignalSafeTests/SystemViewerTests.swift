// The observable close action in Verification/System. This seeds the viewer
// directly. It does not exercise decoding or the authorization to open it.
import Foundation
import SignalUI
import Testing
@testable import SignalSafe

@MainActor @Suite struct SystemViewerTests {
    @Test func closeDropsViewer() {
        let session = SignalSession()
        for message in ["first", "second"] {
            let frame = RGBAImage(width: 1, height: 1, pixels: Data([1, 2, 3, 255]), scale: 1)
            session.viewOnceViewer = ViewOnceViewer(messageId: message, image: frame,
                authorTitle: "fixture", authorColor: "A200", timestamp: Date(timeIntervalSince1970: 1))
            #expect(session.viewOnceViewer?.messageId == message)
            session.closeViewOnce()
            #expect(session.viewOnceViewer == nil)
            session.closeViewOnce()
            #expect(session.viewOnceViewer == nil)
        }
    }
}
