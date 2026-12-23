import Foundation
import GRDB
import LibSignalClient
import SignalProtos
import SwiftProtobuf

/// The top-level status mirrors the latest revision. Earlier revisions
/// retain their own recipients even when a newer edit has a different audience.
enum RevisionState {
    typealias JSON = [String: Any]
    typealias States = [String: JSON]
    enum Change { case unchanged, deferred, advanced }

    static func mirrors(_ json: JSON, _ time: UInt64) -> Bool {
        let latest = (json["editMessageTimestamp"] as? NSNumber)?.uint64Value
        let original = (json["sent_at"] as? NSNumber)?.uint64Value
        return DeliveryRules.mirror(edited: latest != nil, latest: latest == time, original: original == time)
    }

    static func read(_ json: JSON, _ time: UInt64) -> JSON? {
        if let history = json["editHistory"] as? [JSON],
           let row = history.first(where: { ($0["timestamp"] as? NSNumber)?.uint64Value == time }) { return row }
        return mirrors(json, time) ? json : nil
    }

    static func save(_ json: inout JSON, _ time: UInt64, _ row: JSON) {
        if var history = json["editHistory"] as? [JSON],
           let i = history.firstIndex(where: { ($0["timestamp"] as? NSNumber)?.uint64Value == time }) {
            history[i] = row
            json["editHistory"] = history
        }
        if mirrors(json, time) {
            json["sendStateByConversationId"] = row["sendStateByConversationId"]
            json["sereinAcceptedHash"] = row["sereinAcceptedHash"]
        }
    }

    static func receive(_ json: inout JSON, timestamp: UInt64, cid: String, status: String) -> Change {
        guard var row = read(json, timestamp) else { return .unchanged }
        let outcome = advance(&row, cid: cid, status: status)
        guard outcome != .unchanged else { return outcome }
        // A linked update can add peers to the visible message after an
        // edit. Desktop reduces that projection independently of history.
        if mirrors(json, timestamp), var history = json["editHistory"] as? [JSON],
           let i = history.firstIndex(where: { ($0["timestamp"] as? NSNumber)?.uint64Value == timestamp }) {
            history[i] = row
            json["editHistory"] = history
            _ = advance(&json, cid: cid, status: status, includeMissing: true)
        } else {
            save(&json, timestamp, row)
        }
        return outcome
    }

    private static func advance(_ row: inout JSON, cid: String, status: String, includeMissing: Bool = false) -> Change {
        var states = row["sendStateByConversationId"] as? States ?? [:]
        if includeMissing && states[cid] == nil { states[cid] = ["status": "Sent"] }
        guard var state = states[cid], let raw = state["status"] as? String,
              let next = SendStatus(rawValue: status), next.rank > SendStatus.sent.rank else { return .unchanged }
        let old = SendStatus(rawValue: raw) ?? .sent
        let early = old.rank < SendStatus.sent.rank
        let prior = (state["sereinEarlyReceipt"] as? String).flatMap(SendStatus.init(rawValue:))
        let current = early ? (prior ?? old) : old
        guard PolicyAdapter.receipt(skipped: raw == "Skipped", current: UInt8(max(0, current.rank - SendStatus.sent.rank)),
                                    incoming: UInt8(next.rank - SendStatus.sent.rank)) else { return .unchanged }
        if early {
            // Desktop queues early receipts until Sent. Keep the highest rank
            // on the encrypted recipient row so a restart preserves it.
            state["sereinEarlyReceipt"] = status
        } else {
            state["status"] = status
            state["updatedAt"] = MessageStore.now()
        }
        states[cid] = state
        row["sendStateByConversationId"] = states
        return early ? .deferred : .advanced
    }

