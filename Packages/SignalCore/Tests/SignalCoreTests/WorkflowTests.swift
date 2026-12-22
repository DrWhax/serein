import Foundation
import GRDB
import SignalProtos
import Testing
@testable import SignalCore

@Suite(.enabled(if: SystemOracle.available, "build the oracle: Tools/verify-system.sh"))
struct WorkflowTests {
    @Test func linkedSyncAuthority() throws {
        let accounts = [UUID().uuidString.lowercased(), UUID().uuidString.lowercased()]
        let devices: [UInt32] = [0, 1, 2, 127, 128, .max]
        var rows: [String] = [], actual: [String] = []
        for a in accounts.indices { for b in accounts.indices {
            for sender in devices { for local in devices {
                rows.append("0 \(a) \(sender) \(b) \(local)")
                actual.append(String(MessageReceiver.acceptsLinkedSync(sender: accounts[a], device: sender,
                    ourAci: accounts[b], localDevice: local)))
            }}
        }}
        #expect(try SystemOracle.replay(rows, mode: "workflows") == actual)
    }

    @Test func competingTimers() throws {
        let (store, url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        var cases: [String] = [], actual: [String] = []
        try store.pool.write { db in
            let peer = UUID().uuidString.lowercased()
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            let versions: [UInt32] = [0,1,2,.max]
            func apply(_ v: UInt32, _ d: UInt32) throws {
                try ConversationState.applyIncomingTimer(db, conversationId: chat, seconds: d, version: v,
                    from: peer, sentAt: 11, isGroup: false, isUpdate: false)
            }
            func snapshot() throws -> String {
                let timer = try ConversationState.timer(db, conversationId: chat)
                return "\(timer.version) \(timer.seconds ?? 0)"
            }
            for v in versions { for w in versions { for x in versions { for y: UInt32 in [0,120] {
                var history: [String] = [], settled: [String] = []
                for reverse in [false,true] {
                    try MessageStore.updateConversationJSON(db, conversationId: chat) {
                        $0["expireTimerVersion"] = 1
                        $0["expireTimer"] = nil
                    }
                    if reverse { try apply(w,90); try apply(v,60) }
                    else { try apply(v,60); try apply(w,90) }
                    history.append(try snapshot())
                    try apply(x,y)
                    settled.append(try snapshot())
                }
                cases.append("2 \(v) \(w) \(x) \(y)")
                actual.append((history + settled).joined(separator: " "))
            }}}}
        }
        #expect(try SystemOracle.replay(cases, mode: "workflows") == actual)
    }

    @Test func profileCarriers() async throws {
        try await LinkedClient.with { c in
            let peer = c.aliceAci, sender = c.messenger.sender
            let key = try #require(c.account.profileKey)
            let chat = try await c.database.pool.write { try MessageStore.privateConversation($0, serviceId: peer) }
            @Sendable func grant(_ value: Int) async throws {
                try await c.database.pool.write { db in
                    try MessageStore.updateConversationJSON(db, conversationId: chat) { $0["profileSharing"] = value == 1 }
                }
            }
            var inputs: [String] = [], actual: [String] = []
            for k in 0..<6 { for initial in 0...1 { for final in 0...1 {
                try await grant(initial)
                inputs.append("1 \(k) \(initial) \(final)")
                let time = TestClock.next()
                var content = Signalservice_Content()
                switch k {
                case 2: content.editMessage.dataMessage.profileKey = key
                case 3: content.storyMessage.profileKey = key
                default:
                    content.dataMessage.profileKey = key
                    if k == 1 { content.dataMessage.reaction.emoji = "👍" }
                    if k == 4 { content.dataMessage.flags = ConversationState.profileKeyUpdateFlag }
                }
                var payload = OutgoingPayload(content: content, timestamp: time)
                if k == 5 {
                    let bytes: Data = try content.serializedBytes()
                    payload = try await c.database.pool.write { db in
                        try SendLog.record(db, timestamp: time, contentHint: 0, proto: bytes, urgent: false,
                                           recipient: peer, devices: [1], messageIds: [])
                        let p = try #require(try SendLog.find(db, recipient: peer, deviceId: 1, timestamp: time))
                        return try p.payload(for: peer, device: 1)
                    }
                }
                let prepared: OutgoingPayload
                do { prepared = try await sender.preparingProfile(payload, to: peer) }
                catch JobError.permanent { actual.append("reject"); continue }
                try await grant(final)
                guard let sent = prepared.attachedProfileKey else {
                    let bytes: Data = try prepared.content.serializedBytes()
                    let wire = try Signalservice_Content(serializedBytes: bytes)
                    #expect(!wire.dataMessage.hasProfileKey && !wire.editMessage.dataMessage.hasProfileKey && !wire.storyMessage.hasProfileKey)
                    actual.append("omit")
                    continue
                }
                try #require(sent == key)
                let check = sender.authorization(to: peer, groupId: Data(), messageIds: [],
                    resend: prepared.resendAuthorization, resendTargets: [1], profileKey: sent)
                do { try check(); actual.append("key") }
                catch JobError.permanent { actual.append("revoked") }
            }}}
            #expect(try SystemOracle.replay(inputs, mode: "workflows") == actual)
        }
    }

    @Test func durableRetry() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = SignalCrypto.randomBytes(32)
        let peer = UUID().uuidString.lowercased(), me = UUID().uuidString.lowercased()
        var actual: [String] = []
        for i in 0..<16 {
            let url = root.appendingPathComponent("\(i).sqlite")
            let first = try SignalDatabase(url: url, key: key)
            let time = TestClock.next()
            let held = try first.pool.write { db in
                try SendLog.record(db, timestamp: time, contentHint: 0, proto: Data([1]), urgent: false,
                                   recipient: peer, devices: [1,2], messageIds: [])
                let p = try #require(try SendLog.find(db, recipient: peer, deviceId: 1, timestamp: time))
                return SendLog.Authorization(payload: p, requester: peer, device: 1)
            }
            try first.pool.close()
            let second = try SignalDatabase(url: url, key: key)
            try second.pool.write { db in
                if i & 1 != 0 { try SendLog.deleteRecipient(db, recipient: peer, deviceId: 2, timestamp: time) }
                if i & 2 != 0 { try SendLog.deleteRecipient(db, recipient: peer, deviceId: 1, timestamp: time) }
                if i & 8 != 0 { try BlockedList.serviceIds.set(db, peer, blocked: true, at: 42) }
            }
            try second.pool.close()
            let third = try SignalDatabase(url: url, key: key)
            try third.pool.read { db in
                do {
                    try SendLog.authorize(db, held, ourAci: me, targets: i & 4 == 0 ? [1,2] : [1])
                    actual.append("true")
                } catch JobError.permanent { actual.append("false") }
            }
            try third.pool.close()
        }
        #expect(try SystemOracle.replay((0..<16).map { "3 \($0)" }, mode: "workflows") == actual)
    }

