// Outgoing modifiers: reactions, delete for everyone / admin delete, delete for me, edits, polls,
// pins, view-once opens. Each is applied locally first (as a modifier from this device), then a
// `ModifierSend` job sends the DataMessage (or EditMessage) to the conversation and its
// transcript to our other devices (`conversationQueueJobEnum` Reaction, DeleteForEveryone,
// … in ts/jobs/conversationJobQueue).

import Foundation
import PolicyCore
import GRDB
import LibSignalClient
import SignalProtos
import Synchronization

/// Desktop checks the count separately so the composer can explain the limit.
public enum MessageEditPolicy {
    public static func allowed(outgoing: Bool, deleted: Bool, sms: Bool, poll: Bool, hasBody: Bool,
                               noteToSelf: Bool, sentAt: Int64, now: Int64) -> Bool {
        Transitions.edit(outgoing: outgoing, deleted: deleted, sms: sms, poll: poll, body: hasBody,
                         note: noteToSelf, recent: noteToSelf || sentAt > now - 86_400_000)
    }

    public static func withinLimit(_ count: Int, noteToSelf: Bool) -> Bool {
        noteToSelf || count <= MessageModifiers.maxEditCount
    }
}

public enum ModifierError: Error, Equatable {
    case notFound
    case notAllowed(String)
}

extension ConversationJob {
    /// A prepared Content (DataMessage or EditMessage) for a conversation.
    static func modifierSend(conversationId: String, content: Data, timestamp: UInt64) -> Self {
        var j = Self(type: .modifierSend, conversationId: conversationId)
        j.content = content.base64EncodedString()
        j.timestamp = timestamp
        return j
    }
}

extension Messenger {
    struct TargetInfo: Sendable {
        var conversationId: String
        var author: String
        var sentAt: UInt64
        var type: String
        var serverTimestamp: Int64?
        var isGroup: Bool
        var masterKey: Data?
        var revision: Int?
    }