    static func accepted(_ row: inout JSON, cid: String, sealed: Bool) throws {
        guard var states = row["sendStateByConversationId"] as? States, var state = states[cid],
              let raw = state["status"] as? String, let old = SendStatus(rawValue: raw)
        else { throw JobError.permanent("missing acknowledgement state") }
        let early = (state.removeValue(forKey: "sereinEarlyReceipt") as? String).flatMap(SendStatus.init(rawValue:))
        let next = early.flatMap { $0.rank > SendStatus.sent.rank ? $0 : nil } ?? .sent
        if old.rank < next.rank {
            state["status"] = next.rawValue
            state["updatedAt"] = MessageStore.now()
        }
        state["sereinSealed"] = sealed
        states[cid] = state
        row["sendStateByConversationId"] = states
    }
}

extension DeliveryPlan {
    var timestamp: UInt64 { edit ?? UInt64(clamping: parent.sent) }

    /// Called in the same GRDB writer as SendLog.record after a successful
    /// service response. Membership may legitimately change after submission.
    func acknowledge(_ db: Database, account: Account, timestamp: UInt64, ids: [String], groupId: Data,
                     peers: [String], proto: Data, sealed: Bool) throws {
        let live = try UploadParent(db, id: parent.id, owner: parent.owner)
        let content = try Signalservice_Content(serializedBytes: proto)
        switch content.content {
        case .dataMessage(let data)? where edit == nil && data.timestamp == timestamp: break
        case .editMessage(let change)? where edit == timestamp && change.dataMessage.timestamp == timestamp &&
            Int64(exactly: change.targetSentTimestamp) == parent.sent:
            guard try Int.fetchOne(db, sql: "SELECT 1 FROM edited_messages WHERE messageId=? AND sentAt=? AND conversationId=?",
                arguments: [parent.id, timestamp, parent.chat]) != nil else { throw JobError.permanent("edit retired") }
        default: throw JobError.permanent("acknowledgement revision changed")
        }
        let current = try Self.states(db, parent.id, edit: edit)
        let accepted = Set(peers)
        let bindings = recipients.filter { accepted.contains($0.value) }
        guard DeliveryRules.accept(owner: parent.owner == Account.Registration(account),
                occurrence: live == parent && ids == [parent.id] && group == groupId,
                revision: timestamp == self.timestamp, peer: !accepted.isEmpty && Set(bindings.values) == accepted)
        else { throw JobError.permanent("acknowledgement context changed") }
        for (cid, peer) in bindings {
            guard try String.fetchOne(db, sql: "SELECT serviceId FROM conversations WHERE id=?", arguments: [cid]) == peer
            else { throw JobError.permanent("recipient changed") }
        }
        try MessageStore.updateJSON(db, messageId: parent.id) { json in
            guard var row = RevisionState.read(json, timestamp) else { throw JobError.permanent("revision retired") }
            if row["sendStateByConversationId"] == nil { row["sendStateByConversationId"] = current }
            for cid in bindings.keys { try RevisionState.accepted(&row, cid: cid, sealed: sealed) }
            // Never store another copy of the content in the message JSON.
            row["sereinAcceptedHash"] = SignalCrypto.sha256(proto).base64EncodedString()
            RevisionState.save(&json, timestamp, row)
            if RevisionState.mirrors(json, timestamp) {
                var hidden = Set(json["unidentifiedDeliveries"] as? [String] ?? [])
                if sealed { hidden.formUnion(accepted) }
                json["unidentifiedDeliveries"] = hidden.sorted()
                json["errors"] = nil
            }
        }
    }
}

