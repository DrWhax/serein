// Changes that target an existing message (ts/messageModifiers/*): reactions, delete for
// everyone (and admin delete), edits, poll votes and terminations, pins, view-once opens.
//
// A modifier names its target by (author ACI, sent timestamp); an edited message also answers
// to the timestamps of its edits (`getMessageSentTimestampSet`). A modifier whose target has
// not arrived yet is kept (upstream keeps it in memory with its envelope in the receive cache;
// here it is persisted, for 48 hours, at most 500) and applied when the target is stored.

import Foundation
import GRDB
import LibSignalClient
import SignalProtos
import SignalText

public enum ModifierSource: String, Codable, Sendable {
    /// Someone else's message.
    case someoneElse
    /// SyncMessage.Sent from another of our devices.
    case sync
    /// Made on this device.
    case thisDevice
}

/// The message carrying a modifier.
struct ModifierContext: Codable, Sendable {
    var sender: String
    var timestamp: UInt64
    var serverTimestamp: UInt64
    /// The conversation the modifier was sent in (a group, or the 1:1 with the sender / the
    /// sync's destination).
    var conversationId: String
    var source: ModifierSource
    var linked: LinkedRecipients? = nil
}

struct PendingModifier: Codable, Sendable {
    enum Kind: String, Codable { case reaction, delete, adminDelete, edit, pollVote, pollTerminate, pin, unpin, viewOnceOpen }
    var kind: Kind
    var targetAuthor: String
    var targetSentAt: UInt64
    var context: ModifierContext
    /// The modifier's proto (Reaction, EditMessage, …), serialized.
    var payload: Data
    var storedAt: Int64
}

enum MessageModifiers {
    static let pendingKey = "pendingMessageModifiers"
    static let pendingLimit = 500
    static let pendingMaxAge: Int64 = 48 * 3_600_000

    struct Target {
        var id: String
        var conversationId: String
        var type: String
        var sentAt: Int64
        var serverTimestamp: Int64?
        var json: [String: Any]
        var deletedForEveryone: Bool { json["deletedForEveryone"] as? Bool ?? false }
    }

    /// `findMessageModifierTarget`: by author and any of the message's sent timestamps.
    static func target(_ db: Database, author: String, sentAt: UInt64) throws -> Target? {
        let row = try Row.fetchOne(db, sql: """
            SELECT id, conversationId, type, sent_at, json FROM messages WHERE sourceServiceId = ? AND sent_at = ?
            UNION ALL
            SELECT m.id, m.conversationId, m.type, m.sent_at, m.json FROM edited_messages e JOIN messages m ON m.id = e.messageId
            WHERE m.sourceServiceId = ? AND e.sentAt = ?
            LIMIT 1
            """, arguments: [author, Int64(sentAt), author, Int64(sentAt)])
        guard let row else { return nil }
        let json = try MessageStore.jsonObject(row["json"])
        return Target(id: row["id"], conversationId: row["conversationId"], type: row["type"], sentAt: row["sent_at"],
                      serverTimestamp: (json["serverTimestamp"] as? NSNumber)?.int64Value, json: json)
    }

    // MARK: pending

    static func keep(_ db: Database, _ p: PendingModifier, limit: Int = pendingLimit, now: Int64 = MessageStore.now()) throws {
        let list = try Items.get(db, pendingKey, as: [PendingModifier].self) ?? []
        try Items.set(db, pendingKey, kept(list, adding: p, limit: limit, now: now))
    }

    /// The waiting list after `p` joins it: entries older than `pendingMaxAge` go; over the
    /// limit, the sender with the most entries waiting loses its oldest, so one sender's flood
    /// cannot push out another's waiting delete.
    static func kept(_ list: [PendingModifier], adding p: PendingModifier, limit: Int, now: Int64) -> [PendingModifier] {
        var list = list.filter { now - $0.storedAt <= pendingMaxAge }
        list.append(p)
        while list.count > max(limit, 0), !list.isEmpty {
            let counts = Dictionary(list.map { ($0.context.sender, 1) }, uniquingKeysWith: +)
            let most = counts.values.max() ?? 0
            guard let i = list.firstIndex(where: { counts[$0.context.sender] == most }) else { break }
            list.remove(at: i)
        }
        return list
    }

