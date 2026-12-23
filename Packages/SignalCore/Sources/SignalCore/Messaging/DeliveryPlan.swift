import Foundation
import GRDB
import SignalProtos

enum DeliveryRules {
    /// A first transcript inserts. An update needs its original.
    @inline(never)
    static func transcript(update: Bool, exists: Bool) -> Bool {
        return update == exists
    }

    @inline(never)
    static func visible(erased: Bool, deleted: Bool, expired: Bool) -> Bool {
        return !erased && !deleted && !expired
    }

    @inline(never)
    static func mirror(edited: Bool, latest: Bool, original: Bool) -> Bool {
        return latest || (!edited && original)
    }

    @inline(never)
    static func accept(owner: Bool, occurrence: Bool, revision: Bool, peer: Bool) -> Bool {
        return owner && occurrence && revision && peer
    }

    @inline(never)
    static func retry(planned: Bool, current: Bool, sent: Bool) -> Bool {
        return planned && current && !sent
    }

    @inline(never)
    static func publish(same: Bool, live: Bool, cancelled: Bool) -> Bool {
        return !cancelled && same && live
    }

    static func ordered(_ long: Signalservice_AttachmentPointer?, _ files: [Signalservice_AttachmentPointer]) -> [Signalservice_AttachmentPointer] {
        return [long].compactMap { $0 } + files
    }

    static func matches(_ stored: [Signalservice_AttachmentPointer], _ wire: [Signalservice_AttachmentPointer]) -> Bool {
        return stored == wire
    }
}

/// Persisted in the job in the same transaction as the message. Conversation
/// IDs select send states, service IDs bind them to the intended accounts.
struct DeliveryPlan: Codable, Sendable {
    let parent: UploadParent
    let group: Data
    let recipients: [String: String]
    let edit: UInt64?
    let wireHash: Data?

    init(_ db: Database, account: Account, id: String, edit: UInt64? = nil, wire: Data? = nil) throws {
        let row = try UploadParent(db, id: id, owner: .init(account))
        guard row.type == "outgoing", row.sent >= 0 else { throw JobError.permanent("invalid outgoing row") }
        parent = row
        group = try GroupStore.load(db, conversationId: row.chat)?.keys.groupId ?? Data()
        self.edit = edit
        wireHash = wire.map { SignalCrypto.sha256($0) }
        let states = try Self.states(db, id, edit: edit)
        var peers = [String: String]()
        for cid in states.keys {
            if let peer = try String.fetchOne(db, sql: "SELECT serviceId FROM conversations WHERE id=?", arguments: [cid]) {
                peers[cid] = peer
            }
        }
        recipients = peers
    }

    static func states(_ db: Database, _ id: String, edit: UInt64?) throws -> [String: [String: Any]] {
        let raw = try String.fetchOne(db, sql: "SELECT json FROM messages WHERE id=?", arguments: [id])
        let json = try MessageStore.jsonObject(raw ?? "{}")
        let timestamp = edit ?? (json["sent_at"] as? NSNumber)?.uint64Value
        if let timestamp, let history = json["editHistory"] as? [[String: Any]],
           let revision = history.first(where: { ($0["timestamp"] as? NSNumber)?.uint64Value == timestamp }),
           let states = revision["sendStateByConversationId"] as? [String: [String: Any]] {
            return states
        }
        if edit != nil {
            // Prior releases did not store revision send states. Reconstruct the
            // queued edit's pending set from the saved conversation IDs.
            let original = json["sendStateByConversationId"] as? [String: [String: Any]] ?? [:]
            return original.mapValues { _ in ["status": SendStatus.pending.rawValue] }
        }
        return json["sendStateByConversationId"] as? [String: [String: Any]] ?? [:]
    }

    func targets(_ db: Database, owner: Account.Registration, chat: String, groupId: Data, checking: Set<String>? = nil) throws -> Set<String> {
        guard owner == parent.owner, parent.chat == chat, group == groupId,
              try UploadParent(db, id: parent.id, owner: owner) == parent else {
            throw JobError.permanent("outgoing occurrence changed")
        }
        let members: Set<String>
        if group.isEmpty {
            members = Set(try String.fetchAll(db, sql: "SELECT serviceId FROM conversations WHERE id=? AND serviceId IS NOT NULL", arguments: [chat]))
        } else {
            guard try GroupStore.find(db, groupId: group)?.conversationId == chat else { throw JobError.permanent("group changed") }
            members = try MessageSender.currentMembers(db, groupId: group)
        }
        let states = try Self.states(db, parent.id, edit: edit)
        if let edit {
            guard try Int.fetchOne(db, sql: "SELECT 1 FROM edited_messages WHERE messageId=? AND sentAt=? AND conversationId=?",
                                   arguments: [parent.id, Int64(exactly: edit), chat]) != nil else {
                throw JobError.permanent("edit retired")
            }
        }
        var result = Set<String>()
        for (cid, state) in states {
            guard let expected = recipients[cid], checking?.contains(expected) ?? true,
                  let raw = state["status"] as? String, let status = SendStatus(rawValue: raw),
                  let row = try Row.fetchOne(db, sql: "SELECT serviceId, json FROM conversations WHERE id=?", arguments: [cid]),
                  let peer: String = row["serviceId"],
                  DeliveryRules.retry(planned: expected == peer, current: members.contains(peer),
                                      sent: status.rank >= SendStatus.sent.rank),
                  try !SharedContacts.isUnregistered(serviceId: peer, MessageStore.jsonObject(row["json"]), now: MessageStore.now())
            else { continue }
            result.insert(peer)
        }
        return result
    }

