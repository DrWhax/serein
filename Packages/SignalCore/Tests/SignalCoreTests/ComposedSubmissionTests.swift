import Foundation
import GRDB
import LibSignalClient
import Testing
@testable import SignalCore

/// One reply with an attached profile key, after the inbound gate. The worker
/// stops at the transport boundary. No remote request is made.
@Suite(.enabled(if: SystemOracle.available, "build the oracle: Tools/verify-system.sh"))
struct ComposedSubmissionTests {
    private struct Fixture: Sendable {
        let db: SignalDatabase
        let me: Account
        let peer: String
        let group: GroupKeys
        let chat: String
        let message: String
        let key: Data

        func update(_ sql: Database, _ v: Int) throws {
            var live = me
            switch v {
            case 1: try BlockedList.groups.set(sql, group.groupIdBase64, blocked: true)
            case 2,3,4,22,25,26,27:
                try MessageStore.updateConversationJSON(sql, conversationId: chat) { row in
                    switch v {
                    case 2: row["profileSharing"] = false
                    case 3: row["profileSharing"] = nil
                    case 4: row["profileSharing"] = NSNull()
                    case 22: row["left"] = true
                    case 25: row["revision"] = nil
                    case 26: row["left"] = nil
                    default: row["left"] = NSNull()
                    }
                }
            case 5,6,7:
                var state = try #require(try GroupStore.load(sql, conversationId: chat)?.state)
                state.revision += 1
                if v == 5 { state.terminated = true }
                else { state.membersV2.removeAll { $0.aci == (v == 6 ? peer : me.aci) } }
                try GroupStore.save(sql, conversationId: chat, state: state, ourAci: me.aci)
            case 8: try ProtocolStore.setIdentity(sql, serviceId: peer, key: IdentityKeyPair.generate().identityKey.serialize(), verified: .verified)
            case 9: try ProtocolStore.setVerified(sql, serviceId: peer, .unverified)
            case 10: try sql.execute(sql: "DELETE FROM identityKeys WHERE id = ?", arguments: [peer])
            case 11: try MessageModifiers.erase(sql, message)
            case 12: try DeleteForMe.deleteMessage(sql, message)
            case 13: try sql.execute(sql: "UPDATE messages SET json=json_set(json,'$.isErased',NULL) WHERE id=?", arguments: [message])
            case 14: try sql.execute(sql: "UPDATE messages SET json=json_remove(json,'$.isErased') WHERE id=?", arguments: [message])
            case 24: try sql.execute(sql: "UPDATE messages SET json=json_set(json,'$.isErased',json('false')) WHERE id=?", arguments: [message])
            case 20: try sql.execute(sql: "DELETE FROM items WHERE id='profileKey'")
            case 23: try sql.execute(sql: "DELETE FROM items WHERE id='uuid_id'")
            case 15...19,21:
                switch v {
                case 15: live.deviceId += 1
                case 16: live.password += "x"
                case 17: live.aciRegistrationId += 1
                case 18: live.aciIdentity = .generate()
                case 19: live.aci = UUID().uuidString.lowercased()
                default: live.profileKey = SignalCrypto.randomBytes(32)
                }
                try live.save(sql)
            default: break
            }
        }
    }