    func targetInfo(_ messageId: String) async throws -> TargetInfo {
        try await database.pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT conversationId, sourceServiceId, sent_at, type, json FROM messages WHERE id = ?", arguments: [messageId]),
                  let author: String = row["sourceServiceId"] else { throw ModifierError.notFound }
            let json = try MessageStore.jsonObject(row["json"])
            let conversationId: String = row["conversationId"]
            let group = try GroupStore.load(db, conversationId: conversationId)
            return TargetInfo(conversationId: conversationId, author: author, sentAt: UInt64(row["sent_at"] as Int64), type: row["type"],
                              serverTimestamp: (json["serverTimestamp"] as? NSNumber)?.int64Value, isGroup: group != nil, masterKey: group?.keys.masterKey,
                              revision: group?.state?.revision)
        }
    }

    func baseDataMessage(_ t: TargetInfo, timestamp: UInt64) -> Signalservice_DataMessage {
        var data = Signalservice_DataMessage()
        data.timestamp = timestamp
        if let pk = account.profileKey { data.profileKey = pk }
        if let mk = t.masterKey {
            var ctx = Signalservice_GroupContextV2()
            ctx.masterKey = mk
            ctx.revision = UInt32(t.revision ?? 0)
            data.groupV2 = ctx
        }
        return data
    }

    /// Applies locally (as this device) and queues the send.
    func queueModifier(_ t: TargetInfo, data: Signalservice_DataMessage, deleteTarget: String? = nil, local: [PendingModifier.Kind: Data]) async throws {
        var content = Signalservice_Content()
        content.dataMessage = data
        let payload = try content.serializedBytes() as Data
        let ourAci = account.aci
        try await database.pool.write { db in
            if data.hasPinMessage || data.hasUnpinMessage {
                guard try ConversationState.isAccepted(db, conversationId: t.conversationId, ourAci: ourAci) else {
                    throw ModifierError.notAllowed("cannot pin in a pending message request")
                }
            }
            let ctx = ModifierContext(sender: ourAci, timestamp: data.timestamp, serverTimestamp: UInt64(MessageStore.now()), conversationId: t.conversationId,
                                      source: .thisDevice)
            for (kind, p) in local {
                try MessageModifiers.apply(db, PendingModifier(kind: kind, targetAuthor: t.author, targetSentAt: t.sentAt, context: ctx, payload: p,
                                                               storedAt: MessageStore.now()), ourAci: ourAci, keepIfMissing: false)
            }
            var job = ConversationJob.modifierSend(conversationId: t.conversationId, content: payload, timestamp: data.timestamp)
            // A delete for everyone names its target: a send that fails marks it (retryable).
            job.messageId = deleteTarget
            try JobQueue.insert(db, queueType: ConversationJob.queueType, payload: job)
        }
        jobs.poke()
    }

    // MARK: reactions

    /// `enqueueReactionForSend`
    public func react(to messageId: String, emoji: String, remove: Bool = false, timestamp: UInt64? = nil) async throws {
        let t = try await targetInfo(messageId)
        var r = Signalservice_DataMessage.Reaction()
        r.emoji = emoji
        r.remove = remove
        r.targetAuthorAciBinary = StorageLocal.uuidBytes(t.author) ?? Data()
        r.targetSentTimestamp = t.sentAt
        var data = baseDataMessage(t, timestamp: timestamp ?? UInt64(MessageStore.now()))
        data.reaction = r
        try await queueModifier(t, data: data, local: [.reaction: try r.serializedBytes()])
    }

    // MARK: deletes

    /// `sendDeleteForEveryoneMessage`: our own message (or, as a group admin, anyone's) within
    /// the allowed age.
    public func deleteForEveryone(_ messageId: String, timestamp: UInt64? = nil) async throws {
        let t = try await targetInfo(messageId)
        guard t.type == "incoming" || t.type == "outgoing" else { throw ModifierError.notAllowed("not a chat message") }
        let ourAci = account.aci
        let admin = t.author != ourAci
        let ok = try await database.pool.read { db -> Bool in
            if admin {
                guard let g = try GroupStore.load(db, conversationId: t.conversationId), g.state?.isAdmin(ourAci) == true else { return false }
            }
            let age = abs(MessageStore.now() - (t.serverTimestamp ?? Int64(t.sentAt)))
            return age <= (try MessageModifiers.deleteMaxAge(db, admin: admin))
        }
        guard ok else { throw ModifierError.notAllowed("delete for everyone") }
        var data = baseDataMessage(t, timestamp: timestamp ?? UInt64(MessageStore.now()))
        if admin {
            var d = Signalservice_DataMessage.AdminDelete()
            d.targetAuthorAciBinary = StorageLocal.uuidBytes(t.author) ?? Data()
            d.targetSentTimestamp = t.sentAt
            data.adminDelete = d
        } else {
            var d = Signalservice_DataMessage.Delete()
            d.targetSentTimestamp = t.sentAt
            data.delete = d
        }
        try await queueModifier(t, data: data, deleteTarget: messageId, local: [admin ? .adminDelete : .delete: Data()])
    }

    /// `retryDeleteForEveryone`: a delete whose send failed goes out again (the message is already
    /// deleted here; only the send is retried).
    public func retryDeleteForEveryone(_ messageId: String) async throws {
        let t = try await targetInfo(messageId)
        guard t.type == "incoming" || t.type == "outgoing" else { throw ModifierError.notAllowed("not a chat message") }
        let ourAci = account.aci
        let failed = try await database.pool.read { db -> Bool in
            let json = try MessageStore.jsonObject(try String.fetchOne(db, sql: "SELECT json FROM messages WHERE id = ?", arguments: [messageId]) ?? "{}")
            return json["deletedForEveryone"] as? Bool == true && json["deletedForEveryoneFailed"] as? Bool == true
        }
        guard failed else {
            throw ModifierError.notAllowed("nothing to retry")
        }
        var data = baseDataMessage(t, timestamp: UInt64(MessageStore.now()))
        if t.author != ourAci {
            var d = Signalservice_DataMessage.AdminDelete()
            d.targetAuthorAciBinary = StorageLocal.uuidBytes(t.author) ?? Data()
            d.targetSentTimestamp = t.sentAt
            data.adminDelete = d
        } else {
            var d = Signalservice_DataMessage.Delete()
            d.targetSentTimestamp = t.sentAt
            data.delete = d
        }
        try await database.pool.write { db in try MessageStore.updateJSON(db, messageId: messageId) { $0["deletedForEveryoneFailed"] = nil } }
        try await queueModifier(t, data: data, deleteTarget: messageId, local: [:])
    }

    /// `getMessagesCanDeleteForEveryone`: whether every one of `messageIds` can be deleted for
    /// everyone — ours, actually sent to someone, within the age limit; or, as a group admin,
    /// anyone's within the admin limit (`needsAdminDelete`). `isDeletingOwnMessages`: all ours.
    public func canDeleteForEveryone(_ messageIds: [String]) async throws -> (canDeleteForEveryone: Bool, needsAdminDelete: Bool, isDeletingOwnMessages: Bool) {
        let ourAci = account.aci
        return try await database.pool.read { db in
            var can = !messageIds.isEmpty, admin = false, own = true
            for id in messageIds {
                guard let row = try Row.fetchOne(db, sql: "SELECT conversationId, type, sent_at, sourceServiceId, json FROM messages WHERE id = ? AND type IN ('incoming', 'outgoing')",
                                                 arguments: [id]) else { return (false, false, false) }
                let json = (try? MessageStore.jsonObject(row["json"] ?? "{}")) ?? [:]
                let outgoing = (row["type"] as String?) == "outgoing"
                if !outgoing { own = false }
                if json["deletedForEveryone"] as? Bool == true { can = false; continue }
                let sentAt: Int64 = row["sent_at"] ?? 0
                let age = abs(MessageStore.now() - ((json["serverTimestamp"] as? NSNumber)?.int64Value ?? sentAt))
                if outgoing {
                    let states = json["sendStateByConversationId"] as? [String: [String: Any]] ?? [:]
                    let sent = states.values.contains { ($0["status"] as? String).flatMap(SendStatus.init(rawValue:)).map { $0.rank >= SendStatus.sent.rank } ?? false }
                    let limit = try MessageModifiers.deleteMaxAge(db, admin: false)
                    if !sent || age > limit { can = false }
                } else {
                    let conversationId: String = row["conversationId"]
                    let limit = try MessageModifiers.deleteMaxAge(db, admin: true)
                    guard let g = try GroupStore.load(db, conversationId: conversationId), g.state?.isAdmin(ourAci) == true, age <= limit
                    else { can = false; continue }
                    admin = true
                }
            }
            return (can, can && admin, own)
        }
    }

    /// `deleteForMe`: removes the messages here and tells our other devices (of those they can
    /// address: notices such as calls or group changes are removed here only), in sync messages
    /// of at most `DeleteForMe.maxMessageCount` messages each, as upstream chunks them.
    public func deleteForMe(_ messageIds: [String]) async throws {
        let syncs = try await database.pool.write { db -> [Signalservice_SyncMessage.DeleteForMe] in
            var byConversation: [String: [Signalservice_AddressableMessage]] = [:]
            for id in messageIds {
                guard let c = try String.fetchOne(db, sql: "SELECT conversationId FROM messages WHERE id = ?", arguments: [id]) else { continue }
                if let a = try DeleteForMe.addressable(db, messageId: id) { byConversation[c, default: []].append(a) }
                try DeleteForMe.deleteMessage(db, id)
            }
            var out: [Signalservice_SyncMessage.DeleteForMe] = []
            for (c, msgs) in byConversation {
                guard let ident = try DeleteForMe.identifier(db, conversationId: c) else { continue }
                for start in stride(from: 0, to: msgs.count, by: DeleteForMe.maxMessageCount) {
                    var md = Signalservice_SyncMessage.DeleteForMe.MessageDeletes()
                    md.conversation = ident
                    md.messages = Array(msgs[start..<min(start + DeleteForMe.maxMessageCount, msgs.count)])
                    var d = Signalservice_SyncMessage.DeleteForMe()
                    d.messageDeletes = [md]
                    out.append(d)
                }
            }
            return out
        }
        let now = UInt64(MessageStore.now())
        for (i, d) in syncs.enumerated() {
            var s = Self.syncMessage()
            s.deleteForMe = d
            try await sendToSelf(s, timestamp: now + UInt64(i), urgent: false, messageIds: [])
        }
    }

    // MARK: edits

    /// `sendEditedMessage`: a new body for one of our messages (attachments unchanged).
    public func edit(_ messageId: String, newBody: String, timestamp: UInt64? = nil) async throws {
        let t = try await targetInfo(messageId)
        guard t.author == account.aci, t.type == "outgoing" else { throw ModifierError.notAllowed("edit someone else's message") }
        let ourAci = account.aci
        let original = try await database.pool.read { db in
            let note = try String.fetchOne(db, sql: "SELECT serviceId FROM conversations WHERE id = ?", arguments: [t.conversationId]) == ourAci
            guard let row = try Row.fetchOne(db, sql: "SELECT body, json FROM messages WHERE id = ?", arguments: [messageId])
            else { throw ModifierError.notFound }
            let j = try MessageStore.jsonObject(row["json"])
            guard try GroupStore.load(db, conversationId: t.conversationId)?.state?.terminated != true,
                  MessageEditPolicy.allowed(outgoing: t.type == "outgoing", deleted: j["deletedForEveryone"] as? Bool == true,
                                            sms: j["sms"] as? Bool == true, poll: j["poll"] is [String: Any],
                                            hasBody: !(row["body"] as String? ?? "").isEmpty, noteToSelf: note,
                                            sentAt: Int64(t.sentAt), now: MessageStore.now())
            else { throw ModifierError.notAllowed("message cannot be edited") }
            guard MessageEditPolicy.withinLimit((j["editHistory"] as? [Any])?.count ?? 0, noteToSelf: note)
            else { throw ModifierError.notAllowed("edited too many times") }
            return try UploadParent(db, id: messageId, owner: .init(self.account))
        }
        var data = baseDataMessage(t, timestamp: timestamp ?? UInt64(MessageStore.now()))
        data.body = newBody
        data.attachments = try await uploadAttachments(messageId: messageId)
        var edit = Signalservice_EditMessage()
        edit.targetSentTimestamp = t.sentAt
        edit.dataMessage = data
        // Applied here with the whole body; sent trimmed, with the whole text attached first.
        let editBytes = try edit.serializedBytes() as Data
        let (sentBody, longText) = try await outgoingBody(newBody)
        edit.dataMessage.body = sentBody
        edit.dataMessage.attachments = AttachmentPolicy.limitingIncrementalMacs(longText + data.attachments)
        var content = Signalservice_Content()
        content.editMessage = edit
        let payload = try content.serializedBytes() as Data
        let editTimestamp = data.timestamp
        try await database.pool.write { db in
            let ctx = ModifierContext(sender: ourAci, timestamp: editTimestamp, serverTimestamp: UInt64(MessageStore.now()), conversationId: t.conversationId,
                                      source: .thisDevice)
            try Task.checkCancellation()
            guard try UploadParent(db, id: messageId, owner: original.owner) == original, original.chat == t.conversationId,
                  try MessageModifiers.apply(db, PendingModifier(kind: .edit, targetAuthor: ourAci, targetSentAt: t.sentAt, context: ctx,
                      payload: editBytes, storedAt: MessageStore.now()), ourAci: ourAci, keepIfMissing: false) == messageId
            else { throw ModifierError.notFound }
            let states = try Self.pendingSendStates(db, conversationId: original.chat, ourAci: ourAci)
            try MessageStore.updateJSON(db, messageId: messageId) { json in
                guard var history = json["editHistory"] as? [[String: Any]],
                      let index = history.firstIndex(where: { ($0["timestamp"] as? NSNumber)?.uint64Value == editTimestamp })
                else { throw ModifierError.notFound }
                history[index]["sendStateByConversationId"] = states
                json["editHistory"] = history
            }
            let plan = try DeliveryPlan(db, account: self.account, id: messageId, edit: editTimestamp, wire: payload)
            try plan.checkEdit(db, content: Signalservice_Content(serializedBytes: payload), bytes: payload, timestamp: editTimestamp)
            var job = ConversationJob.modifierSend(conversationId: t.conversationId, content: payload, timestamp: editTimestamp)
            job.delivery = plan
            try JobQueue.insert(db, queueType: ConversationJob.queueType, payload: job)
        }
        jobs.poke()
    }

    // MARK: polls

    /// `enqueuePollCreateForSend`
    @discardableResult
    public func createPoll(question: String, options: [String], allowMultiple: Bool, conversationId: String, timestamp: UInt64? = nil) async throws -> String {
        var p = Signalservice_DataMessage.PollCreate()
        p.question = question
        p.options = options
        p.allowMultiple = allowMultiple
        guard MessageModifiers.pollJSON(p) != nil else { throw ModifierError.notAllowed("poll needs a question and 2–10 options") }
        let pollBytes = try p.serializedBytes() as Data
        let sentAt = timestamp ?? UInt64(MessageStore.now())
        let ourAci = account.aci, device = account.deviceId
        let id = try await database.pool.write { db -> String in
            let states = try Self.pendingSendStates(db, conversationId: conversationId, ourAci: ourAci)
            let poll = MessageModifiers.pollJSON(try Signalservice_DataMessage.PollCreate(serializedBytes: pollBytes)) ?? [:]
            let messageId = try MessageStore.insert(db, .init(conversationId: conversationId, type: "outgoing", body: "", sentAt: sentAt, source: ourAci,
                                                              sourceDevice: device, serverGuid: nil, serverTimestamp: nil, unidentified: false,
                                                              extra: ["poll": poll, "sendStateByConversationId": states]))
            try JobQueue.insert(db, queueType: ConversationJob.queueType, payload: ConversationJob.queued(db, account: self.account, conversationId: conversationId, messageId: messageId))
            return messageId
        }
        jobs.poke()
        return id
    }

    static func pendingSendStates(_ db: Database, conversationId: String, ourAci: String) throws -> [String: Any] {
        var states: [String: Any] = [:]
        if let g = try GroupStore.load(db, conversationId: conversationId), let state = g.state {
            for m in state.membersV2 where m.aci != ourAci {
                states[try MessageStore.privateConversation(db, serviceId: m.aci)] = ["status": "Pending", "updatedAt": MessageStore.now()]
            }
        } else {
            states[conversationId] = ["status": "Pending", "updatedAt": MessageStore.now()]
        }
        return states
    }

    /// The poll of an outgoing message, for its DataMessage.
    func pollCreate(messageId: String) async throws -> Signalservice_DataMessage.PollCreate? {
        struct Poll: Decodable { var question: String; var options: [String]; var allowMultiple: Bool? }
        guard let s = try await database.pool.read({ try String.fetchOne($0, sql: "SELECT json ->> '$.poll' FROM messages WHERE id = ?", arguments: [messageId]) }),
              let poll = try? JSONDecoder().decode(Poll.self, from: Data(s.utf8)) else { return nil }
        var p = Signalservice_DataMessage.PollCreate()
        p.question = poll.question
        p.options = poll.options
        p.allowMultiple = poll.allowMultiple ?? false
        return p
    }

    /// `enqueuePollVoteForSend`: our vote (no options = retract); each vote counts up.
    public func vote(on messageId: String, optionIndexes: [Int], timestamp: UInt64? = nil) async throws {
        let t = try await targetInfo(messageId)
        let ourAci = account.aci
        let previous = try await database.pool.write { db -> UInt32 in
            guard let s = try String.fetchOne(db, sql: "SELECT json ->> '$.poll' FROM messages WHERE id = ?", arguments: [messageId]),
                  let poll = try MessageStore.jsonObject(s) as [String: Any]?, let votes = poll["votes"] as? [[String: Any]] else { return 0 }
            let me = try MessageStore.privateConversation(db, serviceId: ourAci)
            return (votes.first { $0["fromConversationId"] as? String == me }?["voteCount"] as? NSNumber)?.uint32Value ?? 0
        }
        var v = Signalservice_DataMessage.PollVote()
        v.targetAuthorAciBinary = StorageLocal.uuidBytes(t.author) ?? Data()
        v.targetSentTimestamp = t.sentAt
        v.optionIndexes = optionIndexes.map { UInt32($0) }
        v.voteCount = previous + 1
        var data = baseDataMessage(t, timestamp: timestamp ?? UInt64(MessageStore.now()))
        data.pollVote = v
        try await queueModifier(t, data: data, local: [.pollVote: try v.serializedBytes()])
    }

    /// `enqueuePollTerminateForSend`: ends one of our polls.
    public func endPoll(_ messageId: String, timestamp: UInt64? = nil) async throws {
        let t = try await targetInfo(messageId)
        guard t.author == account.aci else { throw ModifierError.notAllowed("only the poll's author ends it") }
        var p = Signalservice_DataMessage.PollTerminate()
        p.targetSentTimestamp = t.sentAt
        var data = baseDataMessage(t, timestamp: timestamp ?? UInt64(MessageStore.now()))
        data.pollTerminate = p
        try await queueModifier(t, data: data, local: [.pollTerminate: Data()])
    }

    // MARK: pins

    /// `sendPinMessage` (nil duration: forever).
    public func pin(_ messageId: String, durationSeconds: UInt32? = nil, timestamp: UInt64? = nil) async throws {
        let t = try await targetInfo(messageId)
        var p = Signalservice_DataMessage.PinMessage()
        p.targetAuthorAciBinary = StorageLocal.uuidBytes(t.author) ?? Data()
        p.targetSentTimestamp = t.sentAt
        if let durationSeconds { p.pinDurationSeconds = durationSeconds } else { p.pinDurationForever = true }
        var data = baseDataMessage(t, timestamp: timestamp ?? UInt64(MessageStore.now()))
        data.pinMessage = p
        try await queueModifier(t, data: data, local: [.pin: try p.serializedBytes()])
    }

    public func unpin(_ messageId: String, timestamp: UInt64? = nil) async throws {
        let t = try await targetInfo(messageId)
        var p = Signalservice_DataMessage.UnpinMessage()
        p.targetAuthorAciBinary = StorageLocal.uuidBytes(t.author) ?? Data()
        p.targetSentTimestamp = t.sentAt
        var data = baseDataMessage(t, timestamp: timestamp ?? UInt64(MessageStore.now()))
        data.unpinMessage = p
        try await queueModifier(t, data: data, local: [.unpin: Data()])
    }

    // MARK: view-once

    /// Only the writer which actually erased the row may send the sync or authorize
    /// presentation. The ID-only operation is also used to mark a message viewed.
    @discardableResult
    public func openViewOnce(_ messageId: String) async throws -> Bool {
        try await consumeViewOnce(messageId, matching: nil) != nil
    }

    /// Bind an open to the timeline item and the attachment that was decoded.
    public func openViewOnce(_ message: TimelineMessage) async throws -> ViewOnceGrant? {
        try await consumeViewOnce(message.id, matching: message)
    }

    private func consumeViewOnce(_ id: String, matching message: TimelineMessage?) async throws -> ViewOnceGrant? {
        let grant = try await database.pool.write { db in
            try Task.checkCancellation()
            return try self.claimViewOnce(db, id: id, matching: message, now: self.database.mediaClock.checkpoint(db))
        }
        guard let grant else { return nil }
        let ourAci = account.aci
        var open = Signalservice_SyncMessage.ViewOnceOpen()
        open.senderAciBinary = StorageLocal.uuidBytes(grant.author) ?? Data()
        open.timestamp = grant.sentAt
        var s = Self.syncMessage()
        s.viewOnceOpen = open
        try await sendToSelf(s, timestamp: UInt64(MessageStore.now()), urgent: false, messageIds: [])
        if grant.author != ourAci, try await database.pool.read({ try Items.get($0, "read-receipt-setting", as: Bool.self) }) ?? false {
            try await jobs.enqueue(queueType: ConversationJob.queueType, payload: ConversationJob.receipts(
                .viewed, [ReceiptTarget(messageId: id, conversationId: grant.conversation, senderAci: grant.author, timestamp: grant.sentAt)]))
        }
        return grant
    }

    public final class ViewOnceGrant: Sendable {
        fileprivate let owner: Messenger
        fileprivate let id: String
        fileprivate let conversation: String
        fileprivate let author: String
        fileprivate let sentAt: UInt64
        fileprivate let expiresAt: Int64
        fileprivate let unused = Mutex(true)

        fileprivate init(owner: Messenger, id: String, conversation: String, author: String, sentAt: UInt64, expiresAt: Int64) {
            self.owner = owner
            self.id = id
            self.conversation = conversation
            self.author = author
            self.sentAt = sentAt
            self.expiresAt = expiresAt
        }
    }

    private func ownsViewOnceStore(_ db: Database) throws -> Bool {
        guard let active = try Account.load(db) else { return false }
        return active.aci == account.aci && active.deviceId == account.deviceId &&
            SignalCrypto.constantTimeEqual(active.aciIdentity.publicKey.serialize(), account.aciIdentity.publicKey.serialize())
    }

    /// Resolve by row ID in the same writer that consumes the message. No stale
    /// target or different attachment at the same location can win the claim.
    func claimViewOnce(_ db: Database, id: String, matching message: TimelineMessage?, now: Int64) throws -> ViewOnceGrant? {
        guard try ownsViewOnceStore(db),
              let row = try Row.fetchOne(db, sql: """
                SELECT conversationId, sourceServiceId, sent_at, expiresAt, readStatus, json
                FROM messages WHERE id = ? AND type = 'incoming' AND expiresAt > ?
                """, arguments: [id, now]),
              let author: String = row["sourceServiceId"], let sentAt: Int64 = row["sent_at"],
              let timestamp = UInt64(exactly: sentAt) else { return nil }
        let conversation: String = row["conversationId"]
        let json = try MessageStore.jsonObject(row["json"])
        let target = MessageModifiers.Target(id: id, conversationId: conversation, type: "incoming", sentAt: sentAt,
            serverTimestamp: (json["serverTimestamp"] as? NSNumber)?.int64Value, json: json)
        guard VerifiedPolicy.viewOnce(marked: json["isViewOnce"] as? Bool == true,
                                      erased: json["isErased"] as? Bool == true,
                                      viewed: (row["readStatus"] as Int?) == ReadStatus.viewed.rawValue,
                                      deleted: target.deletedForEveryone) else { return nil }
        if let message {
            guard message.id == id, message.conversationId == conversation, message.sentAt == sentAt,
                  message.author == author, message.direction == .incoming, message.isViewOnce,
                  !message.isViewed, !message.isDeleted, !message.isErased,
                  let item = message.attachments.first, item.location.messageId == id,
                  item.location.type == .attachment, item.location.editHistoryIndex == -1,
                  item.attachment.isDownloaded,
                  let current = try MessageAttachments.fetch(db, item.location),
                  current.path == item.attachment.path, current.localKey == item.attachment.localKey,
                  current.version == item.attachment.version, current.hasSameDownloadSource(as: item.attachment)
            else { return nil }
        }
        try Task.checkCancellation()
        guard try MessageModifiers.eraseViewOnce(db, target) else { return nil }
        return ViewOnceGrant(owner: self, id: id, conversation: conversation, author: author,
                             sentAt: timestamp, expiresAt: row["expiresAt"])
    }

    /// Final synchronous read before installing the in-memory viewer. The winning
    /// transaction erased the attachment, so a normal file permission check cannot apply.
    public func takeViewOncePresentation(_ grant: ViewOnceGrant, messageId: String) throws -> Bool {
        guard grant.owner === self, grant.id == messageId, !Task.isCancelled else { return false }
        let first = grant.unused.withLock { unused in
            defer { unused = false }
            return unused
        }
        guard first else { return false }
        return try database.pool.read { db in
            let now = try database.mediaClock.now(db)
            guard now < grant.expiresAt, try ownsViewOnceStore(db) else { return false }
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM messages WHERE id = ? AND conversationId = ?
                    AND sourceServiceId = ? AND sent_at = ? AND type = 'incoming'
                    AND readStatus = ? AND expiresAt > ?
                    AND json ->> '$.isViewOnce' = 1 AND json ->> '$.isErased' = 1
                    AND COALESCE(json ->> '$.deletedForEveryone', 0) = 0)
                """, arguments: [grant.id, grant.conversation, grant.author, Int64(grant.sentAt),
                                  ReadStatus.viewed.rawValue, now]) ?? false
        }
    }

    // MARK: the send job

    /// Sends a prepared Content to the conversation's recipients, then the transcript.
    func sendModifier(_ job: ConversationJob) async throws {
        guard let conversationId = job.conversationId, let b64 = job.content, let bytes = Data(base64Encoded: b64), let timestamp = job.timestamp else {
            throw JobError.permanent("malformed job")
        }
        let content = try Signalservice_Content(serializedBytes: bytes)
        let ourAci = account.aci
        let target = try await database.pool.read { db -> (group: GroupStore.Stored?, serviceId: String?) in
            // A queued pin can outlive the conversation's acceptance.
            if content.dataMessage.hasPinMessage || content.dataMessage.hasUnpinMessage {
                guard try ConversationState.isAccepted(db, conversationId: conversationId, ourAci: ourAci) else {
                    throw JobError.permanent("cannot pin in a pending message request")
                }
            }
            return (try GroupStore.load(db, conversationId: conversationId),
                    try String.fetchOne(db, sql: "SELECT serviceId FROM conversations WHERE id = ?", arguments: [conversationId]))
        }
        var outgoing = OutgoingPayload(content: content, timestamp: timestamp)
        var ids = [String]()
        var allowed: Set<String>?
        var revisionPlan: DeliveryPlan?
        if case .editMessage? = content.content {
            let groupId = target.group?.keys.groupId ?? Data()
            let plan = try await database.pool.read { db in
                if let plan = job.delivery { return plan }
                // Legacy edit jobs carry the target timestamp in the serialized message.
                guard let id = try MessageStore.find(db, author: ourAci, sentAt: content.editMessage.targetSentTimestamp)
                else { throw ModifierError.notFound }
                return try DeliveryPlan(db, account: self.account, id: id, edit: timestamp, wire: bytes)
            }
            allowed = try await database.pool.read { db in
                try plan.checkEdit(db, content: content, bytes: bytes, timestamp: timestamp)
                return try plan.targets(db, owner: .init(self.account), chat: conversationId, groupId: groupId)
            }
            revisionPlan = plan
            ids = [plan.parent.id]
            outgoing.delivery = .queued(plan, editFiles: content.editMessage.dataMessage.attachments)
        } else if job.delivery != nil { throw JobError.permanent("missing edit") }
        var sent = Signalservice_SyncMessage.Sent()
        sent.timestamp = timestamp
        if let group = target.group, let state = group.state {
            let recipients = state.membersV2.map(\.aci).filter { $0 != ourAci && (allowed?.contains($0) ?? true) }
            let result = try await groupSender.send(outgoing, keys: group.keys, recipients: recipients, messageIds: ids)
            let delivered = Set(result.senderKeyRecipients + result.normalRecipients).subtracting(result.unregistered)
            if let revisionPlan {
                try await database.pool.write { try revisionPlan.acknowledge($0, delivered: delivered) }
            }
            sent.unidentifiedStatus = delivered.compactMap { aci in
                var st = Signalservice_SyncMessage.Sent.UnidentifiedDeliveryStatus()
                guard let b = try? ServiceId.parseFrom(serviceIdString: aci).serviceIdBinary else { return nil }
                st.destinationServiceIDBinary = b
                st.unidentified = result.senderKeyRecipients.contains(aci)
                return st
            }
        } else if let serviceId = target.serviceId {
            if let revisionPlan, revisionPlan.recipients[conversationId] != serviceId {
                throw JobError.permanent("edit recipient changed")
            }
            if serviceId != ourAci && (allowed?.contains(serviceId) ?? true) {
                let result: SendResult
                do {
                    result = try await sender.send(outgoing, to: serviceId, messageIds: ids)
                } catch let e as SendError {
                    if case .untrustedIdentities = e { throw e }   // handled by `run`
                    throw JobError.permanent("\(e)")
                }
                if let revisionPlan {
                    try await database.pool.write { try revisionPlan.acknowledge($0, delivered: [serviceId]) }
                }
                var st = Signalservice_SyncMessage.Sent.UnidentifiedDeliveryStatus()
                st.destinationServiceIDBinary = try ServiceId.parseFrom(serviceIdString: serviceId).serviceIdBinary
                st.unidentified = result.sealed
                sent.unidentifiedStatus = [st]
            }
            sent.destinationServiceIDBinary = try ServiceId.parseFrom(serviceIdString: serviceId).serviceIdBinary
        } else {
            throw JobError.permanent("conversation \(conversationId) has no recipients")
        }
        switch content.content {
        case .dataMessage(let m): sent.message = m
        case .editMessage(let e): sent.editMessage = e
        default: return
        }
        var sync = Self.syncMessage()
        sync.sent = sent
        try await sendToSelf(sync, timestamp: timestamp, urgent: false, messageIds: ids)
    }
}
