// A DataMessage with groupCallUpdate{eraId} (upstream 8.37 handleGroupCallUpdateMessage): a
// member started or joined the group's call. It is not a chat message. The call is peeked
// (ReceiveEvent.groupCallUpdate → CallingService), and the call's history is brought up to
// date here: an earlier timestamp for a call we know, or — for an incoming update in an
// accepted chat, from an admin when only admins may post — a new group call, so a call that
// happened while we were offline still shows in the chat.

import Foundation
import GRDB
import SignalProtos
import SignalRingRTC

extension MessageReceiver {
    /// `handleGroupCallUpdateMessage`. `isIncoming`: from another member (false: our other
    /// device's sent transcript, which never creates a call).
    func handleGroupCallUpdate(_ m: Signalservice_DataMessage, sender: String, conversationId: String, isIncoming: Bool,
                               _ db: Database) throws -> [ReceiveEvent] {
        guard m.hasGroupV2, m.groupV2.hasMasterKey, let group = try GroupStore.load(db, conversationId: conversationId) else {
            return [.other(kind: "groupCallUpdate:notGroupV2", sender: sender)]   // not a GV2 group: dropped
        }
        if group.state?.terminated == true { return [.other(kind: "groupCallUpdate:terminated", sender: sender)] }
        var events: [ReceiveEvent] = [.groupCallUpdate(conversationId: conversationId)]
        guard m.groupCallUpdate.hasEraID else { return events }
        let callId = String(callIdFromEra(m.groupCallUpdate.eraID))
        let announcementsOnly = group.state?.announcementsOnly ?? false
        let canCreate = try isIncoming
            && ConversationState.isAccepted(db, conversationId: conversationId, ourAci: account.aci, ignoreEmptyConvo: true)
            && (!announcementsOnly || group.state?.isAdmin(sender) == true)
        if try CallHistoryStore.applyGroupCallUpdate(db, conversationId: conversationId, peerId: group.keys.groupIdBase64, callId: callId,
                                                     canCreate: canCreate, timestamp: Int64(m.timestamp)) {
            events.append(.callHistoryChanged)
        }
        return events
    }
}

extension CallHistoryStore {
    /// `updateLocalHistoryFromGroupCallUpdateMessage`: a known call takes an earlier timestamp
    /// (its message keeps its place); an unknown one is created (incoming, creator unknown)
    /// only when `canCreate`. Returns whether anything changed.
    @discardableResult
    static func applyGroupCallUpdate(_ db: Database, conversationId: String, peerId: String, callId: String, canCreate: Bool,
                                     timestamp: Int64) throws -> Bool {
        if let prev = try get(db, callId: callId, peerId: peerId) {
            guard timestamp < prev.details.timestamp else { return false }
            var next = prev
            next.details.timestamp = timestamp
            guard try save(db, next) else { return false }
            try saveMessage(db, next, conversationId: conversationId, activeCall: false)
            return true
        }
        guard canCreate else { return false }
        // `getCallDetailsFromGroupCallUpdate`: Incoming by default; a later CallEventSync with
        // direction Outgoing may still change it (`isGroupCallHistoryWithUnknownCreator`).
        let details = CallDetails(callId: callId, peerId: peerId, ringerId: nil, startedById: nil, mode: .group, type: .group, direction: .incoming,
                                  timestamp: timestamp)
        let event = CallEventDetails(details: details, event: .local(.started), eventSource: "updateLocalHistoryFromGroupCallUpdateMessage",
                                     eventTimestamp: timestamp)
        guard let next = try? CallHistoryTransitions.transition(nil, event) else { return false }
        guard try save(db, next) else { return false }
        try saveMessage(db, next, conversationId: conversationId, activeCall: false)
        return true
    }
}