    @Test func terminalHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for expiry in [false,true] {
            let url = root.appendingPathComponent(UUID().uuidString)
            let copy = root.appendingPathComponent(UUID().uuidString)
            let key = SignalCrypto.randomBytes(32), peer = UUID().uuidString.lowercased()
            let store = try SignalDatabase(url: url, key: key)
            let (chat, id) = try store.pool.write { db in
                let chat = try MessageStore.privateConversation(db, serviceId: peer)
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "terminalhistory",
                    sentAt: 100, source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
                try SendLog.record(db, timestamp: 100, contentHint: 0, proto: Data([1]), urgent: true,
                                   recipient: peer, devices: [1], messageIds: [id], now: 100)
                if expiry {
                    try ConversationState.setMessageTimer(db, messageId: id, seconds: 2, startedAt: 1000)
                    try #require(try ConversationState.deleteExpired(db, now: 3000) == [id])
                } else { try MessageModifiers.erase(db, id) }
                return (chat, id)
            }
            try store.pool.barrierWriteWithoutTransaction { db in
                try #require(try Int.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)") == 0)
            }
            try store.pool.close()
            try FileManager.default.copyItem(at: url, to: copy)
            let restored = try SignalDatabase(url: copy, key: key)
            defer { try? restored.pool.close() }
            try restored.pool.write { db in
                if let target = try MessageModifiers.target(db, author: peer, sentAt: 100) {
                    let ctx = ModifierContext(sender: peer, timestamp: 101, serverTimestamp: 101,
                                              conversationId: chat, source: .someoneElse)
                    var edit = Signalservice_EditMessage()
                    edit.targetSentTimestamp = 100
                    edit.dataMessage.timestamp = 101
                    edit.dataMessage.body = "latehistory"
                    #expect(try !MessageModifiers.applyEdit(db, target, edit, ctx, ourAci: "me"))
                }
                #expect(try NotificationPolicy.pending(db, messageId: id, ourAci: "me") == nil)
                #expect(try SendLog.find(db, recipient: peer, deviceId: 1, timestamp: 100, now: 3001) == nil)
                #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages_fts WHERE messages_fts MATCH 'terminalhistory OR latehistory'") == 0)
            }
        }
    }
}