    func checkEdit(_ db: Database, content: Signalservice_Content, bytes: Data, timestamp: UInt64) throws {
        let revision = content.editMessage
        let groupId = try revision.dataMessage.hasGroupV2 ? GroupKeys(masterKey: revision.dataMessage.groupV2.masterKey).groupId : Data()
        guard case .editMessage? = content.content, groupId == group, timestamp == edit, revision.dataMessage.timestamp == timestamp,
              Int64(exactly: revision.targetSentTimestamp) == parent.sent, SignalCrypto.sha256(bytes) == wireHash else {
            throw JobError.permanent("edit job changed")
        }
        try checkFiles(db, revision.dataMessage.attachments)
    }

    func checkFiles(_ db: Database, _ pointers: [Signalservice_AttachmentPointer]) throws {
        let files = try MessageAttachments.fetch(db, messageId: parent.id).compactMap { loc, file in
            loc.editHistoryIndex == -1 && loc.type == .attachment ? file.pointer() : nil
        }
        // The leading long text belongs to this immutable serialized revision.
        let first = pointers.first.flatMap { $0.contentType == LongText.contentType ? $0 : nil }
        let expected = AttachmentPolicy.limitingIncrementalMacs(DeliveryRules.ordered(first, files))
        guard DeliveryRules.matches(expected, pointers) else { throw JobError.permanent("edited attachments changed") }
    }
}

extension ConversationJob {
    static func queued(_ db: Database, account: Account, conversationId: String, messageId: String) throws -> Self {
        var job = normalMessage(conversationId: conversationId, messageId: messageId)
        job.delivery = try DeliveryPlan(db, account: account, id: messageId)
        return job
    }
}

/// Evaluated inside the same read as the transport's identity and membership checks.
enum DeliveryCheck: Sendable {
    case queued(DeliveryPlan, editFiles: [Signalservice_AttachmentPointer]?)
    case story(StoryGrant)
    case transcript(TranscriptSnapshot)

    func validate(_ db: Database, account: Account, ids: [String], groupId: Data, targets: [String]) throws {
        try Task.checkCancellation()
        switch self {
        case .queued(let plan, let files):
            let current = try plan.targets(db, owner: .init(account), chat: plan.parent.chat, groupId: groupId, checking: Set(targets))
            guard ids == [plan.parent.id], !targets.isEmpty, targets.allSatisfy(current.contains),
                  (files != nil) == (plan.edit != nil) else { throw JobError.permanent("delivery changed") }
            if let files { try plan.checkFiles(db, files) }
        case .transcript(let snapshot):
            guard targets == [account.aci], groupId.isEmpty, ids == [snapshot.plan.parent.id] else {
                throw JobError.permanent("transcript destination changed")
            }
            try snapshot.validate(db, account: account)
        case .story(let grant):
            try grant.validate(db, account: account, ids: ids, groupId: groupId, targets: targets)
        }
    }
}

struct StoryGrant: Sendable {
    let parents: [UploadParent]
    let peers: Set<String>
    let group: Data
    let lists: [String]
    let story: Signalservice_StoryMessage

    func validate(_ db: Database, account: Account, ids: [String], groupId: Data, targets: [String]) throws {
        guard !parents.isEmpty, ids == parents.map(\.id), groupId == group,
              !targets.isEmpty, targets.allSatisfy(peers.contains) else { throw JobError.permanent("story route changed") }
        for row in parents {
            guard row.type == "story", row.owner == Account.Registration(account),
                  try UploadParent(db, id: row.id, owner: row.owner) == row,
                  try Int.fetchOne(db, sql: """
                    SELECT 1 FROM messages WHERE id=? AND sourceServiceId=? AND expirationStartTimestamp + 86400000 > ?
                    """, arguments: [row.id, account.aci, MessageStore.now()]) != nil
            else { throw JobError.permanent("story retired") }
            for kind in [MessageAttachmentType.attachment, .preview] {
                let stored = try MessageAttachments.fetch(db, .init(messageId: row.id, type: kind, order: 0))?.pointer()
                let expected: Signalservice_AttachmentPointer?
                switch (kind, story.attachment) {
                case (.attachment, .fileAttachment(let file)?): expected = file
                case (.preview, .textAttachment(let text)?) where text.preview.hasImage: expected = text.preview.image
                default: expected = nil
                }
                guard stored == expected else { throw JobError.permanent("story attachment changed") }
            }
        }
        if group.isEmpty {
            guard targets.count == 1, lists.count == ids.count else { throw JobError.permanent("story audience changed") }
            try StoryDistributionLists.authorizeStory(db, account: account, recipient: targets[0],
                plans: Array(zip(ids, lists)), replies: story.allowsReplies)
        } else {
            guard parents.count == 1, try GroupStore.find(db, groupId: group)?.conversationId == parents[0].chat else {
                throw JobError.permanent("story group changed")
            }
        }
    }
}