extension DeliveryCheck {
    func accepted(_ db: Database, account: Account, payload: OutgoingPayload, ids: [String],
                  peers: [String], proto: Data, sealed: Bool) throws {
        switch self {
        case .queued(let plan, _):
            try plan.acknowledge(db, account: account, timestamp: payload.timestamp, ids: ids, groupId: payload.groupId,
                                 peers: peers, proto: proto, sealed: sealed)
        case .story(let grant):
            guard grant.parents.map(\.id) == ids, grant.group == payload.groupId else { throw JobError.permanent("story changed") }
            for parent in grant.parents {
                guard parent.owner == Account.Registration(account),
                      try UploadParent(db, id: parent.id, owner: parent.owner) == parent,
                      grant.peers.isSuperset(of: peers), Int64(exactly: payload.timestamp) == parent.sent
                else { throw JobError.permanent("story retired") }
                try MessageStore.updateJSON(db, messageId: parent.id) { json in
                    for peer in peers {
                        guard let cid = try String.fetchOne(db, sql: "SELECT id FROM conversations WHERE serviceId=?", arguments: [peer])
                        else { throw JobError.permanent("story recipient retired") }
                        try RevisionState.accepted(&json, cid: cid, sealed: sealed)
                    }
                }
            }
        case .transcript(let snapshot):
            try snapshot.validate(db, account: account)
            if snapshot.plan.edit == nil {
                try MessageStore.updateJSON(db, messageId: snapshot.plan.parent.id) { $0["synced"] = true }
            }
        }
    }
}

/// Recover the last accepted Content from the existing send log. If a
/// receipt pruned it, accept a reconstructed candidate only on a digest match.
struct TranscriptSnapshot: Sendable {
    let plan: DeliveryPlan
    let digest: String?
    let audience: [String: Bool]
    let sent: Signalservice_SyncMessage.Sent

    private static func projection(_ db: Database, plan: DeliveryPlan, account: Account) throws -> (String?, [String: Bool]) {
        let parent = plan.parent
        guard parent.owner == Account.Registration(account),
              try UploadParent(db, id: parent.id, owner: parent.owner) == parent,
              let raw = try String.fetchOne(db, sql: "SELECT json FROM messages WHERE id=?", arguments: [parent.id]),
              let row = try RevisionState.read(MessageStore.jsonObject(raw), plan.timestamp)
        else { throw JobError.permanent("transcript retired") }
        let states = row["sendStateByConversationId"] as? RevisionState.States ?? [:]
        var audience = [String: Bool]()
        for (cid, peer) in plan.recipients where peer != account.aci {
            guard let state = states[cid], let status = state["status"] as? String,
                  let rank = SendStatus(rawValue: status)?.rank, rank >= SendStatus.sent.rank else { continue }
            audience[peer] = state["sereinSealed"] as? Bool ?? false
        }
        return (row["sereinAcceptedHash"] as? String, audience)
    }

    init(_ db: Database, plan: DeliveryPlan, account: Account, candidate: Signalservice_Content) throws {
        self.plan = plan
        let (digest, audience) = try Self.projection(db, plan: plan, account: account)
        self.digest = digest
        self.audience = audience
        var content = candidate
        if let digest {
            func matches(_ bytes: Data) -> Bool { SignalCrypto.sha256(bytes).base64EncodedString() == digest }
            if try !matches(candidate.serializedData()) {
                let rows = try Data.fetchCursor(db, sql: """
                    SELECT p.proto FROM sendLogPayloads p JOIN sendLogMessageIds m ON p.id=m.payloadId
                    WHERE m.messageId=? AND p.timestamp=? ORDER BY p.id DESC
                    """, arguments: [plan.parent.id, plan.timestamp])
                var found: Data?
                while let bytes = try rows.next() {
                    if matches(bytes) { found = bytes; break }
                }
                guard let found else { throw JobError.permanent("submitted content unavailable") }
                content = try Signalservice_Content(serializedBytes: found)
            }
        } else if !plan.recipients.values.allSatisfy({ $0 == account.aci }) {
            throw JobError.permanent("no accepted content")
        }
        var value = Signalservice_SyncMessage.Sent()
        value.timestamp = plan.timestamp
        if plan.edit == nil {
            value.isRecipientUpdate = try Bool.fetchOne(db, sql: "SELECT json ->> '$.synced' FROM messages WHERE id=?",
                                                       arguments: [plan.parent.id]) ?? false
        }
        if plan.group.isEmpty {
            guard let peer = plan.recipients[plan.parent.chat] else { throw JobError.permanent("missing direct peer") }
            value.destinationServiceIDBinary = try ServiceId.parseFrom(serviceIdString: peer).serviceIdBinary
        }
        switch content.content {
        case .dataMessage(let message)? where plan.edit == nil && message.timestamp == plan.timestamp:
            value.message = message
            value.expirationStartTimestamp = plan.timestamp
            if message.isViewOnce { value.message.attachments = [] }
        case .editMessage(let edit)? where edit.dataMessage.timestamp == plan.edit && Int64(exactly: edit.targetSentTimestamp) == plan.parent.sent:
            value.editMessage = edit
        default: throw JobError.permanent("transcript revision mismatch")
        }
        value.unidentifiedStatus = try audience.keys.sorted().map { peer in
            var status = Signalservice_SyncMessage.Sent.UnidentifiedDeliveryStatus()
            status.destinationServiceIDBinary = try ServiceId.parseFrom(serviceIdString: peer).serviceIdBinary
            status.unidentified = audience[peer] == true
            return status
        }
        sent = value
    }

