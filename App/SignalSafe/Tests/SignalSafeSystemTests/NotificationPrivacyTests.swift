// Verification/Receive/Receive/Preview.lean. The oracle selects a formatting recipe.
// It receives only flags and content kinds. All display strings stay in this process.
import Foundation
import SignalCore
import SignalI18n
import Testing
import UserNotifications
@testable import SignalSafeSystem

private enum PreviewOracle {
    static let path = ProcessInfo.processInfo.environment["SEREIN_RECEIVE_ORACLE"] ??
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Verification/Receive/.lake/build/bin/oracle").standardized.path
    static var available: Bool { FileManager.default.isExecutableFile(atPath: path) }

    static func answers(_ lines: [String]) throws -> [String] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("serein-preview-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("in"), output = dir.appendingPathComponent("out")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: input)
        try Data().write(to: output)
        let reader = try FileHandle(forReadingFrom: input)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["preview"]
        process.standardInput = reader
        process.standardOutput = writer
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return try String(contentsOf: output, encoding: .utf8).split(separator: "\n").map(String.init)
    }
}

/// Compare the visible UTF-8 bytes, including bidi controls and normalization.
private struct Visible: Equatable {
    let title: [UInt8]
    let body: [UInt8]

    init(_ title: String, _ body: String) {
        self.title = Array(title.utf8)
        self.body = Array(body.utf8)
    }
}

@Suite struct NotificationPrivacyTests {
    private let kinds: [(String, MessageContentKind)] = [
        ("text", .text), ("gif", .gif), ("photo", .photo), ("video", .video),
        ("voice", .voiceMessage), ("audio", .audio), ("file", .file),
        ("sticker", .sticker(emoji: nil)), ("emoji", .sticker(emoji: "⭐"))
    ]
    private let media = [
        "gif": ("🎡", "gif"), "photo": ("📷", "photo"), "video": ("🎥", "video"),
        "voice": ("🎤", "voice-message"), "audio": ("🔈", "audio-message"), "file": ("📎", "file")
    ]

    private func pending(_ content: MessageContentKind, _ mask: Int) -> PendingNotification {
        var p = PendingNotification(kind: mask & 16 == 0 ? .message : .reaction(emoji: "🌊"),
            conversationId: "chat", messageId: "id", storyId: mask & 8 == 0 ? nil : "story",
            senderName: mask & 1 == 0 ? nil : "Alice", groupTitle: mask & 2 == 0 ? nil : "Book club",
            body: "body α", content: content, text: mask & 32 == 0 ? "" : "caption β",
            isExpiringMessage: mask & 64 != 0, sentAt: 1)
        if mask & 4 != 0 { p.noticeTextKey = "icu:sessionEnded" }
        return p
    }

    private func display(_ p: PendingNotification, _ mode: NotificationSetting, _ l: Localizer, hide: Bool = false) -> Visible? {
        NotificationContent.content(p, setting: mode, i18n: l, hideExpiringMessageBody: hide)
            .map { Visible($0.title, $0.body) }
    }

    // Interpret the oracle's output without consulting the mode, pending value or input flags.
    private func expected(_ recipe: String, _ l: Localizer) throws -> Visible? {
        if recipe == "off" { return nil }
        let parts = recipe.split(separator: " ").map(String.init)
        try #require(parts.count == 2)
        let sender = parts[0].hasPrefix("unknown") ? l("icu:unknownContact") : "Alice"
        let title: String
        switch parts[0] {
        case "app": title = "Serein"
        case "unknown", "sender": title = sender
        case "unknown-group", "sender-group":
            title = l("icu:notificationSenderInGroup", ["sender": .string(sender), "group": .string("Book club")])
        default: throw BadRecipe()
        }
        func decorated(_ emoji: String, _ text: String) -> String {
            l("icu:message--getNotificationText--text-with-emoji", ["emoji": .string(emoji), "text": .string(text)])
        }
        let body: String
        switch parts[1] {
        case "generic": body = l("icu:newMessage")
        case "body": body = "body α"
        case "notice": body = l("icu:sessionEnded")
        case "reaction":
            body = l("icu:notificationReactionMessage",
                     ["sender": .string(sender), "emoji": .string("🌊"), "message": .string("body α")])
        case "sticker": body = l("icu:message--getNotificationText--stickers")
        case "emoji": body = decorated("⭐", l("icu:message--getNotificationText--stickers"))
        default:
            let caption = parts[1].hasSuffix("-caption")
            let kind = caption ? String(parts[1].dropLast("-caption".count)) : parts[1]
            let (icon, suffix) = try #require(media[kind])
            body = decorated(icon, caption ? "caption β" : l("icu:message--getNotificationText--\(suffix)"))
        }
        return Visible(title, body)
    }

    private struct BadRecipe: Error {}

