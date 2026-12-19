import Foundation
import SignalI18n
@testable import SignalUI
import Testing

/// The time under a message: "Now" for a minute, then the clock time.
@Suite struct FormatTimestampTests {
    let i18n = Localizer(locale: "en")
    let lisbon = TimeZone(identifier: "Europe/Lisbon")!
    /// 4 November 2026, 21:30 in Lisbon.
    let sent = Date(timeIntervalSince1970: 1_793_827_800)

    func text(after seconds: TimeInterval, clock: Bool) -> String {
        FormatTimestamp.time(sent, now: sent.addingTimeInterval(seconds), i18n: i18n, timeZone: lisbon, clockAfterAMinute: clock)
    }

    @Test func theClockTimeFollowsNow() {
        #expect(text(after: 0, clock: true) == "Now")
        #expect(text(after: 59.9, clock: true) == "Now")
        #expect(text(after: 60, clock: true) == "9:30 PM")
        #expect(text(after: 7200, clock: true) == "9:30 PM")
        // As upstream has it elsewhere.
        #expect(text(after: 60, clock: false) == "1m")
        #expect(text(after: 3599, clock: false) == "59m")
        #expect(text(after: 3600, clock: false) == "9:30 PM")
    }

    @Test func theTextIsDrawnAgainWhenItChanges() {
        func wait(_ seconds: TimeInterval, _ clock: Bool) -> TimeInterval? {
            FormatTimestamp.timeUntilChange(sent, now: sent.addingTimeInterval(seconds), clockAfterAMinute: clock)
        }
        #expect(wait(15, true) == 45)
        #expect(wait(60, true) == nil)
        // Another device's clock may be ahead.
        #expect(wait(-5, true) == 65)
        #expect(wait(90, false) == 30)
        #expect(wait(3600, false) == nil)
    }

    @Test func theHourFollowsTheClockSetting() {
        #expect(FormatTimestamp.skeleton("jmm", uses24Hours: nil) == "jmm")
        #expect(FormatTimestamp.format(sent, template: FormatTimestamp.skeleton("jmm", uses24Hours: true), locale: "en", timeZone: lisbon) == "21:30")
        #expect(FormatTimestamp.format(sent, template: FormatTimestamp.skeleton("jmm", uses24Hours: false), locale: "nl", timeZone: lisbon).hasPrefix("9:30"))
    }
}

#if os(macOS)
import AppKit
import SwiftUI

/// A message on screen changes its time by itself, with nothing else causing a redraw.
@MainActor @Suite struct LiveTimestampTests {
    func stage(_ sent: Date) -> (NSWindow, NSHostingView<AnyView>) {
        let props = MessageProps(id: "m", direction: .outgoing, author: .init(id: "a", title: "Alice"), text: "Hello", timestamp: sent)
        let host = NSHostingView(rootView: AnyView(Message(props: props).environment(\.messageClockTimes, true)
            .environment(\.i18n, Localizer(locale: "en")).frame(width: 400, height: 80)))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 80)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        return (window, host)
    }

    func picture(_ host: NSView) throws -> Data {
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return try #require(rep.tiffRepresentation)
    }

    /// `late`: the main thread is busy until after the minute is over, so the refresh starts late.
    @Test(arguments: [false, true]) func aMessageMovesOnFromNow(late: Bool) async throws {
        AxoFonts.register()
        // "Now" for two more seconds.
        let sent = Date(timeIntervalSinceNow: -58)
        let (window, host) = stage(sent)
        defer { window.close() }
        let before = try picture(host)
        if late { while Date.now.timeIntervalSince(sent) < 60.2 { _ = (0..<1000).reduce(0, +) } }
        // What a message drawn after the minute looks like.
        let (other, reference) = stage(Date(timeIntervalSince1970: (sent.timeIntervalSince1970 / 60).rounded(.down) * 60 - 120))
        other.close()
        #expect(try picture(reference) != before)
        var changed = false
        for _ in 0..<100 where !changed {
            try await Task.sleep(for: .milliseconds(100))
            changed = try picture(host) != before
        }
        #expect(changed)
    }
}
#endif