    /// Applies the modifiers that were waiting for this message (author, sent_at).
    static func applyPending(_ db: Database, author: String, sentAt: UInt64, ourAci: String) throws {
        guard var list = try Items.get(db, pendingKey, as: [PendingModifier].self), !list.isEmpty else { return }
        let matching = list.filter { $0.targetAuthor == author && $0.targetSentAt == sentAt }
        guard !matching.isEmpty else { return }
        list.removeAll { $0.targetAuthor == author && $0.targetSentAt == sentAt }
        try Items.set(db, pendingKey, list)
        // In their timestamps' order; equal ones in the order they came (a stable sort). Poll
        // votes and ends come after, in the order they were received: a vote that arrived after
        // the poll's end does not count, whatever its timestamp says.
        let isPoll = { (p: PendingModifier) in p.kind == .pollVote || p.kind == .pollTerminate }
        // Desktop queues early linked edits in arrival order after saving
        // the original. The ordinary modifier queue keeps its existing order.
        let linked = matching.filter { $0.context.linked != nil }
        let ordered = matching.filter { !isPoll($0) && $0.context.linked == nil }.enumerated()
            .sorted { ($0.element.context.timestamp, $0.offset) < ($1.element.context.timestamp, $1.offset) }.map(\.element) + matching.filter(isPoll) + linked
        for p in ordered {
            _ = try apply(db, p, ourAci: ourAci, keepIfMissing: false)
        }
    }

    /// Runs a modifier now, or keeps it until its target arrives. Returns the target's id.
    @discardableResult
    static func apply(_ db: Database, _ p: PendingModifier, ourAci: String, keepIfMissing: Bool = true) throws -> String? {
        guard let t = try target(db, author: p.targetAuthor, sentAt: p.targetSentAt) else {
            if keepIfMissing { try keep(db, p) }
            return nil
        }
        let ok: Bool
        switch p.kind {
        case .reaction: ok = try applyReaction(db, t, try Signalservice_DataMessage.Reaction(serializedBytes: p.payload), p.context, ourAci: ourAci)
        case .delete: ok = try applyDelete(db, t, p.context, admin: false, ourAci: ourAci)
        case .adminDelete: ok = try applyDelete(db, t, p.context, admin: true, ourAci: ourAci)
        case .edit:
            let edit = try Signalservice_EditMessage(serializedBytes: p.payload)
            ok = try applyEdit(db, t, edit, p.context, ourAci: ourAci)
            // Modifiers that named this revision before it arrived (upstream applies the
            // waiting edits after an edit: `Edits.forMessage`).
            if ok { try applyPending(db, author: p.context.sender, sentAt: edit.dataMessage.timestamp, ourAci: ourAci) }
        case .pollVote: ok = try applyPollVote(db, t, try Signalservice_DataMessage.PollVote(serializedBytes: p.payload), p.context, ourAci: ourAci)
        case .pollTerminate: ok = try applyPollTerminate(db, t, p.context, ourAci: ourAci)
        case .pin: ok = try applyPin(db, t, try Signalservice_DataMessage.PinMessage(serializedBytes: p.payload), p.context, ourAci: ourAci)
        case .unpin: ok = try applyUnpin(db, t, p.context, ourAci: ourAci)
        case .viewOnceOpen: ok = try eraseViewOnce(db, t)
        }
        return ok ? t.id : nil
    }

    // MARK: checks

    /// `isValidSenderAciForConversation`: a contact can only act in our 1:1 with them, a group
    /// member in their group; we can act anywhere.
    static func senderBelongs(_ db: Database, sender: String, conversationId: String, ourAci: String) throws -> Bool {
        if sender == ourAci { return true }
        if let g = try GroupStore.load(db, conversationId: conversationId) { return g.state?.isMember(sender) ?? false }
        return try String.fetchOne(db, sql: "SELECT serviceId FROM conversations WHERE id = ?", arguments: [conversationId]) == sender
    }