    func validate(_ db: Database, account: Account) throws {
        let current = try Self.projection(db, plan: plan, account: account)
        guard current.0 == digest, current.1 == audience else { throw JobError.permanent("transcript changed") }
    }
}

extension Messenger {
    func syncAccepted(_ plan: DeliveryPlan, candidate: Signalservice_Content) async throws {
        let snapshot = try await database.pool.read { db in
            try TranscriptSnapshot(db, plan: plan, account: self.account, candidate: candidate)
        }
        var sync = Self.syncMessage()
        sync.sent = snapshot.sent
        var content = Signalservice_Content()
        content.syncMessage = sync
        var outgoing = OutgoingPayload(content: content, timestamp: plan.timestamp, contentHint: .implicit, urgent: plan.edit == nil)
        outgoing.delivery = .transcript(snapshot)
        try await sender.send(outgoing, to: account.aci, sealed: false, messageIds: [plan.parent.id])
    }
}

extension ConversationJob {
    /// Run before JobQueue reads a job. Changing its bytes in a handler
    /// would prevent the queue from retiring the exact row that it ran.
    static func migrateDelivery(_ db: Database, account: Account) throws -> Int {
        guard try Account.Registration(account).current(db) else { return 0 }
        let rows = try Row.fetchAll(db, sql: "SELECT id, data FROM jobs WHERE queueType=?", arguments: [queueType])
        var changed = 0
        for row in rows {
            guard let raw: String = row["data"], var job = try? JSONDecoder().decode(Self.self, from: Data(raw.utf8)),
                  job.delivery == nil, let chat = job.conversationId else { continue }
            do {
                switch job.type {
                case .normalMessage:
                    guard let id = job.messageId else { continue }
                    job.delivery = try DeliveryPlan(db, account: account, id: id)
                case .modifierSend:
                    guard let encoded = job.content, let bytes = Data(base64Encoded: encoded), let timestamp = job.timestamp,
                          let content = try? Signalservice_Content(serializedBytes: bytes),
                          case .editMessage(let edit)? = content.content, Int64(exactly: edit.targetSentTimestamp) != nil,
                          let id = try MessageStore.find(db, author: account.aci, sentAt: edit.targetSentTimestamp) else { continue }
                    let plan = try DeliveryPlan(db, account: account, id: id, edit: timestamp, wire: bytes)
                    try plan.checkEdit(db, content: content, bytes: bytes, timestamp: timestamp)
                    job.delivery = plan
                default: continue
                }
                guard let plan = job.delivery, plan.parent.chat == chat,
                      try String.fetchOne(db, sql: "SELECT sourceServiceId FROM messages WHERE id=?", arguments: [plan.parent.id]) == account.aci
                else { continue }
                // Retain unknown job fields from other client versions.
                var object = try MessageStore.jsonObject(raw)
                object["delivery"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(plan))
                try db.execute(sql: "UPDATE jobs SET data=? WHERE id=? AND queueType=? AND data=?",
                               arguments: [try MessageStore.jsonString(object), row["id"] as String, queueType, raw])
                changed += db.changesCount
            } catch JobError.permanent { continue }
        }
        return changed
    }
}
