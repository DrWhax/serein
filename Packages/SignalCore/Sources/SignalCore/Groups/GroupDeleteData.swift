// "Remove and delete messages" / "End group and delete messages" (Signal-Desktop 8.39's super
// remove). An admin's client asks for it beside the signed group change, in the DataMessage
// that announces it (`GroupContextV2.deleteData`): the members named, or everyone when the
// group ends, delete the group's messages and everything about it but its name and that change.

import Foundation
import GRDB
import LibSignalClient
import SignalProtos

/// `P2PGroupChangeOptionsType`'s deleteData, with the sender of the message it came in.
public struct GroupDeleteData: Sendable, Equatable {
    public var sender: String
    public var memberAcis: [String]
    public var terminate: Bool

    public init(sender: String, memberAcis: [String] = [], terminate: Bool = false) {
        self.sender = sender
        self.memberAcis = memberAcis
        self.terminate = terminate
    }

    init?(_ context: Signalservice_GroupContextV2, sender: String) {
        guard context.hasDeleteData else { return nil }
        self.init(sender: sender, memberAcis: context.deleteData.memberAcis.compactMap { UUID(data: $0)?.uuidString.lowercased() },
                  terminate: context.deleteData.terminate)
    }

    var proto: Signalservice_GroupContextV2.DeleteData {
        var d = Signalservice_GroupContextV2.DeleteData()
        d.memberAcis = memberAcis.compactMap { (try? Aci.parseFrom(serviceIdString: $0))?.serviceIdBinary }
        if terminate { d.terminate = true }
        return d
    }

    /// The group server does not sign the request, only the change. It counts only from whoever
    /// made that change: another member could otherwise attach it to an ordinary removal and
    /// have the removed person's messages deleted. (Stricter than upstream, which takes it from
    /// any member; clients send it only with their own changes.)
    func accepted(for actions: DecryptedGroupActions) -> GroupDeleteData? { actions.sourceServiceId == sender ? self : nil }
}

extension GroupStore {
    /// `GROUP_SUPER_REMOVE_CLEANUP_FIELDS` (ts/util/cleanup.preload.ts)
    static let superRemoveFields = [
        "draftChanged", "draftAttachments", "draftBodyRanges", "draftIsViewOnce", "draftTimestamp", "markedUnread", "messageCount",
        "messageCountBeforeMessageRequests", "quotedMessageId", "sentMessageCount", "unreadCount", "unreadMentionsCount", "draft", "draftEditMessage",
        "addedBy", "color", "colorFromPrimary", "bubbleColorPreset", "customChatColorId", "wallpaperPhotoPointerBase64", "wallpaperPreset",
        "dimWallpaperInDarkMode", "autoBubbleColor", "hideStory", "pendingUniversalTimer", "pendingRemovedContactNotification", "storySendMode",
        "groupVerifiedNameHash", "members", "senderKeyInfo", "accessControl", "announcementsOnly", "avatar", "avatars", "description", "expireTimer",
        "membersV2", "pendingMembersV2", "pendingAdminApprovalV2", "bannedMembersV2", "groupInviteLinkPassword", "previousGroupV1Id",
        "previousGroupV1Members", "acknowledgedGroupNameCollisions", "temporaryMemberCount", "unblurredAvatarPath", "remoteAvatarUrl",
    ]

    /// `destroyMessages({ source: 'super-remove' })`: everything in the chat but `keeping` (the
    /// change that says so) goes, with what we know of the group except its name. Our other
    /// devices are not told: each gets the same message.
    static func deleteGroupData(_ db: Database, conversationId: String, keeping: String) throws {
        let kept = try Int64.fetchOne(db, sql: "SELECT received_at FROM messages WHERE id = ?", arguments: [keeping]) ?? .max
        for id in try String.fetchAll(db, sql: "SELECT id FROM messages WHERE conversationId = ? AND id IS NOT ? AND received_at <= ?",
                                      arguments: [conversationId, keeping, kept]) {
            try DeleteForMe.deleteMessage(db, id)
        }
        // The group's photo, as its messages' files go (PendingFileDeleter).
        try db.execute(sql: """
            INSERT OR IGNORE INTO serein_pendingFileDeletes (path)
            SELECT json_extract(json, '$.avatar.path') FROM conversations WHERE id = ? AND json_extract(json, '$.avatar.path') IS NOT NULL
            """, arguments: [conversationId])
        try MessageStore.updateConversationJSON(db, conversationId: conversationId) { json in
            for field in superRemoveFields { json[field] = nil }
            json["expireTimerVersion"] = 1
        }
        try db.execute(sql: "UPDATE conversations SET members = NULL WHERE id = ?", arguments: [conversationId])
        if let groupId = try String.fetchOne(db, sql: "SELECT groupId FROM conversations WHERE id = ?", arguments: [conversationId]) {
            try GroupSendEndorsements.clear(db, groupId: groupId)
        }
    }
}
