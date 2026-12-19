// "Remove and delete messages" / "End group and delete messages" (8.39's super remove).

import Foundation
import GRDB
import SignalProtos
import Testing
@testable import SignalCore

private let us = "11111111-2222-4111-8111-111111111111", alice = "22222222-2222-4222-8222-222222222222", bob = "33333333-3333-4333-8333-333333333333"

@Suite struct GroupDeleteDataTests {
    private func group() -> GroupV2State {
        var s = GroupV2State()
        s.revision = 3
        s.name = "Club"
        s.membersV2 = [us, alice, bob].map { GroupMember(aci: $0, role: GroupRole.administrator, joinedAtVersion: 0) }
        return s
    }

    private func actions(_ set: (inout DecryptedGroupActions) -> Void) -> DecryptedGroupActions {
        var d = DecryptedGroupActions(version: 4)
        d.sourceServiceId = alice
        set(&d)
        return d
    }

    @Test func wire() throws {
        var context = Signalservice_GroupContextV2()
        #expect(GroupDeleteData(context, sender: alice) == nil)
        for data in [GroupDeleteData(sender: alice, memberAcis: [us, bob]), GroupDeleteData(sender: alice, terminate: true)] {
            context.deleteData = data.proto
            let read = try Signalservice_GroupContextV2(serializedBytes: try context.serializedBytes() as Data)
            #expect(GroupDeleteData(read, sender: alice) == data)
        }
        context.deleteData.memberAcis = [Data([1]) + Data(repeating: 2, count: 16), Data()]      // a PNI's bytes, nothing
        #expect(GroupDeleteData(context, sender: alice)?.memberAcis == [])
    }

    /// Only from whoever made the change: the group server does not sign the request.
    @Test func onlyTheChangesAuthorMayAsk() {
        let d = actions { $0.deleteMembers = [us] }
        #expect(GroupDeleteData(sender: alice, memberAcis: [us]).accepted(for: d) != nil)
        #expect(GroupDeleteData(sender: bob, memberAcis: [us]).accepted(for: d) == nil)
        var anonymous = d
        anonymous.sourceServiceId = nil
        #expect(GroupDeleteData(sender: alice, memberAcis: [us]).accepted(for: anonymous) == nil)
    }

    @Test func applyAndDiff() {
        func run(_ d: DecryptedGroupActions, _ data: GroupDeleteData?, from old: GroupV2State) -> (GroupV2State, [GroupChangeDetail]) {
            let s = GroupChangeApply.apply(d, to: old, ourAci: us, deleteData: data).state
            return (s, GroupDiff.extract(old: old, current: s, ourAci: us, ourPni: nil, source: alice, deleteData: data).flatMap(\.details))
        }
        let removeUs = actions { $0.deleteMembers = [us] }, removeBob = actions { $0.deleteMembers = [bob] }, end = actions { $0.terminate = true }
        var (state, details) = run(removeUs, .init(sender: alice, memberAcis: [us]), from: group())
        #expect(state.deleteData && details.map(\.deleteData) == [true] && details[0].type == "member-remove")
        (state, details) = run(removeUs, nil, from: group())
        #expect(!state.deleteData && details.map(\.deleteData) == [nil])
        // Named, but not removed by this change: nothing.
        (state, details) = run(removeBob, .init(sender: alice, memberAcis: [us, bob]), from: group())
        #expect(!state.deleteData && details.map(\.deleteData) == [true] && details[0].aci == bob)
        (state, details) = run(removeUs, .init(sender: alice, terminate: true), from: group())
        #expect(!state.deleteData && !state.terminated)
        (state, details) = run(end, .init(sender: alice, terminate: true), from: group())
        #expect(state.deleteData && state.terminated && details.map(\.type) == ["terminated"] && details[0].deleteData == true)
        (state, details) = run(end, nil, from: group())
        #expect(!state.deleteData && state.terminated && details[0].deleteData == nil)
        // Added again.
        var gone = group()
        gone.membersV2.removeFirst()
        gone.deleteData = true
        (state, _) = run(actions { $0.addMembers = [.init(aci: us, role: GroupRole.default, profileKey: nil, joinFromInviteLink: false)] }, nil, from: gone)
        #expect(!state.deleteData && state.isMember(us))
    }
}

@Suite(.serialized) struct GroupDeleteDataFlowTests {
    private static func texts(_ c: LinkedClient, _ chat: String) async throws -> [String] {
        try await c.database.pool.read { db in
            try String.fetchAll(db, sql: "SELECT type || ':' || IFNULL(body, '') FROM messages WHERE conversationId = ? ORDER BY received_at", arguments: [chat])
        }
    }

    private static func chat(_ c: LinkedClient, _ keys: GroupKeys) async throws -> String {
        let groupId = keys.groupId
        let stored = try await c.database.pool.read { db -> GroupStore.Stored? in try GroupStore.find(db, groupId: groupId) }
        return try #require(stored).conversationId
    }

