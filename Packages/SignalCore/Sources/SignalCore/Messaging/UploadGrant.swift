import Foundation
import GRDB
import SignalProtos

/// The message occurrence that owns an outgoing local attachment.
struct UploadParent: Sendable, Equatable, Codable {
    let owner: Account.Registration
    let id: String
    let chat: String
    let sent: Int64
    let received: Int64
    let type: String

    init(_ db: Database, id: String, owner: Account.Registration) throws {
        guard try owner.current(db),
              let row = try Row.fetchOne(db, sql: """
                SELECT conversationId, sent_at, received_at, type FROM messages
                WHERE id = ? AND type IN ('outgoing','story')
                  AND isErased IS NOT 1 AND json_extract(json,'$.isErased') IS NOT 1
                  AND json_extract(json,'$.deletedForEveryone') IS NOT 1
                """, arguments: [id]) else { throw JobError.permanent("upload owner retired") }
        self.owner = owner
        self.id = id
        chat = row["conversationId"]
        sent = row["sent_at"]
        received = row["received_at"]
        type = row["type"]
    }
}

/// Only write a returned pointer over the row whose file was uploaded.
struct PendingUpload: Sendable {
    let parent: UploadParent
    let location: MessageAttachments.Location
    let attachment: MessageAttachment

    func publish(_ db: Database, _ result: MessageAttachment) throws {
        let live = try UploadParent(db, id: parent.id, owner: parent.owner) == parent
        let same = try MessageAttachments.fetch(db, location) == attachment &&
            result.path == attachment.path && result.localKey == attachment.localKey &&
            result.plaintextHash == attachment.plaintextHash && result.size == attachment.size
        guard location.messageId == parent.id, location.editHistoryIndex == -1,
              DeliveryRules.publish(same: same, live: live, cancelled: Task.isCancelled) else {
            throw JobError.permanent("upload source changed")
        }
        try MessageAttachments.upsert(db, location, conversationId: parent.chat, sentAt: parent.sent,
                                      receivedAt: parent.received, messageType: parent.type, result)
    }
}

/// Retain the exact pointers placed in an ordinary outgoing DataMessage.
/// Retries may narrow a group audience. The existing sender gate also checks
/// current group membership, block state, endorsements and identity keys.
struct UploadGrant: Sendable {
    typealias Pointer = Signalservice_AttachmentPointer
    let id: String
    let chat: String
    let timestamp: UInt64
    let peers: Set<String>
    let group: Data
    let attachments: [Pointer]
    let embedded: [MessageAttachmentType: Pointer]

    init?(data: Signalservice_DataMessage, messageId: String, chat: String, peers: [String], group: Data) {
        var embedded = [MessageAttachmentType: Pointer]()
        if data.sticker.hasData { embedded[.sticker] = data.sticker.data }
        if let preview = data.preview.first, preview.hasImage { embedded[.preview] = preview.image }
        if let quote = data.quote.attachments.first, quote.hasThumbnail { embedded[.quote] = quote.thumbnail }
        if let contact = data.contact.first, contact.avatar.hasAvatar { embedded[.contact] = contact.avatar.avatar }
        guard !data.attachments.isEmpty || !embedded.isEmpty else { return nil }
        id = messageId
        self.chat = chat
        timestamp = data.timestamp
        self.peers = Set(peers)
        self.group = group
        attachments = data.attachments
        self.embedded = embedded
    }

    func validate(_ db: Database, owner: Account.Registration, ids: [String], groupId: Data,
                  targets: [String]) throws {
        let parent = try UploadParent(db, id: id, owner: owner)
        guard parent.type == "outgoing", ids == [id], chat == parent.chat,
              Int64(exactly: timestamp) == parent.sent, groupId == group,
              !targets.isEmpty, targets.allSatisfy(peers.contains) else {
            throw JobError.permanent("upload destination changed")
        }
        if group.isEmpty {
            let peer = try String.fetchOne(db, sql: "SELECT serviceId FROM conversations WHERE id=?", arguments: [chat])
            guard targets.count == 1, peer == targets[0] else { throw JobError.permanent("upload peer changed") }
        } else {
            guard try GroupStore.find(db, groupId: group)?.conversationId == chat else {
                throw JobError.permanent("upload group changed")
            }
        }
        let rows = try MessageAttachments.fetch(db, messageId: id).filter { $0.0.editHistoryIndex == -1 }
        func pointers(_ type: MessageAttachmentType) -> [Pointer] {
            rows.compactMap { loc,a in loc.type == type ? a.pointer() : nil }
        }
        let ordered = DeliveryRules.ordered(pointers(.longMessage).first, pointers(.attachment))
        guard pointers(.longMessage).count <= 1,
              DeliveryRules.matches(AttachmentPolicy.limitingIncrementalMacs(ordered), attachments),
              embedded.allSatisfy({ pointers($0.key).first == $0.value }) else {
            throw JobError.permanent("message attachment changed")
        }
    }
}
