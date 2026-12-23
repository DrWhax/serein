import Foundation
import GRDB
import SignalProtos

/// A linked edit can wait for its parent. Preserve the resolved recipient
/// snapshot with the pending edit across restarts.
struct LinkedRecipients: Codable, Sendable {
    let conversationIds: [String]
    let sealed: [String]
    let timestamp: UInt64

    typealias Sent = Signalservice_SyncMessage.Sent
    typealias JSON = [String: Any]

    static func entries(_ sent: Sent) -> [(peer: String, sealed: Bool)] {
        sent.unidentifiedStatus.compactMap { entry in
            guard let peer = MessageReceiver.serviceIdString(binary: entry.destinationServiceIDBinary,
                                                             string: entry.destinationServiceID) else { return nil }
            return (peer, entry.unidentified)
        }
    }

    /// Desktop createSentMessage starts with our own conversation and
    /// resolves existing private chats. Updates can introduce new chats.
    init(_ db: Database, sent: Sent, ourAci: String) throws {
        let ours = try MessageStore.privateConversation(db, serviceId: ourAci)
        var ids = Set([ours])
        var hidden = [String]()
        for (peer, unidentified) in Self.entries(sent) {
            if unidentified { hidden.append(peer) }
            if let id = try String.fetchOne(db, sql: "SELECT id FROM conversations WHERE serviceId=? AND type='private'",
                                            arguments: [peer]) { ids.insert(id) }
        }
        conversationIds = ids.sorted()
        sealed = hidden
        timestamp = sent.timestamp
    }

    var states: [String: JSON] {
        Dictionary(uniqueKeysWithValues: conversationIds.map { ($0, ["status": "Sent", "updatedAt": timestamp] as JSON) })
    }

    /// Desktop updates the top-level recipient projection only. The
    /// original content, timer and edit history are not replaced.
    static func merge(_ db: Database, id: String, sent: Sent) throws {
        try MessageStore.updateJSON(db, messageId: id) { json in
            guard json["type"] as? String == "outgoing" else { return }
            var states = json["sendStateByConversationId"] as? [String: JSON] ?? [:]
            var hidden = json["unidentifiedDeliveries"] as? [String] ?? []
            var seen = Set(hidden)
            for (peer, unidentified) in entries(sent) {
                let cid = try MessageStore.privateConversation(db, serviceId: peer)
                var state = states[cid] ?? [:]
                let raw = state["status"] as? String ?? ""
                if raw != "Skipped", (SendStatus(rawValue: raw)?.rank ?? 0) < SendStatus.sent.rank {
                    state["status"] = SendStatus.sent.rawValue
                    state["updatedAt"] = sent.timestamp
                    states[cid] = state
                }
                if unidentified && seen.insert(peer).inserted { hidden.append(peer) }
            }
            json["sendStateByConversationId"] = states
            json["unidentifiedDeliveries"] = hidden
        }
    }

    static func start(_ sent: Sent, now: Int64) -> Int64 {
        let start = sent.expirationStartTimestamp == 0 ? sent.timestamp : sent.expirationStartTimestamp
        return min(now, Int64(clamping: start))
    }

    static func expired(start: Int64, seconds: UInt32, now: Int64) -> Bool {
        seconds > 0 && start <= now - Int64(seconds) * 1000
    }

    /// Evaluate after pending modifiers have run. Never publish the old
    /// envelope body to the UI after an edit, deletion, or erasure.
    static func visibleBody(_ db: Database, id: String, now: Int64) throws -> String? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT body, isErased, expiresAt, json ->> '$.deletedForEveryone' AS deleted,
                   json ->> '$.isErased' AS erased FROM messages WHERE id=?
            """, arguments: [id]) else { return nil }
        let erased = (row["isErased"] as Bool? ?? false) || (row["erased"] as Bool? ?? false)
        guard DeliveryRules.visible(erased: erased, deleted: row["deleted"] ?? false,
                expired: (row["expiresAt"] as Int64?).map { $0 <= now } ?? false) else { return nil }
        return row["body"] as String? ?? ""
    }
}
