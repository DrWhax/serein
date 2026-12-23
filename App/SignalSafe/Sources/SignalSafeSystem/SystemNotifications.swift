// System notifications (upstream services/notifications NotificationService on macOS's
// Notification Center): one notification at a time (each new one replaces the last), only
// while the app isn't focused, debounced by a second; the text by `notification-setting`
// (name and message / name only / no name or message), the pop sound unless sounds are off,
// "draw attention" bouncing the Dock icon, and the Dock badge with the unread count.

import SignalCore
import SignalI18n

/// What a click opens (`NotificationClickData`).
public struct NotificationClick: Sendable, Hashable {
    public var conversationId: String
    public var messageId: String?
    public var storyId: String?
}

public enum NotificationContent {
    /// With names hidden: the app's name (upstream "Signal").
    public static let fallbackTitle = "Serein"

    @inline(never) static func showsBody(setting: NotificationSetting, expiring: Bool, hideExpiring: Bool) -> Bool {
        guard setting == .message else { return false }
        return !(expiring && hideExpiring)
    }

    /// `redactMessageNotificationContent`: title and body for the setting (nil when off).
    public static func content(_ p: PendingNotification, setting: NotificationSetting, i18n: Localizer,
                               hideExpiringMessageBody: Bool = false) -> (title: String, body: String)? {
        switch setting {
        case .off: return nil
        case .count: return (fallbackTitle, i18n("icu:newMessage"))
        case .name, .message:
            let sender = p.senderName ?? i18n("icu:unknownContact")
            let title = p.groupTitle.map { i18n("icu:notificationSenderInGroup", ["sender": .string(sender), "group": .string($0)]) } ?? sender
            let body: String
            if !showsBody(setting: setting, expiring: p.isExpiringMessage, hideExpiring: hideExpiringMessageBody) {
                body = i18n("icu:newMessage")
            } else if let key = p.noticeTextKey {
                body = i18n(key)
            } else if p.storyId != nil {
                body = p.body
            } else if case .reaction(let emoji) = p.kind {
                body = i18n("icu:notificationReactionMessage", ["sender": .string(sender), "emoji": .string(emoji), "message": .string(p.body)])
            } else if p.content == .text {
                body = p.body
            } else {
                body = messageText(p.text, content: p.content, i18n: i18n)
            }
            return (title, body)
        }
    }

    /// getNotificationTextForMessage: the text, or "{emoji} {text}" for what the message
    /// carries ("📷 Photo", or "📷 caption"). The chat list's last message uses it too.
    public static func messageText(_ text: String, content: MessageContentKind, i18n: Localizer) -> String {
        func with(_ emoji: String, _ key: String) -> String {
            i18n("icu:message--getNotificationText--text-with-emoji", ["emoji": .string(emoji), "text": .string(text.isEmpty ? i18n(key) : text)])
        }
        switch content {
        case .text: return text
        case .gif: return with("🎡", "icu:message--getNotificationText--gif")
        case .photo: return with("📷", "icu:message--getNotificationText--photo")
        case .video: return with("🎥", "icu:message--getNotificationText--video")
        case .voiceMessage: return with("🎤", "icu:message--getNotificationText--voice-message")
        case .audio: return with("🔈", "icu:message--getNotificationText--audio-message")
        case .file: return with("📎", "icu:message--getNotificationText--file")
        case .sticker(let emoji):
            return emoji.map { i18n("icu:message--getNotificationText--text-with-emoji", ["emoji": .string($0), "text": .string(i18n("icu:message--getNotificationText--stickers"))]) }
                ?? i18n("icu:message--getNotificationText--stickers")
        }
    }
}

#if os(macOS)
import AppKit
import UserNotifications

@MainActor
public final class SystemNotifications: NSObject, UNUserNotificationCenterDelegate {
    public var onClick: (NotificationClick) -> Void = { _ in }
    /// Diagnostics (no content): permission, skipped and failed posts.
    public var log: (String) -> Void = { _ in }
    private let center: UNUserNotificationCenter?
    private let i18n: Localizer
    private var queued: (PendingNotification, NotificationSettings)?
    private var debounce: Task<Void, Never>?
    private(set) var lastShown: (id: String, click: NotificationClick)?
    private var valid: @MainActor () -> Bool = { false }
    private var observation: Task<Void, Never>?
    public private(set) var generation = UUID()
    public private(set) var isEnabled = false

