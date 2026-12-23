// Long message bodies on send (ts/util/longAttachment.std.ts, Message2 migrateBodyAttachmentToDisk,
// sendNormalMessage): a body over MAX_MESSAGE_BODY_BYTE_LENGTH travels trimmed, with the whole
// text as a text/x-signal-plain attachment first among the attachments. Receivers drop a longer
// body ("Dropping too-long message"), so it must never go out whole.

import Foundation
import GRDB
import SignalProtos

public enum LongText {
    /// `LONG_MESSAGE`
    public static let contentType = "text/x-signal-plain"
    /// `MAX_MESSAGE_BODY_BYTE_LENGTH`
    public static let maxBodyBytes = InboundLimits.maxBodyBytes
    /// `MAX_PLAINTEXT_BODY_ATTACHMENT_BYTE_LENGTH`: a longer body is not sent.
    public static let maxAttachmentBytes = 64 << 10

    public static func isTooLong(_ body: String) -> Bool { InboundLimits.bodyTooLong(body) }

    /// `trimBody` (unicodeSlice): the leading whole graphemes that fit in the limit; U+FFFE when
    /// not even the first one does.
    public static func trim(_ body: String, maxBytes: Int = maxBodyBytes) -> String {
        guard body.utf8.count > maxBytes else { return body }
        var bytes = 0
        var end = body.startIndex
        for i in body.indices {
            let n = body[i].utf8.count
            guard bytes + n <= maxBytes else { break }
            bytes += n
            end = body.index(after: i)
        }
        return end == body.startIndex ? "\u{FFFE}" : String(body[..<end])
    }
}

public enum LongTextError: Error, Equatable {
    case tooLong(Int)
}

extension Messenger {
    /// The body and leading attachment pointers for an outgoing message: unchanged when it
    /// fits, otherwise trimmed, with the whole text stored as the message's `long-message`
    /// attachment (its bodyAttachment) and uploaded (or its pointer reused within 3 days).
    func outgoingBody(messageId: String, body: String) async throws -> (body: String, attachments: [Signalservice_AttachmentPointer]) {
        guard LongText.isTooLong(body) else { return (body, []) }
        let loc = MessageAttachments.Location(messageId: messageId, type: .longMessage, order: 0)
        let (parent, existing) = try await database.pool.read { db in
            (try UploadParent(db, id: messageId, owner: .init(self.account)), try MessageAttachments.fetch(db, loc))
        }
        if let existing {
            guard existing.plaintextHash == SignalCrypto.sha256(Data(body.utf8)).hexString else {
                throw JobError.permanent("long text changed")
            }
        } else {
            let a = try await prepareLongText(body)
            try await database.pool.write { db in
                try Task.checkCancellation()
                guard try UploadParent(db, id: messageId, owner: parent.owner) == parent,
                      try String.fetchOne(db, sql: "SELECT body FROM messages WHERE id=?", arguments: [messageId]) == body,
                      try MessageAttachments.fetch(db, loc) == nil else { throw JobError.permanent("long text replaced") }
                try MessageAttachments.upsert(db, loc, conversationId: parent.chat, sentAt: parent.sent, receivedAt: parent.received,
                                              messageType: "outgoing", a)
            }
        }
        let pointers = try await uploadAttachments(messageId: messageId, type: .longMessage)
        guard pointers.count == 1 else { throw JobError.permanent("missing long text") }
        return (LongText.trim(body), pointers)
    }

    /// For a body sent once, not kept as an attachment of its own (edits, story replies): the
    /// trimmed body and the uploaded pointer of the whole text.
    func outgoingBody(_ body: String) async throws -> (body: String, attachments: [Signalservice_AttachmentPointer]) {
        guard LongText.isTooLong(body) else { return (body, []) }
        guard let services = attachments else { throw JobError.permanent("no attachment services") }
        let temporary = try await prepareLongText(body)
        defer { if let path = temporary.path { try? services.store.delete(path) } }
        let uploaded = try await services.upload(temporary)
        try Task.checkCancellation()
        return (LongText.trim(body), [uploaded.pointer()])
    }

