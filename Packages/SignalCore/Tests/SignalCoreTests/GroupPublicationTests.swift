import Foundation
import GRDB
import SignalProtos
import Testing
@testable import SignalCore

@Suite(.serialized, .enabled(if: SystemOracle.available, "build the System oracle"))
struct GroupPublicationTests {
    private struct Notice: Decodable {
        let timestamp: UInt64
        let groupMaster: String
        let groupRevision: Int
        let groupChange: Data?
        let groupProfile: Bool
    }
    private struct Copy: Decodable { let sent: Notice }

    private func linked(_ c: LinkedClient) async throws -> Notice {
        try await c.server.decode(Copy.self, "waitForSyncMessage", ["kind":"sent"]).sent
    }

    @discardableResult
    private func observed(_ c: LinkedClient, _ keys: GroupKeys, _ revision: Int) async throws -> (Notice, Notice) {
        let peer = try await c.server.decode(Notice.self, "waitForMessage", ["account":"alice"])
        let phone = try await linked(c)
        let oracle = try SystemOracle.replay(["group \(revision) 1 0 1"], mode: "handoffs")
        try #require(oracle == ["\(peer.groupRevision) \(phone.groupRevision)"])
        let master = keys.masterKey.base64EncodedString()
        #expect(peer.groupMaster == master && phone.groupMaster == master)
        #expect(peer.timestamp == phone.timestamp)
        #expect(peer.groupChange == phone.groupChange)
        if revision > 0 {
            let bytes = try #require(peer.groupChange)
            let change = try Signalservice_GroupChange(serializedBytes: bytes)
            #expect(try GroupActions(serializedBytes: change.actions).version == UInt32(revision))
        }
        return (peer, phone)
    }

    @Test func groupWriterReconciliation() async throws {
        let expected = try SystemOracle.replay((0..<16).map { "merge \($0)" }, mode: "handoffs")
        try await LinkedClient.with { c in
            for n in expected.indices {
                let keys = try GroupKeys.generate()
                var saved = try await c.database.pool.write { db -> GroupStore.Stored in
                    let chat = try GroupStore.conversation(db, keys: keys).conversationId
                    var state = GroupV2State()
                    state.revision = 3
                    state.name = "Initial"
                    state.description = "0"
                    state.membersV2 = [.init(aci: c.phoneAci, role: GroupRole.administrator, joinedAtVersion: 0)]
                    try GroupStore.save(db, conversationId: chat, state: state, ourAci: c.phoneAci)
                    let old = try #require(try GroupStore.load(db, conversationId: chat))
                    if n & 1 != 0 { state.description = "1" }
                    if n & 8 != 0 { state.name = "Concurrent" }
                    try GroupStore.save(db, conversationId: chat, state: state, ourAci: c.phoneAci)
                    return old
                }
                if n & 4 != 0 { saved.keys = try GroupKeys.generate() }
                let chat = saved.conversationId
                var delta = DecryptedGroupActions(version: 4)
                delta.sourceServiceId = c.phoneAci
                delta.modifyTitle = .some("Accepted")
                if n & 2 != 0 { delta.modifyDescription = .some("2") }
                let committed: Bool
                do {
                    let ids = try await c.groups.integrate([(delta,nil)], stored: saved, timestamp: TestClock.next())
                    try #require(!ids.isEmpty)
                    committed = true
                } catch GroupsServiceError.badChange(let reason) {
                    try #require(reason == (n & 4 != 0 ? "group replaced during refresh" : "group changed during refresh"))
                    committed = false
                }
                let value = try await c.database.pool.read { db -> String in
                    let after = try #require(try GroupStore.load(db, conversationId: chat)?.state)
                    let notices = try #require(try Int.fetchOne(db, sql: "SELECT count(*) FROM messages WHERE conversationId=? AND type='group-v2-change'", arguments: [chat]))
                    #expect((notices > 0) == committed)
                    #expect(after.revision == (committed ? 4 : 3))
                    #expect(after.name == (committed ? "Accepted" : (n & 8 != 0 ? "Concurrent" : "Initial")))
                    return "\(committed) \(after.description ?? "missing")"
                }
                try #require(value == expected[n], "group snapshot \(n)")
            }
        }
    }

