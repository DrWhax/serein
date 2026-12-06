// StoryDetailsModal stories (ts/components/StoryDetailsModal.dom.stories.tsx): full-viewport
// portal captures. The recipients (getDefaultConversation names, colours and kittens) and
// their "Today h:mm" times are read back from the capture's DOM (8.37: AxoDialog at the
// bottom end, AxoContactList groups).

import Foundation
import SwiftUI
import Testing
@testable import SignalUI

@MainActor
@Suite struct StoryDetailsModalTests {
    /// The story's NOW: 1 PM, so the story (NOW − 3 h) was sent "Today 10:00 AM".
    static let now = StoriesListTests.now.addingTimeInterval(3_600)
    static let gmt = TimeZone(identifier: "GMT")!

    /// "Today 12:55 PM" → that time on `now`'s day (GMT).
    static func parse(_ text: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = gmt
        f.dateFormat = "yyyy-MM-dd h:mm a"
        let day = DateFormatter()
        day.locale = f.locale
        day.timeZone = gmt
        day.dateFormat = "yyyy-MM-dd"
        guard text.hasPrefix("Today ") else { return nil }
        let time = text.dropFirst(6).replacingOccurrences(of: "\u{202F}", with: " ")
        return f.date(from: "\(day.string(from: now)) \(time)")
    }

    /// The recipients under each `h2` status heading (AxoContactList.Root); a row starts at its avatar.
    static func data(_ story: String, _ theme: String) -> (sender: StoryDetailsRecipient, sendState: [StoryDetailsRecipient]?) {
        let dom = StoryDOM("components-storydetailsmodal--\(story)", theme: theme)
        let headers: [String: SendStatus] = ["Failed": .failed, "Viewed by": .viewed, "Read by": .read, "Delivered to": .delivered,
                                             "Sent to": .sent, "Pending": .pending, "Sent": .sent]
        var rows: [(SendStatus, [StoryDOM.Node])] = []
        var current: SendStatus?
        for n in dom.nodes {
            if n.tag == "h2", let status = headers[n.text ?? ""] {
                current = status
            } else if let current, n.cls == "module-Avatar" {
                rows.append((current, [n]))
            } else if !rows.isEmpty {
                rows[rows.count - 1].1.append(n)
            }
        }
        let all = rows.enumerated().map { index, entry in
            let (status, row) = entry
            let name = row.first { $0.tag == "span" && $0.cls.isEmpty && $0.text != nil }?.text ?? ""
            let color = CallingAdhocCallInfoTests.colorName(row.first { $0.cls == "module-Avatar__contents" }?.style["color"])
            let image = row.first { $0.cls.contains("module-Avatar__image") }?.fixture.flatMap { fixtureImage($0) }
            let time = row.first { $0.tag == "time" }?.text.flatMap(parse)
            return StoryDetailsRecipient(id: "c\(index)", title: name, color: color, avatar: image, status: status, updatedAt: time)
        }
        if story != "my-story" { return (all[0], nil) }
        return (StoryDetailsRecipient(id: "me", title: "Me", status: .sent), all)
    }

    @Test(arguments: ["my-story", "other-story", "with-attachment-and-expiration"], ["light", "dark"])
    func story(name: String, theme: String) throws {
        let (sender, sendState) = Self.data(name, theme)
        #expect(sender.title.isEmpty == false)
        if name == "my-story" { #expect(sendState?.count == 8) }
        let extras = name == "with-attachment-and-expiration"
        let view = StoryDetailsModal(sender: sender, sendState: sendState, timestamp: Self.now.addingTimeInterval(-3 * 3_600),
                                     attachmentSize: extras ? 1_234_567 : nil,
                                     expirationTimestamp: extras ? Self.now.addingTimeInterval(21 * 3_600) : nil, isInternalUser: extras)
            .environment(\.conversationListNow, Self.now)
            .environment(\.timeZone, Self.gmt)
        try Snapshot.assertMatches(view, story: "components-storydetailsmodal--\(name)", theme: theme)
    }
}
