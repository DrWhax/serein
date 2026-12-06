// 8.37 handleGroupCallUpdateMessage: a groupCallUpdate is not a chat message. In an accepted
// group it records the call (so one held while we were offline still shows), an earlier
// update moves the call's time back, and in a group we have not accepted nothing is made.

import Foundation
import GRDB
import SignalRingRTC
import Testing
@testable import SignalCore

@Suite(.serialized) struct GroupCallUpdateTests {
    static let era = "1d2e3f4a5b6c7d8e"

    func group(_ c: LinkedClient, accepted: Bool) async throws -> (groupId: String, conversationId: String, peerId: String) {
        let g = try await c.server.json("createGroup", ["title": "Call club"])
        let groupId = try #require(g["id"] as? String), masterKey = try #require(Data(base64Encoded: g["masterKey"] as! String))
        let keys = try GroupKeys(masterKey: masterKey)
        _ = try await c.server.json("sendGroupText", ["groupId": groupId, "text": "hi", "timestamp": TestClock.next()])
        try await c.eventually("group stored") { db in try GroupStore.find(db, groupId: keys.groupId)?.state != nil }
        let conversationId = try await c.database.pool.write { db -> String in
            let id = try #require(try GroupStore.find(db, groupId: keys.groupId)).conversationId
            if accepted {
                try MessageStore.updateConversationJSON(db, conversationId: id) { $0["messageRequestResponseType"] = MessageRequestResponse.accept.rawValue }
            }
            return id
        }
        return (groupId, conversationId, keys.groupIdBase64)
    }

    func sendUpdate(_ c: LinkedClient, groupId: String, timestamp: UInt64) async throws {
        try await c.server.callJSON("sendDataMessage", ["timestamp": timestamp,
                                                        "message": ["groupId": groupId, "groupCallUpdate": ["eraId": Self.era]]])
        _ = try await c.log.waitFor("group call update") { if case .groupCallUpdate = $0 { return true } else { return false } }
    }

    @Test func recordsTheCallInAnAcceptedGroup() async throws {
        try await LinkedClient.with { c in
            let g = try await group(c, accepted: true)
            let callId = String(callIdFromEra(Self.era))
            let t1 = TestClock.next()
            try await sendUpdate(c, groupId: g.groupId, timestamp: t1)
            let (history, messages, chat) = try await c.database.pool.read { db in
                (try CallHistoryStore.get(db, callId: callId, peerId: g.peerId),
                 try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages WHERE type = 'call-history' AND callId = ?", arguments: [callId]) ?? 0,
                 try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages WHERE sent_at = ? AND type = 'incoming'", arguments: [Int64(t1)]) ?? 0)
            }
            let h = try #require(history)
            #expect(h.status == .genericGroupCall && h.details.direction == .incoming && h.details.ringerId == nil)
            #expect(h.details.timestamp == Int64(t1))
            #expect(messages == 1)
            #expect(chat == 0)   // not a chat message

            // An earlier update (someone joined before) moves the call back; a later one does not.
            let earlier = t1 - 5_000
            try await sendUpdate(c, groupId: g.groupId, timestamp: earlier)
            try await sendUpdate(c, groupId: g.groupId, timestamp: TestClock.next())
            let moved = try await c.database.pool.read { db in try CallHistoryStore.get(db, callId: callId, peerId: g.peerId) }
            #expect(moved?.details.timestamp == Int64(earlier))
            let count = try await c.database.pool.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages WHERE type = 'call-history' AND callId = ?", arguments: [callId]) ?? 0
            }
            #expect(count == 1)

            // A CallEventSync from our phone may still make it outgoing (we started it there).
            var outgoing = try #require(moved).details
            outgoing.direction = .outgoing
            outgoing.ringerId = c.account.aci
            let sync = outgoing
            let synced = try await c.database.pool.write { db in
                try CallHistoryStore.apply(db, CallEventDetails(details: sync, event: .local(.accepted), eventSource: "test", eventTimestamp: MessageStore.now()))
            }
            #expect(synced?.details.direction == .outgoing)
        }
    }

    @Test func makesNoCallInAGroupNotAccepted() async throws {
        try await LinkedClient.with { c in
            let g = try await group(c, accepted: false)
            try await sendUpdate(c, groupId: g.groupId, timestamp: TestClock.next())
            let history = try await c.database.pool.read { db in try CallHistoryStore.get(db, callId: String(callIdFromEra(Self.era)), peerId: g.peerId) }
            #expect(history == nil)
        }
    }

    /// Our other device's update (a sent transcript) never creates a call.
    @Test func ourOwnUpdateNeverCreates() throws {
        let (db, _) = try LinkedClient.temporaryDatabase()
        try db.pool.write { db in
            let created = try CallHistoryStore.applyGroupCallUpdate(db, conversationId: "c", peerId: "p", callId: "1", canCreate: false, timestamp: 10)
            #expect(!created)
            #expect(try CallHistoryStore.get(db, callId: "1", peerId: "p") == nil)
        }
    }
}