    @Test func committedGroupNotices() async throws {
        try await LinkedClient.with { c in
            _ = try await c.receiveFromAlice("group", withProfileKey: true, sealed: false)
            let keys = try await c.groups.create(title: "First", members: [c.aliceAci])
            try await observed(c, keys, 0)
            let server = try await c.server.json("adoptGroup", ["masterKey":keys.masterKey.base64EncodedString()])
            let group = try #require(server["id"] as? String)
            try await c.groups.setTitle(keys, "Second")
            try await observed(c, keys, 1)
            let state = try #require(try await GroupFlowTests.groupState(c, keys.masterKey))
            #expect(state.name == "Second" && state.revision == 1)

            // The PATCH succeeds on the service. A failed notice insert must
            // roll back the group row and prevent both outgoing notices.
            try await c.database.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuseNotice BEFORE INSERT ON messages WHEN NEW.type='group-v2-change'
                    BEGIN SELECT RAISE(ABORT,'fixture rejected notice'); END
                    """)
            }
            do {
                try await c.groups.setTitle(keys, "Third")
                Issue.record("group write unexpectedly committed")
            } catch let error as DatabaseError {
                try #require(error.message == "fixture rejected notice")
            }
            let remote = try await c.server.json("groupState", ["groupId":group, "wait":false])
            #expect(remote["title"] as? String == "Third" && remote["revision"] as? Int == 2)
            #expect(try await GroupFlowTests.groupState(c, keys.masterKey) == state)
            try await c.database.pool.write { try $0.execute(sql: "DROP TRIGGER refuseNotice") }
            _ = try await c.groups.update(keys)
            _ = try await c.groups.update(keys)
            let restored = try #require(try await GroupFlowTests.groupState(c, keys.masterKey))
            #expect(restored.revision == 2 && restored.name == "Third")
            let details = try await c.database.pool.read { db in
                try String.fetchAll(db, sql: "SELECT json_extract(json,'$.groupV2Change.details[0].type') FROM messages WHERE type='group-v2-change' ORDER BY rowid")
            }
            #expect(details == ["create","title","title"])

            // A linked-only sentinel observes any unexpected earlier transcript.
            // Check both sides of the embed threshold and a removed recipient.
            let sizes = [2047,2048,2049]
            // Previous member, sharing on, key available. The last case removes
            // the member, so the linked copy must also omit the profile key.
            let previous = 2, sharing = 64, key = 128, current = 1
            let rows = try SystemOracle.replay(sizes.enumerated().map { i,size in
                let flags = previous | sharing | key | (i == 2 ? 0 : current)
                return "audience \(flags) \(size)"
            }, mode: "handoffs")
            for (i, size) in sizes.enumerated() {
                var audience = restored
                if i == 2 { audience.membersV2.removeAll { $0.aci == c.aliceAci } }
                let timestamp = TestClock.next()
                let bytes = Data(repeating: 42, count: size)
                try await c.groups.sendUpdate(keys, revision: 2, groupChange: bytes, before: restored,
                                              after: audience, timestamp: timestamp, syncOnly: true)
                let copy = try await linked(c)
                #expect(copy.timestamp == timestamp && copy.groupRevision == 2)
                if let embedded = copy.groupChange { #expect(embedded == bytes) }
                let projected = rows[i].split(separator: " ")
                try #require(projected.count == 3)
                #expect(String(copy.groupChange != nil) == projected[1])
                #expect(String(copy.groupProfile) == projected[2])
            }
            // The next ordinary change must be the next peer message, too.
            try await c.groups.setTitle(keys, "Fourth")
            try await observed(c, keys, 3)
            try await c.groups.removeMember(keys, c.aliceAci)
            let (removed, sync) = try await observed(c, keys, 4)
            let final = try #require(try await GroupFlowTests.groupState(c,keys.masterKey))
            try #require(final.revision == 4 && !final.isMember(c.aliceAci))
            let flags = previous | sharing | key
            let size = try #require(removed.groupChange?.count)
            let expected = try SystemOracle.replay(["audience \(flags) \(size)"], mode: "handoffs")
            let addressed = removed.groupMaster == keys.masterKey.base64EncodedString()
            #expect("\(addressed) \(removed.groupChange != nil) \(removed.groupProfile)" == expected[0])
            #expect(!removed.groupProfile && !sync.groupProfile)
        }
    }
}
