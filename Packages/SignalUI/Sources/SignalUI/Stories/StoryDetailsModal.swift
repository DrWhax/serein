// Port of ts/components/StoryDetailsModal.dom.tsx (8.37: an AxoDialog, md, bottom-end, forced
// dark): "Details" with a close button; a details item ("Sent <time>", "File size <size>",
// "Disappears in <countdown>") whose More actions menu copies the timestamp (and downloads the
// attachment for internal users); then the recipients in AxoContactLists grouped by send status
// (Failed, Viewed by, Read by, Delivered to, Sent to, Pending), each sorted by title, or, for
// someone else's story, the sender under "Sent".
//
// Avatar badges are not drawn (donor badges are out of scope).

import SignalI18n
import SwiftUI

/// A recipient's send state (`StorySendStateType`).
public struct StoryDetailsRecipient: Sendable, Identifiable {
    public var id: String
    public var title: String
    public var color: String
    public var avatar: RGBAImage?
    public var status: SendStatus
    public var updatedAt: Date?

    public init(id: String, title: String, color: String = "A200", avatar: RGBAImage? = nil, status: SendStatus, updatedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.color = color
        self.avatar = avatar
        self.status = status
        self.updatedAt = updatedAt
    }
}

public struct StoryDetailsModal: View {
    let sender: StoryDetailsRecipient
    let sendState: [StoryDetailsRecipient]?
    let timestamp: Date
    let attachmentSize: Int?
    let expirationTimestamp: Date?
    let isInternalUser: Bool
    let onClose: () -> Void
    let onSaveAttachment: () -> Void
    @State private var menuOpen = false
    @Environment(\.i18n) var i18n
    @Environment(\.conversationListNow) var fixedNow
    @Environment(\.timeZone) var timeZone

    /// `sender.status` is unused; `sendState` nil means someone else's story.
    public init(sender: StoryDetailsRecipient, sendState: [StoryDetailsRecipient]?, timestamp: Date, attachmentSize: Int? = nil,
                expirationTimestamp: Date? = nil, isInternalUser: Bool = false, onClose: @escaping () -> Void = {},
                onSaveAttachment: @escaping () -> Void = {}) {
        self.sender = sender
        self.sendState = sendState
        self.timestamp = timestamp
        self.attachmentSize = attachmentSize
        self.expirationTimestamp = expirationTimestamp
        self.isInternalUser = isInternalUser
        self.onClose = onClose
        self.onSaveAttachment = onSaveAttachment
    }

    var now: Date { fixedNow ?? .now }
    func long(_ date: Date) -> String { FormatTimestamp.dateTimeLong(date, now: now, i18n: i18n, timeZone: timeZone) }

    static let groupOrder: [SendStatus] = [.failed, .viewed, .read, .delivered, .sent, .pending]

    func label(_ status: SendStatus) -> String {
        switch status {
        case .failed: i18n("icu:MessageDetailsHeader--Failed")
        case .viewed: i18n("icu:MessageDetailsHeader--Viewed")
        case .read: i18n("icu:MessageDetailsHeader--Read")
        case .delivered: i18n("icu:MessageDetailsHeader--Delivered")
        case .sent: i18n("icu:MessageDetailsHeader--Sent")
        case .pending: i18n("icu:MessageDetailsHeader--Pending")
        }
    }

    public var body: some View {
        AxoBaseDialog.Host(position: .bottomEnd, onDismiss: onClose) {
            AxoDialog.Content(size: .md, hasFooter: false) {
                AxoDialog.Header {
                    AxoDialog.Title(i18n("icu:StoryListItem__info"))
                    AxoDialog.Close(action: onClose)
                }
                AxoDialog.Body(padding: .md) {
                    AxoList.Group {
                        detailsItem
                        contactLists
                    }
                }
            }
        }
        .environment(\.colorScheme, .dark)     // AxoTheme.Override force-dark
    }

    /// `contactLists`: one list per send status, or the sender under "Sent".
    @ViewBuilder var contactLists: some View {
        if let sendState {
            // The sender is in the send state too, but not one of the recipients.
            let recipients = sendState.filter { $0.id != sender.id }
            ForEach(Self.groupOrder, id: \.self) { status in
                let group = recipients.filter { $0.status == status }
                    .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }    // contactSortCollator
                if !group.isEmpty {
                    AxoContactList.Root(title: label(status)) {
                        ForEach(group) { contactItem($0, $0.updatedAt) }
                    }
                }
            }
        } else {
            AxoContactList.Root(title: i18n("icu:sent")) { contactItem(sender, timestamp) }
        }
    }

    /// `ContactItem`: a 32px avatar, the name, the time as the value.
    func contactItem(_ contact: StoryDetailsRecipient, _ time: Date?) -> some View {
        AxoContactList.Item(title: contact.title, titleView: AnyView(ContactName(title: contact.title, style: CSSTextStyle(AxoType.bodyMedium))),
                            value: time.map(long), avatar: {
            Avatar(strings: AvatarStrings(i18n: i18n), title: contact.title, size: 32, conversationType: .direct, color: contact.color,
                   image: contact.avatar.map { AnyView(PixelImage($0, fit: .cover)) })
        }, description: { EmptyView() }, accessory: { EmptyView() })
    }

    /// `DetailsItem`: the sent time, file size and time left, with the More actions menu.
    var detailsItem: some View {
        let remaining = expirationTimestamp.map { Int($0.timeIntervalSince(now)) }
        let hasTimeRemaining = (remaining ?? 0) > 0
        func rich(_ key: String, _ name: String, _ value: String) -> String { i18n(key, [name: .string(value)]) }
        return AxoList.Root {
            AxoList.Body {
                AxoItem.Group(spacing: .sm) {
                    AxoItem.Root {
                        AxoItem.Content {
                            AxoItem.Label(rich("icu:StoryDetailsModal__sent-time", "time", long(timestamp)))
                            if attachmentSize != nil || hasTimeRemaining {
                                AxoItem.Description {
                                    VStack(alignment: .leading, spacing: 0) {
                                        if let attachmentSize {
                                            AxoBaseItem.Text(rich("icu:StoryDetailsModal__file-size", "size", formatFileSize(attachmentSize)), type: .bodySmall)
                                        }
                                        if let remaining, hasTimeRemaining {
                                            AxoBaseItem.Text(rich("icu:StoryDetailsModal__disappears-in", "countdown",
                                                              ExpirationTimer.format(i18n, remaining, largest: 2)), type: .bodySmall)
                                        }
                                    }
                                }
                            }
                            AxoItem.Accessory(centerToFullHeight: true) { moreActions }
                        }
                    }
                }
            }
        }
    }

    var moreActions: some View {
        AxoDropdownMenu.Root(isOpen: $menuOpen) {
            AxoItem.IconAction(label: i18n("icu:StoryDetailsModal__more-actions"), variant: .impliedSecondary, symbol: "more", tooltip: false) {
                menuOpen.toggle()
            }
        } items: {
            AxoDropdownMenu.Item(i18n("icu:StoryDetailsModal__copy-timestamp"), symbol: "copy") {
                DesktopDisplay.copy(String(Int64(timestamp.timeIntervalSince1970 * 1000)))
            }
            if isInternalUser && attachmentSize != nil {
                AxoDropdownMenu.Item(i18n("icu:StoryDetailsModal__download-attachment"), symbol: "download", action: onSaveAttachment)
            }
        }
    }
}