    private func prepare(_ db: SignalDatabase, _ stamp: UInt64) async throws -> Fixture {
        let peer = UUID().uuidString.lowercased()
        let group = try GroupKeys.generate()
        let key = IdentityKeyPair.generate().identityKey.serialize()
        var owner = LinkAndSyncUnitTests.account()
        owner.profileKey = SignalCrypto.randomBytes(32)
        let me = owner
        return try await db.pool.write { sql in
            try me.save(sql)
            let chat = try GroupStore.conversation(sql, keys: group).conversationId
            var state = GroupV2State()
            state.revision = 1
            state.membersV2 = [me.aci,peer].map { GroupMember(aci: $0, role: 1, joinedAtVersion: 1) }
            try GroupStore.save(sql, conversationId: chat, state: state, ourAci: me.aci)
            let stored = try #require(try GroupStore.load(sql, conversationId: chat)?.state)
            try #require(MessageReceiver.mayPost(peer, in: stored, ourAci: me.aci))
            try MessageStore.setProfileSharing(sql, conversationId: chat)
            try ProtocolStore.setIdentity(sql, serviceId: peer, key: key, verified: .verified)
            _ = try MessageStore.insert(sql, .init(conversationId: chat, type: "incoming", body: "question",
                sentAt: stamp, source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
            let id = try MessageStore.insert(sql, .init(conversationId: chat, type: "outgoing", body: "answer",
                sentAt: stamp+1, source: me.aci, sourceDevice: me.deviceId, serverGuid: nil, serverTimestamp: nil, unidentified: false))
            return Fixture(db: db, me: me, peer: peer, group: group, chat: chat, message: id, key: key)
        }
    }

    private enum Abort: Error { case rollback }

    private func run(_ f: Fixture, socket: SocketManager, v: Int, cut: Int) async throws -> Bool {
        let sender = MessageSender(account: f.me, database: f.db, socket: socket, trustRoots: [])
        let profile = try #require(f.me.profileKey)
        let check = sender.authorization(to: f.peer, groupId: f.group.groupId, messageIds: [f.message],
                                         encryptedIdentity: f.key, profileKey: profile)
        try check()
        let queue = JobQueue(database: f.db)
        let (started, ready) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        let (results, finish) = AsyncStream<Int>.makeStream()
        let kind = "held-\(f.message)"
        await queue.register(kind) { _ in
            // A test-only barrier on either side of the transport cancellation
            // check makes both interleavings deterministic, even on a busy host.
            do {
                if cut == 3 { try Task.checkCancellation() }
                ready.yield()
                for await _ in release { break }
                if cut == 3 {
                    // This cut explicitly splits the two synchronous steps above.
                    try check()
                } else {
                    try SocketManager.authorizeSubmission {
                        if cut == 6 || cut == 7 {
                            // Commit or abort after the cancellation poll and
                            // before the authorization snapshot is acquired.
                            do {
                                try f.db.pool.write { sql in
                                    try f.update(sql, v)
                                    if cut == 7 { throw Abort.rollback }
                                }
                            } catch Abort.rollback {}
                        }
                        try check()
                    }
                }
                finish.yield(1)
            } catch is CancellationError { finish.yield(0) }
              catch is JobError { finish.yield(0) }
              catch is SendError { finish.yield(0) }
              catch { finish.yield(-1) }
        }
        try await queue.enqueue(queueType: kind, payload: f.message)
        await queue.start()
        defer { resume.finish(); ready.finish(); finish.finish() }
        for await _ in started { break }
        let unblock = DispatchSemaphore(value: 0)
        var writer: Task<Void, Error>?
        if cut == 5 {
            let (staging, staged) = AsyncStream<Void>.makeStream()
            writer = Task {
                defer { staged.finish() }
                try await f.db.pool.write { sql in
                    try f.update(sql, v)
                    staged.yield()
                    guard unblock.wait(timeout: .now()+30) == .success else { throw Abort.rollback }
                }
            }
            for await _ in staging { break }
        } else if cut != 4 && cut < 6 {
            do {
                try await f.db.pool.write { sql in
                    try f.update(sql, v)
                    if cut == 1 { throw Abort.rollback }
                }
            } catch Abort.rollback { }
        }
        if cut == 2 || cut == 3 { await queue.stop() }
        resume.yield()
        var result = -1
        for await x in results { result = x; break }
        unblock.signal()
        try await writer?.value
        await queue.stopAndWait()
        if cut == 4 { try await f.db.pool.write { try f.update($0, v) } }
        try #require(result >= 0)
        return result == 1
    }

    @Test(.timeLimit(.minutes(3))) func composedAuthorization() async throws {
        let (db,url) = try LinkedClient.temporaryDatabase()
        defer { try? db.pool.close(); try? FileManager.default.removeItem(at: url) }
        let socket = SocketManager(net: Net(env: .staging, userAgent: "SignalSafe-Tests", buildVariant: .production))
        let cases = (0..<28).flatMap { v in (0..<8).map { (v,$0) } }
        let expected = try SystemOracle.replay(cases.map { "\($0.0) \($0.1)" }, mode: "composition")
        for (n, (v,cut)) in cases.enumerated() {
            let fixture = try await prepare(db, UInt64(1000 + n*2))
            let allowed = try await run(fixture, socket: socket, v: v, cut: cut)
            try #require(allowed == (expected[n] == "1"), "row variant \(v), cut \(cut)")
        }
    }
}