    /// `center` nil: nothing is posted (tests, or an unbundled binary that has no center).
    public init(i18n: Localizer, center: UNUserNotificationCenter? = Bundle.main.bundleIdentifier != nil ? .current() : nil) {
        self.i18n = i18n
        self.center = center
        super.init()
        center?.delegate = self
    }

    /// Asks once for permission (alerts, sounds, badge).
    public func enable() async {
        guard let center else { return log("notifications: no notification center (unbundled)") }
        do {
            isEnabled = try await center.requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            isEnabled = false
            log("notifications: authorization failed: \(error)")
        }
        let settings = await center.notificationSettings()
        log("notifications: enabled \(isEnabled), status \(settings.authorizationStatus.rawValue), alerts \(settings.alertSetting.rawValue)")
    }

    public func disable() { isEnabled = false; clear() }

    /// `add`: shown a second later, unless replaced or the app is focused by then.
    public func add(_ pending: PendingNotification, settings: NotificationSettings,
                    valid: @escaping @MainActor () -> Bool,
                    updates: AsyncThrowingStream<Bool, Error>? = nil) {
        guard valid() else { return }
        discard()
        self.valid = valid
        queued = (pending, settings)
        if let updates {
            observation = Task { [weak self] in
                do {
                    for try await eligible in updates {
                        if !eligible { break }
                    }
                } catch { /* Fail closed when the database observation stops. */ }
                if !Task.isCancelled { self?.clear() }
            }
        }
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// `#fastUpdate`
    func flush() {
        guard let (pending, settings) = queued else { return }
        queued = nil
        guard NSApp?.isActive != true, isEnabled, valid(),
              let content = NotificationContent.content(pending, setting: settings.setting, i18n: i18n) else {
            discard()
            return log("notifications: no longer eligible")
        }
        if settings.drawAttention { NSApp?.requestUserAttention(.informationalRequest) }
        post(title: content.title, body: content.body, sound: settings.playSound ? "pop.wav" : nil,
             click: NotificationClick(conversationId: pending.conversationId, messageId: pending.messageId, storyId: pending.storyId))
    }

    /// `rawNotify`: replaces the last shown notification.
    @discardableResult
    func post(title: String, body: String, sound: String?, click: NotificationClick) -> UNNotificationRequest? {
        guard valid() else { discard(); return nil }
        clearLastShown()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = sound.map { UNNotificationSound(named: UNNotificationSoundName($0)) }
        content.threadIdentifier = click.conversationId
        let id = UUID().uuidString
        lastShown = (id, click)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        guard let center else { return request }
        Task {
            guard accepts(id) else { return }
            do {
                try await center.add(request)
                guard accepts(id) else { remove(id); return }
                log("notifications: posted")
            } catch {
                if lastShown?.id == id { discard() }
                log("notifications: post failed: \(error)")
            }
        }
        return request
    }

    /// `clear`: the shown notification goes (a chat was opened, the app focused).
    public func clear() {
        generation = UUID()
        discard()
    }

    private func discard() {
        queued = nil
        debounce?.cancel()
        observation?.cancel()
        observation = nil
        valid = { false }
        clearLastShown()
    }

    private func remove(_ id: String) {
        center?.removePendingNotificationRequests(withIdentifiers: [id])
        center?.removeDeliveredNotifications(withIdentifiers: [id])
    }

    private func clearLastShown() {
        if let lastShown { remove(lastShown.id) }
        lastShown = nil
    }

    func accepts(_ id: String) -> Bool {
        guard lastShown?.id == id else { return false }
        guard valid() else { discard(); return false }
        return true
    }

    func takeClick(_ id: String) -> NotificationClick? {
        guard accepts(id), let click = lastShown?.click else { return nil }
        clear()
        return click
    }

    /// The Dock badge (`setBadgeCount`).
    public func setBadgeCount(_ count: Int) {
        NSApp?.dockTile.badgeLabel = count > 0 ? String(count) : nil
    }

    // MARK: UNUserNotificationCenterDelegate

    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let id = response.notification.request.identifier
        await MainActor.run {
            guard let click = takeClick(id) else { return }
            NSApp?.activate()
            onClick(click)
        }
    }

    /// Shown while the app is in front too (upstream only posts when unfocused; calls do post).
    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions
    {
        let id = notification.request.identifier
        return await accepts(id) ? [.banner, .sound] : []
    }
}
#endif
