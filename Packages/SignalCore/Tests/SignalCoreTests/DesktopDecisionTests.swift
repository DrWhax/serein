import Foundation
import GRDB
import LibSignalClient
import SignalProtos
import Testing
@testable import SignalCore

/// Expected results come from the pinned Signal Desktop functions in
/// Tools/upstream-decisions.mjs. Run the same inputs through production Swift.
@Suite(.serialized) struct DesktopDecisionTests {
    private struct Fixture: Decodable {
        let tag: String
        let timer, request, edit, deletion, identity, revision: [[Int]]
    }

    private func fixture() throws -> Fixture {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../")
        let input = try Data(contentsOf: root.appendingPathComponent("Verification/System/desktop-decisions.json"))
        let expected = try JSONDecoder().decode(Fixture.self, from: input)
        let pin = try String(contentsOf: root.appendingPathComponent("Tools/upstream-desktop.txt"), encoding: .utf8)
        try #require(expected.tag == pin.trimmingCharacters(in: .whitespacesAndNewlines))
        return expected
    }

    @Test func desktopTimers() async throws {
        let rows = try fixture().timer
        try #require(rows.count == 180)
        let (db, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        try await db.pool.write { db throws -> Void in
            let peer = UUID().uuidString.lowercased()
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            for (i, row) in rows.enumerated() {
                try MessageStore.updateConversationJSON(db, conversationId: chat) {
                    $0["expireTimerVersion"] = row[0]
                    $0["expireTimer"] = 60
                }
                let stamp = UInt64(i + 1)
                if row[1] < 0 {
                    _ = try ConversationState.setLocalTimer(db, conversationId: chat, seconds: UInt32(row[2]), ourAci: "me", timestamp: stamp)
                } else {
                    try ConversationState.applyIncomingTimer(db, conversationId: chat, seconds: UInt32(row[2]), version: UInt32(row[1]),
                        from: peer, sentAt: stamp, isGroup: false, isUpdate: row[3] == 1)
                }
                let timer = try ConversationState.timer(db, conversationId: chat)
                let notices = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages WHERE type = 'timer-notification' AND sent_at = ?", arguments: [stamp])
                let output = [Int(timer.version), Int(timer.seconds ?? 0), notices ?? -1]
                try #require(output == Array(row.suffix(3)), "timer \(row)")
            }
        }
    }

    @Test func desktopRequests() async throws {
        let rows = try fixture().request
        try #require(rows.count == 24)
        let (db, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        try await db.pool.write { db throws -> Void in
            let account = LinkAndSyncUnitTests.account()
            try account.save(db)
            for row in rows {
                let peer = UUID().uuidString.lowercased()
                let chat = try MessageStore.privateConversation(db, serviceId: peer)
                try ConversationState.setBlocked(db, serviceId: peer, groupId: nil, row[0] & 1 != 0)
                try MessageStore.updateConversationJSON(db, conversationId: chat) { $0["profileSharing"] = row[0] & 2 != 0 }
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "request", sentAt: 1,
                    source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
                let action = try #require(MessageRequestResponse(rawValue: row[1]))
                try ConversationState.applyResponse(db, conversationId: chat, action, ourAci: account.aci)
                let json = try #require(try StorageLocal.conversation(db, id: chat)?.json)
                let deleted = try String.fetchOne(db, sql: "SELECT id FROM messages WHERE id = ?", arguments: [id]) == nil
                let blocked = try BlockedList.contains(db, contact: peer)
                let output = [blocked ? 1 : 0, json["profileSharing"] as? Bool == true ? 1 : 0, deleted ? 1 : 0,
                              json["isReportingSpam"] as? Bool == true ? 1 : 0, json["messageRequestResponseType"] as? Int ?? -1]
                try #require(output == Array(row.suffix(5)), "request \(row)")
            }
        }
    }

    @Test func desktopEdits() throws {
        let rows = try fixture().edit
        try #require(rows.count == 384)
        for row in rows {
            let mask = row[0], note = mask & 32 != 0, now: Int64 = 1_900_000_000_000
            let allowed = MessageEditPolicy.allowed(outgoing: mask & 1 != 0, deleted: mask & 2 != 0, sms: mask & 4 != 0,
                poll: mask & 8 != 0, hasBody: mask & 16 != 0, noteToSelf: note, sentAt: now - Int64(row[1]), now: now)
            let count = MessageEditPolicy.withinLimit(row[2], noteToSelf: note)
            try #require(allowed == (row[3] == 1) && count == (row[4] == 1), "edit \(row)")
        }
    }

    @Test func desktopEditOrder() async throws {
        let rows = try fixture().revision
        try #require(rows.count == 8)
        let (db, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        try await db.pool.write { db throws -> Void in
            let peer = UUID().uuidString.lowercased()
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            _ = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "100", sentAt: 100,
                source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
            for row in rows {
                let target = try #require(try MessageModifiers.target(db, author: peer, sentAt: 100))
                let ts = UInt64(row[0])
                let c = ModifierContext(sender: peer, timestamp: ts, serverTimestamp: ts, conversationId: chat, source: .someoneElse)
                var edit = Signalservice_EditMessage()
                edit.targetSentTimestamp = 100
                edit.dataMessage.timestamp = ts
                edit.dataMessage.body = String(ts)
                let changed = try MessageModifiers.applyEdit(db, target, edit, c, ourAci: "me")
                let live = try #require(try MessageModifiers.target(db, author: peer, sentAt: 100))
                #expect(changed == (row[1] == 1))
                #expect(live.json["body"] as? String == String(row[2]))
                #expect((live.json["editHistory"] as? [Any])?.count == row[3])
            }
        }
    }

    @Test func desktopDeletes() async throws {
        let rows = try fixture().deletion
        try #require(rows.count == 320)
        let (db, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        try await db.pool.write { db throws -> Void in
            let account = LinkAndSyncUnitTests.account()
            try account.save(db)
            let peer = UUID().uuidString.lowercased()
            let group = try GroupStore.conversation(db, keys: GroupKeys.generate()).conversationId
            let direct = try MessageStore.privateConversation(db, serviceId: peer)
            let mine = try MessageStore.privateConversation(db, serviceId: account.aci)
            let reserved = try MessageStore.privateConversation(db, serviceId: StorageLocal.signalAci)
            for (i, row) in rows.enumerated() {
                let mask = row[0], admin = mask & 128 != 0
                let chat = mask & 256 != 0 ? reserved : mask & 1 != 0 ? mine : mask & 2 != 0 ? group : direct
                if chat == group {
                    var state = GroupV2State()
                    state.revision = i
                    state.terminated = mask & 4 != 0
                    state.membersV2 = [GroupMember(aci: peer, role: mask & 8 != 0 ? 2 : 1, joinedAtVersion: 0)]
                    try GroupStore.save(db, conversationId: group, state: state, ourAci: account.aci)
                }
                let author = mask & 16 != 0 ? peer : "other"
                let stamp = Int64(1_900_000_000_000 - row[1])
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "test", sentAt: UInt64(stamp),
                    source: author, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
                let target = MessageModifiers.Target(id: id, conversationId: chat, type: "incoming", sentAt: stamp,
                    serverTimestamp: nil, json: ["deletedForEveryone": mask & 32 != 0, "sms": mask & 64 != 0, "sourceServiceId": author])
                let context = ModifierContext(sender: peer, timestamp: 1_900_000_000_000, serverTimestamp: 1_900_000_000_000,
                                              conversationId: chat, source: .someoneElse)
                let result = try MessageModifiers.applyDelete(db, target, context, admin: admin, ourAci: account.aci)
                try #require(result == (row[2] == 1), "deletion \(row)")
            }
        }
    }

    @Test func desktopIdentity() async throws {
        let rows = try fixture().identity
        try #require(rows.count == 144)
        try await LinkedClient.with { c in
            try await c.database.pool.write { db throws -> Void in
                let key = IdentityKeyPair.generate().identityKey.serialize()
                let other = IdentityKeyPair.generate().identityKey.serialize()
                for (i, row) in rows.enumerated() {
                    let mask = row[0], first = mask & 1 != 0, known = mask & 2 != 0
                    let supplied = mask & 4 != 0, matches = mask & 8 != 0
                    let peer = UUID().uuidString.lowercased()
                    let id = try MessageStore.privateConversation(db, serviceId: peer)
                    try MessageStore.updateConversationJSON(db, conversationId: id) { $0["needsStorageServiceSync"] = true }
                    if known { try ProtocolStore.setIdentity(db, serviceId: peer, key: key, verified: VerifiedStatus(rawValue: row[1])!) }
                    var contact = Signalservice_ContactRecord()
                    contact.aci = peer
                    if supplied { contact.identityKey = matches ? key : other }
                    contact.identityState = row[2] == 1 ? .verified : row[2] == 2 ? .unverified : .default
                    let ctx = StorageMergeContext(account: c.account, version: 7, isFirstSync: first, now: MessageStore.now(),
                                                  messageQueueTime: 0, binaryServiceIds: false, sender: c.messenger.sender)
                    let result = try StorageRecords.mergeContact(db, contact, storageID: "test-\(i)", ctx: ctx)
                    let saved = try ProtocolStore.identityRow(db, serviceId: peer)
                    let expectedKey: Data? = row[3] == 1 ? contact.identityKey : known ? key : nil
                    let json = try #require(try StorageLocal.conversation(db, id: id)?.json)
                    let dirty = json["needsStorageServiceSync"] as? Bool == true
                    try #require(saved?.key == expectedKey && (saved?.verified ?? 0) == row[4], "identity \(row)")
                    try #require((result.needsProfileFetch != nil) == (row[5] == 1) && dirty == (row[6] == 1), "follow-up \(row)")
                }
            }
        }
    }
}
