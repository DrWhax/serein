// MessageTimestamp (ts/components/conversation/MessageTimestamp.dom.tsx): `formatTime` of the
// timestamp ("Now", "5m", then the time, or "1h"… when relative), refreshed every minute, in
// the inherited text style.

import SignalI18n
import SwiftUI

public struct MessageTimestamp: View {
    let timestamp: Date
    let isRelativeTime: Bool
    let style: CSSTextStyle
    let color: AxoColor?
    @Environment(\.i18n) var i18n
    @Environment(\.timeZone) var timeZone
    @Environment(\.conversationListNow) var fixedNow

    public init(timestamp: Date, isRelativeTime: Bool = false, style: CSSTextStyle = CSSTextStyle(AxoType.bodyLarge), color: AxoColor? = nil) {
        self.timestamp = timestamp
        self.isRelativeTime = isRelativeTime
        self.style = style
        self.color = color
    }

    public var body: some View {
        if let fixedNow {
            label(fixedNow)
        } else {
            TimelineView(.periodic(from: .now, by: 60)) { context in label(context.date) }
        }
    }

    func label(_ now: Date) -> some View {
        CSSText(FormatTimestamp.time(timestamp, now: now, i18n: i18n, timeZone: timeZone, relative: isRelativeTime), style: style,
                wrap: .nowrap, color: color)
            .accessibilityLabel(FormatTimestamp.mediumDateLongTime(timestamp, locale: i18n.locale, timeZone: timeZone))
    }
}

extension EnvironmentValues {
    /// Times in the timeline read "Now" for a minute and the clock time from then on, where
    /// upstream counts minutes ("5m") for the first hour. Off in stories and tests.
    @Entry public var messageClockTimes = false
}

/// Draws its view again, with the time it is then, whenever the text of `timestamp` changes
/// (upstream useNowThatUpdatesEveryMinute): the view reads `now` from the binding.
private struct TimestampRefresh: ViewModifier {
    let timestamp: Date?
    @Binding var now: Date?
    /// When the text was drawn: the task can start after the time it should have changed.
    let drawn = Date.now
    @Environment(\.conversationListNow) var fixedNow
    @Environment(\.messageClockTimes) var clockTimes

    struct Key: Equatable { var timestamp: Date?; var clockTimes: Bool }

    func body(content: Content) -> some View {
        content.task(id: Key(timestamp: timestamp, clockTimes: clockTimes)) {
            guard let timestamp, fixedNow == nil else { return }
            var shown = drawn
            while let wait = FormatTimestamp.timeUntilChange(timestamp, now: shown, clockAfterAMinute: clockTimes) {
                let left = shown.addingTimeInterval(wait + 0.05).timeIntervalSinceNow
                if left > 0 { do { try await Task.sleep(for: .seconds(left)) } catch { return } }
                shown = .now
                now = shown
            }
        }
    }
}

extension View {
    func refreshingTime(of timestamp: Date?, now: Binding<Date?>) -> some View { modifier(TimestampRefresh(timestamp: timestamp, now: now)) }
}