    private func prepareLongText(_ body: String) async throws -> MessageAttachment {
        let text = Data(body.utf8)
        guard text.count <= LongText.maxAttachmentBytes else { throw JobError.permanent("\(LongTextError.tooLong(text.count))") }
        guard let services = attachments else { throw JobError.permanent("no attachment services") }
        return try await services.prepare(OutgoingAttachment(data: text, contentType: LongText.contentType), transcode: false)
    }
}

// Long message bodies on receive (partitionBodyAndNormalAttachments, AttachmentDownloads
// addAttachmentToMessage 'long-message'): the first text/x-signal-plain attachment is the
// message's bodyAttachment, not one of its attachments (others like it are dropped); once
// downloaded, its text replaces the trimmed body.
extension LongText {
    static func partition(_ attachments: [Signalservice_AttachmentPointer]) -> (body: Signalservice_AttachmentPointer?, attachments: [Signalservice_AttachmentPointer]) {
        let body = attachments.filter { $0.contentType == contentType }
        if body.count > 1 { SignalClient.diagnose("received \(body.count) long message attachments, dropping \(body.count - 1)") }
        return (body.first, attachments.filter { $0.contentType != contentType })
    }
}

extension MessageStore {
    /// Stores an incoming message's attachments with its long-message attachment apart, keeping
    /// only those upstream shows (`getValidMessageAttachments`, then `ATTACHMENT_MAX`).
    static func storeIncomingBodyAndAttachments(_ db: Database, messageId: String, conversationId: String, sentAt: Int64,
                                                attachments: [Signalservice_AttachmentPointer]) throws {
        let (body, normal) = LongText.partition(attachments)
        let valid = AttachmentPolicy.validMessageAttachments(normal)
        if valid.count < normal.count { SignalClient.diagnose("message leads with \(valid.count) of \(normal.count) attachments it can show; dropping the rest") }
        try storeIncomingAttachments(db, messageId: messageId, conversationId: conversationId, sentAt: sentAt,
                                     attachments: Array(valid.prefix(InboundLimits.maxAttachments)))
        if let body {
            try storeIncomingAttachments(db, messageId: messageId, conversationId: conversationId, sentAt: sentAt, attachments: [body], type: .longMessage)
        }
    }

    /// An edit's body attachment replaces the message's: the previous one (and its download,
    /// if it has not finished) goes, so it cannot overwrite the edited body.
    static func replaceIncomingBodyAttachment(_ db: Database, messageId: String, conversationId: String, sentAt: Int64,
                                              attachments: [Signalservice_AttachmentPointer]) throws {
        try db.execute(sql: "DELETE FROM attachment_downloads WHERE messageId = ? AND attachmentType = ?",
                       arguments: [messageId, MessageAttachmentType.longMessage.rawValue])
        try db.execute(sql: "DELETE FROM message_attachments WHERE messageId = ? AND attachmentType = ? AND editHistoryIndex = -1",
                       arguments: [messageId, MessageAttachmentType.longMessage.rawValue])
        if let body = LongText.partition(attachments).body {
            try storeIncomingAttachments(db, messageId: messageId, conversationId: conversationId, sentAt: sentAt, attachments: [body], type: .longMessage)
        }
    }

    /// The downloaded text of a message's long-message attachment becomes its body (and the
    /// body of its current revision).
    static func applyLongBody(_ db: Database, messageId: String, _ text: Data) throws {
        let body = String(decoding: text, as: UTF8.self)
        try updateJSON(db, messageId: messageId) { json in
            json["body"] = body
            if var history = json["editHistory"] as? [[String: Any]], !history.isEmpty {
                history[0]["body"] = body
                json["editHistory"] = history
            }
        }
        try db.execute(sql: "UPDATE messages SET body = ? WHERE id = ?", arguments: [body, messageId])
        try revalidatePreviews(db, messageId: messageId, body: body)
    }
}