    // Inspect the same Foundation request that post passes to the center.
    // No authorization prompt or actual OS delivery is needed.
    @MainActor @Test(.enabled(if: PreviewOracle.available, "build the oracle: Tools/verify-receive.sh"))
    func notificationRequestRoundTrip() throws {
        let localizer = Localizer(locale: "en")
        let service = SystemNotifications(i18n: localizer, center: nil)
        defer { service.clear() }
        let modes: [NotificationSetting] = [.off, .count, .name, .message]
        let inputs = (0..<128).map { i in
            let flags = (0..<8).map { (i >> 2) & (1 << $0) == 0 ? "0" : "1" }
            return ([modes[i % 4].rawValue,"text"] + flags).joined(separator: " ")
        }
        let recipes = try PreviewOracle.answers(inputs)
        try #require(recipes.count == inputs.count)
        for i in inputs.indices {
            let mode = modes[i % 4], item = pending(.text, i >> 2)
            let want = try expected(recipes[i], localizer)
            guard let rendered = NotificationContent.content(item, setting: mode, i18n: localizer) else {
                #expect(want == nil)
                continue
            }
            var settings = NotificationSettings()
            settings.setting = mode
            service.add(item, settings: settings, valid: { true })
            let click = NotificationClick(conversationId: item.conversationId, messageId: item.messageId, storyId: item.storyId)
            let sound = i & 4 != 0
            let request = try #require(service.post(title: rendered.title, body: rendered.body,
                sound: sound ? "pop.wav" : nil, click: click))
            let bytes = try NSKeyedArchiver.archivedData(withRootObject: request, requiringSecureCoding: true)
            let decoded = try #require(try NSKeyedUnarchiver.unarchivedObject(ofClass: UNNotificationRequest.self, from: bytes))
            let content = decoded.content
            #expect(Visible(content.title, content.body) == want)
            #expect((content.sound != nil) == sound)
            #expect(content.threadIdentifier == item.conversationId && content.userInfo.isEmpty)
            #expect(content.subtitle.isEmpty && content.attachments.isEmpty && decoded.trigger == nil)
            #expect(decoded.identifier == request.identifier && service.lastShown?.id == request.identifier)
            #expect(service.takeClick(decoded.identifier) == click)
            #expect(service.takeClick(decoded.identifier) == nil)
            #expect(service.post(title: "expired", body: "stale", sound: nil, click: click) == nil)
        }
    }

    @Test(.enabled(if: PreviewOracle.available, "build the oracle: Tools/verify-receive.sh"))
    func previewRecipes() throws {
        var lines: [String] = []
        var cases: [(PendingNotification, NotificationSetting, Bool)] = []
        for setting in NotificationSetting.allCases {
            for (name, kind) in kinds {
                for mask in 0..<256 {
                    let flags = (0..<8).map { mask & (1 << $0) == 0 ? "0" : "1" }
                    lines.append(([setting.rawValue, name] + flags).joined(separator: " "))
                    cases.append((pending(kind, mask), setting, mask & 128 != 0))
                }
            }
        }
        let recipes = try PreviewOracle.answers(lines)
        try #require(lines.count == 9216 && recipes.count == lines.count && cases.count == lines.count)
        let locales = Localizer.availableLocales
        try #require(!locales.isEmpty)
        for locale in locales {
            let l = Localizer(locale: locale)
            let predictions = try Dictionary(uniqueKeysWithValues: Set(recipes).map { ($0, try expected($0, l)) })
            for i in lines.indices {
                let (p, mode, hide) = cases[i]
                let prediction = predictions[recipes[i]] ?? nil
                let actual = display(p, mode, l, hide: hide)
                if prediction != actual {
                    Issue.record("disagree \(locale) \(lines[i]): expected \(recipes[i])")
                    return
                }
            }
        }
        print("notification recipes checked \(cases.count * locales.count) localized outputs")
    }

    @Test func expiringPreviewDefault() throws {
        let l = Localizer(locale: "en")
        let p = pending(.text, 1 | 64)
        let current = try #require(NotificationContent.content(p, setting: .message, i18n: l))
        #expect(current.title == "Alice" && current.body == p.body)
        #expect(display(p, .message, l, hide: true) == Visible("Alice", l("icu:newMessage")))
    }

    // No oracle required for the paired tests. Compare unrelated private values with
    // fixed permitted names, then change even those names for count-only mode.
    @Test func hiddenTextAcrossLocales() throws {
        let locales = Localizer.availableLocales
        try #require(!locales.isEmpty)
        for locale in locales {
            let l = Localizer(locale: locale)
            let generic = l("icu:newMessage")
            let anonymous = Visible("Serein", generic)
            for names in 0..<4 {
                let base = pending(.text, names)
                let named = try #require(display(base, .name, l))
                try #require(named.body == Array(generic.utf8))
                for (i, pair) in kinds.enumerated() {
                    var changed = pending(pair.1, names | 32 | 64)
                    changed.body = "😺\nprivate \u{2067}تفاصيل\u{2069} \(i)"
                    changed.text = "other caption e\u{301} \(i)"
                    changed.kind = i.isMultiple(of: 2) ? .reaction(emoji: "🥝") : .message
                    changed.storyId = i.isMultiple(of: 3) ? "story-\(i)" : nil
                    changed.noticeTextKey = i.isMultiple(of: 4) ? "icu:message--getDescription--unsupported-message" : nil
                    changed.messageId = "other-\(i)"
                    changed.conversationId = "conversation-\(i)"
                    let context = "\(locale) names=\(names) kind=\(pair.0)"
                    try #require(display(changed, .name, l) == named, "name \(context)")
                    try #require(display(changed, .message, l, hide: true) == named, "expiry \(context)")
                    changed.senderName = "Other name"
                    changed.groupTitle = "Another group"
                    try #require(display(changed, .count, l) == anonymous, "count \(context)")
                    try #require(display(changed, .off, l) == nil, "off \(context)")
                }
            }
        }
        print("notification privacy checked \(locales.count) locales")
    }
}