    static func isBlocked(_ db: Database, conversationId: String, sender: String) throws -> Bool {
        try BlockedList.contains(db, contact: sender) || BlockedList.contains(db, conversationId: conversationId)
    }

    /// Someone else's modifier is sent in its target's conversation; ours (another of our
    /// devices, or this one) may act anywhere (`isValidSenderAciForConversation`).
    static func inTargetConversation(_ t: Target, _ c: ModifierContext) -> Bool {
        t.conversationId == c.conversationId || c.source != .someoneElse
    }

    /// For our outgoing target: the reacting contact must have been sent it (`isSent`).
    static func wasSent(_ t: Target, to conversationId: String) -> Bool {
        let states = t.json["sendStateByConversationId"] as? [String: [String: Any]] ?? [:]
        guard let status = states[conversationId]?["status"] as? String else { return false }
        return ["Sent", "Delivered", "Read", "Viewed", "Skipped"].contains(status)
    }

    static func conversationOf(_ db: Database, sender: String) throws -> String { try MessageStore.privateConversation(db, serviceId: sender) }

    // MARK: reactions (Reactions.preload.ts handleReaction)

    static func applyReaction(_ db: Database, _ t: Target, _ r: Signalservice_DataMessage.Reaction, _ c: ModifierContext, ourAci: String) throws -> Bool {
        let single = t.json["isViewOnce"] as? Bool
        let local = c.sender == ourAci, same = t.conversationId == c.conversationId
        // Preserve the order and short-circuiting of the database reads.
        let lookup = !t.deletedForEveryone && single != true && !local && same
        let member = try lookup && senderBelongs(db, sender: c.sender, conversationId: t.conversationId, ourAci: ourAci)
        let blocked = try member && isBlocked(db, conversationId: t.conversationId, sender: c.sender)
        guard PolicyAdapter.reaction(deleted: t.deletedForEveryone, single: single, local: local, same: same,
                                     member: member, blocked: blocked) else { return false }
        if !local, t.type == "outgoing", !wasSent(t, to: try conversationOf(db, sender: c.sender)) { return false }
        let fromId = try conversationOf(db, sender: c.sender)
        var reactions = t.json["reactions"] as? [[String: Any]] ?? []
        let previous = reactions.first { $0["fromId"] as? String == fromId }
        // A sync never replaces a newer reaction of ours.
        if c.source == .sync, let prev = previous, (prev["timestamp"] as? NSNumber)?.uint64Value ?? 0 > c.timestamp { return false }
        reactions.removeAll { $0["fromId"] as? String == fromId }
        if !r.remove {
            reactions.append(["emoji": r.emoji, "fromId": fromId, "targetAuthorAci": t.json["sourceServiceId"] ?? "", "targetTimestamp": t.sentAt,
                              "timestamp": c.timestamp])
        }
        try MessageStore.updateJSON(db, messageId: t.id) { $0["reactions"] = reactions }
        try db.execute(sql: "DELETE FROM reactions WHERE messageId = ? AND fromId = ?", arguments: [t.id, fromId])
        if !r.remove {
            let receivedAt = try Int64.fetchOne(db, sql: "SELECT received_at FROM messages WHERE id = ?", arguments: [t.id]) ?? 0
            // Unread: someone else reacting to one of our messages (notifications).
            let unread = c.sender != ourAci && t.type == "outgoing"
            try db.execute(sql: """
                INSERT INTO reactions (conversationId, emoji, fromId, messageReceivedAt, targetAuthorAci, targetTimestamp, unread, messageId, timestamp)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [t.conversationId, r.emoji, fromId, receivedAt, t.json["sourceServiceId"] as? String, t.sentAt, unread ? 1 : 0, t.id,
                                 Int64(c.timestamp)])
        }
        return true
    }

    // MARK: delete for everyone (canReceiveDeleteForEveryone + applyDeleteForEveryone)

    static let deleteGracePeriod: Int64 = 86_400_000

    static func deleteMaxAge(_ db: Database, admin: Bool) throws -> Int64 {
        let key = admin ? "global.adminDeleteMaxAgeInSeconds" : "global.normalDeleteMaxAgeInSeconds"
        if let s = try RemoteConfig.int(db, key), s > 0 { return Int64(s) * 1000 }
        return 86_400_000
    }

    static func applyDelete(_ db: Database, _ t: Target, _ c: ModifierContext, admin: Bool, ourAci: String) throws -> Bool {
        guard !t.deletedForEveryone, inTargetConversation(t, c), t.json["sms"] as? Bool != true,
              ["incoming", "outgoing", "story"].contains(t.type) else { return false }
        if let peer = try String.fetchOne(db, sql: "SELECT serviceId FROM conversations WHERE id = ?", arguments: [t.conversationId]),
           peer == ourAci || StorageLocal.isReserved(peer) { return false }
        let group = try GroupStore.load(db, conversationId: t.conversationId)
        guard PolicyAdapter.deletion(terminated: group?.state?.terminated, admin: admin,
                                     isAdmin: group?.state?.isAdmin(c.sender),
                                     author: t.json["sourceServiceId"] as? String == c.sender) else { return false }
        let age = abs(Int64(c.serverTimestamp) - (t.serverTimestamp ?? t.sentAt))
        guard age <= (try deleteMaxAge(db, admin: admin)) + deleteGracePeriod else { return false }
        try erase(db, t.id) { json in
            json["deletedForEveryone"] = true
            json["reactions"] = []
            if admin { json["deletedForEveryoneByAdminAci"] = c.sender }
        }
        return true
    }

    /// Invalidate cached payloads and copies made by quoting this exact
    /// author and timestamp. A private reply also binds the source group.
    static func removeCopies(_ db: Database, _ id: String) throws {
        try db.execute(sql: """
            UPDATE conversations SET json = json_remove(json, '$.quotedMessageId')
            WHERE json_extract(json, '$.quotedMessageId') = ?
            """, arguments: [id])
        func forgetPayload(_ message: String) throws {
            try db.execute(sql: """
                DELETE FROM sendLogPayloads WHERE id IN
                  (SELECT payloadId FROM sendLogMessageIds WHERE messageId = ?)
                """, arguments: [message])
        }
        try forgetPayload(id)
        guard let row = try Row.fetchOne(db, sql: """
            SELECT m.type, m.sourceServiceId, m.sent_at, m.conversationId, c.groupId
            FROM messages m JOIN conversations c ON c.id = m.conversationId
            WHERE m.id = ? AND m.type IN ('incoming', 'outgoing')
            """, arguments: [id]) else { return }
        let owner: String? = try Items.get(db, "uuid_id")
        let author: String? = (row["type"] as String) == "outgoing"
            ? owner?.split(separator: ".").first.map(String.init) : row["sourceServiceId"]
        guard let author, let timestamp: Int64 = row["sent_at"] else { return }
        let ids = try String.fetchAll(db, sql: """
            SELECT id FROM messages
            WHERE json_extract(json, '$.quote.id') = ?
              AND json_extract(json, '$.quote.authorAci') = ? COLLATE NOCASE
              AND ((conversationId = ? AND json_extract(json, '$.quote.groupId') IS NULL)
                   OR json_extract(json, '$.quote.groupId') = ?)
            """, arguments: [timestamp, author, row["conversationId"] as String, row["groupId"] as String?])
        for reply in ids {
            try db.execute(sql: "UPDATE messages SET json = json_remove(json, '$.quote') WHERE id = ?", arguments: [reply])
            try db.execute(sql: "DELETE FROM attachment_downloads WHERE messageId = ? AND attachmentType = 'quote'", arguments: [reply])
            try db.execute(sql: "DELETE FROM message_attachments WHERE messageId = ? AND attachmentType = 'quote'", arguments: [reply])
            try forgetPayload(reply)
        }
    }

    /// `eraseMessageContents`: body, attachments, previews, quote, sticker, poll, edit history.
    static func erase(_ db: Database, _ id: String, _ extra: (inout [String: Any]) -> Void = { _ in }) throws {
        try removeCopies(db, id)
        try MessageStore.updateJSON(db, messageId: id) { json in
            for k in ["body", "attachments", "preview", "quote", "sticker", "contact", "poll", "editHistory", "bodyRanges", "giftBadge"] { json[k] = nil }
            json["isErased"] = true
            extra(&json)
        }
        try db.execute(sql: "UPDATE messages SET body = NULL, isErased = 1, hasAttachments = 0, hasFileAttachments = 0, hasVisualMediaAttachments = 0 WHERE id = ?",
                       arguments: [id])
        try db.execute(sql: "DELETE FROM messages_fts WHERE rowid = (SELECT rowid FROM messages WHERE id = ?)", arguments: [id])
        for table in ["message_attachments", "attachment_downloads", "reactions", "edited_messages", "mentions", "sticker_references"] {
            try db.execute(sql: "DELETE FROM \(table) WHERE messageId = ?", arguments: [id])
        }
        try db.execute(sql: "DELETE FROM pinnedMessages WHERE messageId = ?", arguments: [id])
    }

    // MARK: edits (handleEditMessage)

    static let maxEditAge: Int64 = 2 * 86_400_000
    /// `MESSAGE_MAX_EDIT_COUNT` (ts/util/canEditMessage.dom.ts)
    public static let maxEditCount = 10

    /// `handleEditMessage`: an edit is made by the message's author, in its conversation (from
    /// any device), to a message not deleted for everyone, erased, view-once, a contact share
    /// or a voice message.
    static func editable(_ db: Database, _ t: Target) throws -> Bool {
        guard t.type == "incoming" || t.type == "outgoing",
              !t.deletedForEveryone, t.json["isErased"] as? Bool != true, t.json["isViewOnce"] as? Bool != true,
              (t.json["contact"] as? [Any])?.isEmpty ?? true else { return false }
        return try Int.fetchOne(db, sql: """
            SELECT 1 FROM message_attachments WHERE messageId = ? AND attachmentType = 'attachment' AND flags IS NOT NULL AND (flags & 1) != 0 LIMIT 1
            """, arguments: [t.id]) == nil
    }

    /// Desktop handleEditMessage compares against the entire revision history.
    static func hasRevision(_ t: Target, _ timestamp: UInt64) -> Bool {
        if UInt64(exactly: t.sentAt) == timestamp ||
            (t.json["editMessageTimestamp"] as? NSNumber)?.uint64Value == timestamp { return true }
        return (t.json["editHistory"] as? [[String: Any]])?.contains {
            ($0["timestamp"] as? NSNumber)?.uint64Value == timestamp
        } == true
    }

    static func applyEdit(_ db: Database, _ t: Target, _ edit: Signalservice_EditMessage, _ c: ModifierContext, ourAci: String) throws -> Bool {
        guard try editable(db, t), t.json["sourceServiceId"] as? String == c.sender, t.conversationId == c.conversationId,
              abs(Int64(c.serverTimestamp == 0 ? c.timestamp : c.serverTimestamp) - (t.serverTimestamp ?? t.sentAt)) <= maxEditAge
                || c.source != .someoneElse
        else { return false }
        // Not for a blocked group (or from a blocked contact), also when it waited for its target.
        if c.source == .someoneElse, try isBlocked(db, conversationId: t.conversationId, sender: c.sender) { return false }
        if c.linked != nil, try LinkedRecipients.visibleBody(db, id: t.id, now: MessageStore.now()) == nil { return false }
        let m = edit.dataMessage
        guard !hasRevision(t, m.timestamp) else { return false }
        guard try MessageStore.applyEdit(db, author: c.sender, targetSentAt: UInt64(t.sentAt), newBody: m.body, editSentAt: m.timestamp) != nil else { return false }
        let ranges = MessageReceiver.bodyRangesJSON(m.bodyRanges)
        try MessageStore.updateJSON(db, messageId: t.id) { json in
            json["preview"] = nil
            if let linked = c.linked, var history = json["editHistory"] as? [[String: Any]], !history.isEmpty {
                history[0]["sendStateByConversationId"] = linked.states
                json["editHistory"] = history
            }
            // The edit's mentions and styles replace the previous revision's.
            json["bodyRanges"] = ranges.isEmpty ? nil : ranges
            if c.source != .someoneElse { json["readStatus"] = ReadStatus.read.rawValue }
        }
        try MessageStore.replaceIncomingBodyAttachment(db, messageId: t.id, conversationId: t.conversationId, sentAt: t.sentAt, attachments: m.attachments)
        if !m.preview.isEmpty {
            try db.execute(sql: "DELETE FROM message_attachments WHERE messageId = ? AND attachmentType = 'preview'", arguments: [t.id])
            try MessageStore.storePreviews(db, messageId: t.id, conversationId: t.conversationId, sentAt: t.sentAt, messageType: t.type, body: m.body, m.preview)
        }
        return true
    }

    // MARK: polls (Polls.preload.ts)

    static func applyPollVote(_ db: Database, _ t: Target, _ v: Signalservice_DataMessage.PollVote, _ c: ModifierContext, ourAci: String) throws -> Bool {
        guard !t.deletedForEveryone, var poll = t.json["poll"] as? [String: Any], poll["terminatedAt"] == nil,
              try senderBelongs(db, sender: c.sender, conversationId: t.conversationId, ourAci: ourAci) else { return false }
        // `isValidPollVote`: someone else votes in the poll's conversation, which is not blocked,
        // and on our poll only if it was sent to them.
        if c.sender != ourAci {
            guard inTargetConversation(t, c), try !isBlocked(db, conversationId: t.conversationId, sender: c.sender) else { return false }
            if t.type == "outgoing", !wasSent(t, to: try conversationOf(db, sender: c.sender)) { return false }
        }
        let options = (poll["options"] as? [String])?.count ?? 0
        let indexes = Array(Set(v.optionIndexes.map(Int.init))).sorted()
        guard indexes.allSatisfy({ $0 < options }), (poll["allowMultiple"] as? Bool ?? false) || indexes.count <= 1 else { return false }
        let fromId = try conversationOf(db, sender: c.sender)
        var votes = poll["votes"] as? [[String: Any]] ?? []
        if let existing = votes.first(where: { $0["fromConversationId"] as? String == fromId }),
           (existing["voteCount"] as? NSNumber)?.uint32Value ?? 0 >= v.voteCount { return false }
        votes.removeAll { $0["fromConversationId"] as? String == fromId }
        if !indexes.isEmpty {
            votes.append(["fromConversationId": fromId, "optionIndexes": indexes, "voteCount": v.voteCount, "timestamp": c.timestamp])
        } else {
            // An empty vote retracts, but its count still orders later votes.
            votes.append(["fromConversationId": fromId, "optionIndexes": [Int](), "voteCount": v.voteCount, "timestamp": c.timestamp])
        }
        poll["votes"] = votes
        try MessageStore.updateJSON(db, messageId: t.id) { $0["poll"] = poll }
        return true
    }

    static func applyPollTerminate(_ db: Database, _ t: Target, _ c: ModifierContext, ourAci: String) throws -> Bool {
        guard var poll = t.json["poll"] as? [String: Any], poll["terminatedAt"] == nil, t.json["sourceServiceId"] as? String == c.sender,
              inTargetConversation(t, c) else { return false }
        poll["terminatedAt"] = c.timestamp
        try MessageStore.updateJSON(db, messageId: t.id) { $0["poll"] = poll }
        try ChatEventNotices.pollEnded(db, conversationId: t.conversationId, terminator: c.sender, question: poll["question"] as? String ?? "",
                                       pollTimestamp: t.sentAt, at: Int64(c.timestamp), ourAci: ourAci)
        return true
    }

    // MARK: pins (PinnedMessages.preload.ts)

    static func pinLimit(_ db: Database) throws -> Int { try RemoteConfig.int(db, "global.pinnedMessageLimit") ?? 3 }

    /// `validatePinnedMessageTarget`, for pins and unpins: not blocked, the sender belongs to the
    /// conversation (someone else's pin is sent in it) and may edit a group's attributes, and
    /// the message is not deleted or a gift badge.
    static func pinnable(_ db: Database, _ t: Target, _ c: ModifierContext, ourAci: String) throws -> Bool {
        guard !t.deletedForEveryone, t.json["giftBadge"] == nil, inTargetConversation(t, c),
              try !isBlocked(db, conversationId: t.conversationId, sender: c.sender),
              try senderBelongs(db, sender: c.sender, conversationId: t.conversationId, ourAci: ourAci) else { return false }
        // `canSenderEditGroupAttributes`: a member, an administrator unless attributes are open to members.
        if let g = try GroupStore.load(db, conversationId: t.conversationId) {
            guard let state = g.state, state.isMember(c.sender),
                  state.isAdmin(c.sender) || state.accessControl.attributes == GroupAccess.member else { return false }
        }
        return true
    }

    static func applyPin(_ db: Database, _ t: Target, _ p: Signalservice_DataMessage.PinMessage, _ c: ModifierContext, ourAci: String) throws -> Bool {
        guard try pinnable(db, t, c, ourAci: ourAci) else { return false }
        let pinnedAt = MessageStore.now()
        let expiresAt: Int64? = p.pinDurationForever || p.pinDurationSeconds == 0 ? nil : pinnedAt + Int64(p.pinDurationSeconds) * 1000
        let existed = try Int.fetchOne(db, sql: "SELECT 1 FROM pinnedMessages WHERE conversationId = ? AND messageId = ?", arguments: [t.conversationId, t.id]) != nil
        try db.execute(sql: """
            INSERT INTO pinnedMessages (conversationId, messageId, pinnedAt, expiresAt) VALUES (?, ?, ?, ?)
            ON CONFLICT(conversationId, messageId) DO UPDATE SET pinnedAt = excluded.pinnedAt, expiresAt = excluded.expiresAt
            """, arguments: [t.conversationId, t.id, pinnedAt, expiresAt])
        // `appendPinnedMessage(limit)`: the oldest pins beyond the limit go.
        try db.execute(sql: """
            DELETE FROM pinnedMessages WHERE conversationId = ? AND id NOT IN
              (SELECT id FROM pinnedMessages WHERE conversationId = ? ORDER BY pinnedAt DESC, id DESC LIMIT ?)
            """, arguments: [t.conversationId, t.conversationId, try pinLimit(db)])
        if !existed {
            try MessageStore.insert(db, .init(conversationId: t.conversationId, type: "pinned-message-notification", body: "", sentAt: c.timestamp,
                                              source: c.sender, sourceDevice: nil, serverGuid: nil, serverTimestamp: nil, unidentified: false,
                                              extra: ["pinMessage": ["targetSentTimestamp": t.sentAt, "targetAuthorAci": t.json["sourceServiceId"] ?? ""],
                                                      "readStatus": ReadStatus.read.rawValue, "seenStatus": SeenStatus.unseen.rawValue]))
        }
        return true
    }

    static func applyUnpin(_ db: Database, _ t: Target, _ c: ModifierContext, ourAci: String) throws -> Bool {
        guard try pinnable(db, t, c, ourAci: ourAci) else { return false }
        try db.execute(sql: "DELETE FROM pinnedMessages WHERE conversationId = ? AND messageId = ?", arguments: [t.conversationId, t.id])
        return db.changesCount > 0
    }

    /// Pins past their expiry (`pinnedMessagesCleanupService`).
    static func expirePins(_ db: Database, now: Int64 = MessageStore.now()) throws {
        try db.execute(sql: "DELETE FROM pinnedMessages WHERE expiresAt IS NOT NULL AND expiresAt <= ?", arguments: [now])
    }

    // MARK: view-once (ViewOnceOpenSyncs + markViewOnceMessageViewed)

    static func eraseViewOnce(_ db: Database, _ t: Target) throws -> Bool {
        guard t.json["isViewOnce"] as? Bool == true, t.json["isErased"] as? Bool != true else { return false }
        try erase(db, t.id) { json in
            json["readStatus"] = ReadStatus.viewed.rawValue
            json["seenStatus"] = SeenStatus.seen.rawValue
        }
        try db.execute(sql: "UPDATE messages SET readStatus = ?, seenStatus = ? WHERE id = ?", arguments: [ReadStatus.viewed.rawValue, SeenStatus.seen.rawValue, t.id])
        return true
    }

    // MARK: building modifiers from a DataMessage

    static func aci(_ binary: Data, _ string: String = "") -> String? { StorageLocal.aci(binary: binary, string: string) }

    /// The modifiers a DataMessage carries (it then has no content of its own).
    static func modifiers(of m: Signalservice_DataMessage, context c: ModifierContext) throws -> [PendingModifier] {
        let now = MessageStore.now()
        var out: [PendingModifier] = []
        func add(_ kind: PendingModifier.Kind, _ author: String?, _ sentAt: UInt64, _ payload: Data = Data()) {
            guard let author, sentAt > 0 else { return }
            out.append(PendingModifier(kind: kind, targetAuthor: author, targetSentAt: sentAt, context: c, payload: payload, storedAt: now))
        }
        if m.hasReaction, !m.reaction.emoji.isEmpty || m.reaction.remove {
            add(.reaction, aci(m.reaction.targetAuthorAciBinary, m.reaction.targetAuthorAci), m.reaction.targetSentTimestamp, try m.reaction.serializedBytes())
        }
        if m.hasDelete { add(.delete, c.sender, m.delete.targetSentTimestamp) }
        if m.hasAdminDelete { add(.adminDelete, aci(m.adminDelete.targetAuthorAciBinary), m.adminDelete.targetSentTimestamp) }
        if m.hasPollVote { add(.pollVote, aci(m.pollVote.targetAuthorAciBinary), m.pollVote.targetSentTimestamp, try m.pollVote.serializedBytes()) }
        if m.hasPollTerminate { add(.pollTerminate, c.sender, m.pollTerminate.targetSentTimestamp) }
        if m.hasPinMessage { add(.pin, aci(m.pinMessage.targetAuthorAciBinary), m.pinMessage.targetSentTimestamp, try m.pinMessage.serializedBytes()) }
        if m.hasUnpinMessage { add(.unpin, aci(m.unpinMessage.targetAuthorAciBinary), m.unpinMessage.targetSentTimestamp) }
        return out
    }

    /// `PollCreate` on a new message: its `poll` attribute (2–10 options, non-empty question).
    /// `PollCreateSchema` (ts/types/Polls.dom.ts): a question of at most 200 characters and
    /// 2 KiB, 2–10 options of at most 100 characters and 2 KiB each.
    static let pollQuestionMaxLengthReceive = 200
    static let pollOptionMaxLength = 100

    static func pollJSON(_ p: Signalservice_DataMessage.PollCreate) -> [String: Any]? {
        let options = p.options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !p.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, (2...10).contains(options.count), options.allSatisfy({ !$0.isEmpty }),
              p.question.count <= pollQuestionMaxLengthReceive, !LongText.isTooLong(p.question),
              p.options.allSatisfy({ $0.count <= pollOptionMaxLength && !LongText.isTooLong($0) })
        else { return nil }
        return ["question": p.question, "options": options, "allowMultiple": p.allowMultiple, "votes": [[String: Any]]()]
    }
}