    private static func json(_ c: LinkedClient, _ chat: String) async throws -> [String] {
        try await c.database.pool.read { db in
            Array(try MessageStore.jsonObject(String.fetchOne(db, sql: "SELECT json FROM conversations WHERE id = ?", arguments: [chat]) ?? "{}").keys)
        }
    }

    /// Removed by an admin who asked for it: only the change is left, and the group's name.
    @Test func beingRemovedDeletesTheChat() async throws {
        for asked in [true, false] {
            try await LinkedClient.with { c in
                let keys = try await c.groups.create(title: "Club", members: [c.aliceAci])
                let (_, _) = try await c.messenger.sendGroupMessage("secret", masterKey: keys.masterKey)
                let stored = try #require(try await c.database.pool.read { db in try GroupStore.find(db, groupId: keys.groupId) })
                let chat = stored.conversationId
                try await c.database.pool.write { db in
                    try MessageStore.updateConversationJSON(db, conversationId: chat) { $0["draft"] = "half a reply"; $0["description"] = "about us" }
                }
                var d = DecryptedGroupActions(version: (stored.state?.revision ?? 0) + 1)
                d.sourceServiceId = c.aliceAci
                d.deleteMembers = [c.phoneAci]
                let request = asked ? GroupDeleteData(sender: c.aliceAci, memberAcis: [c.phoneAci]) : nil
                let change = d
                _ = try await c.groups.integrate([(change, nil)], stored: stored, timestamp: TestClock.next(), deleteData: request)
                let left = try await Self.texts(c, chat), fields = try await Self.json(c, chat)
                let after = try #require(try await c.database.pool.read { db in try GroupStore.load(db, conversationId: chat) })
                #expect(after.left && after.state?.name == "Club" && after.state?.deleteData == asked)
                if asked {
                    #expect(left == ["group-v2-change:"])
                    #expect(!fields.contains("draft") && !fields.contains("description") && !fields.contains("membersV2") && fields.contains("masterKey"))
                } else {
                    #expect(left.contains("outgoing:secret") && fields.contains("draft"))
                }
            }
        }
    }

    /// Ending a group with its data: the server ends it, and our own copy goes too.
    @Test func endingAGroupDeletesOurCopy() async throws {
        try await LinkedClient.with { c in
            let keys = try await c.groups.create(title: "Club", members: [c.aliceAci])
            _ = try await c.messenger.sendGroupMessage("secret", masterKey: keys.masterKey)
            let chat = try await Self.chat(c, keys)
            try await c.groups.terminate(keys, deleteData: true)
            let after = try #require(try await c.database.pool.read { db in try GroupStore.load(db, conversationId: chat)?.state })
            #expect(after.terminated && after.deleteData && after.membersV2.isEmpty && after.name == "Club")
            #expect(try await Self.texts(c, chat) == ["group-v2-change:"])
        }
    }

    /// Our own removal of someone, with their data, keeps our chat and says so.
    @Test func removingSomeoneKeepsOurChat() async throws {
        try await LinkedClient.with { c in
            let keys = try await c.groups.create(title: "Club", members: [c.aliceAci])
            _ = try await c.messenger.sendGroupMessage("secret", masterKey: keys.masterKey)
            let chat = try await Self.chat(c, keys)
            let state = try #require(try await GroupFlowTests.groupState(c, keys.masterKey))
            if state.isMember(c.aliceAci) {
                try await c.groups.removeMember(keys, c.aliceAci, deleteData: true)
                let detail = try await c.database.pool.read { db -> String? in
                    try String.fetchOne(db, sql: """
                        SELECT json_extract(json, '$.groupV2Change.details[0].type') || json_extract(json, '$.groupV2Change.details[0].deleteData')
                        FROM messages WHERE conversationId = ? AND type = 'group-v2-change' ORDER BY received_at DESC LIMIT 1
                        """, arguments: [chat])
                }
                #expect(detail == "member-remove1")
            }
            #expect(try await Self.texts(c, chat).contains("outgoing:secret"))
        }
    }

    /// `doesGroupUpdateWarrantNotification`: removed by someone else, or the group ended.
    @Test func notifies() throws {
        func change(from: String?, _ details: [[String: Any]]) throws -> Bool {
            var c: [String: Any] = ["details": details]
            c["from"] = from
            return try NotificationPolicy.notifyingGroupChange(["groupV2Change": c], ourAci: us) != nil
        }
        let removed: [String: Any] = ["type": "member-remove", "aci": us], ended: [String: Any] = ["type": "terminated"]
        #expect(try change(from: alice, [removed]) && change(from: nil, [removed]) && change(from: alice, [ended]))
        #expect(try !change(from: us, [removed]) && !change(from: us, [ended]))
        #expect(try !change(from: alice, [["type": "member-remove", "aci": bob]]))
        #expect(try !change(from: alice, [removed, ["type": "title", "newTitle": "x"]]) && !change(from: alice, []))
    }
}
