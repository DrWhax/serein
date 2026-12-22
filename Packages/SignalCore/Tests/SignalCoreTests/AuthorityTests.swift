import Foundation
import GRDB
import LibSignalClient
import MessageParsing
import SignalProtos
import Synchronization
import Testing
@testable import SignalCore

@Suite(.enabled(if: SystemOracle.available, "build the oracle: Tools/verify-system.sh"))
struct AuthorityTests {
    private struct Fixture: Decodable {
        let tag: String
        let requests, restores: [[Int]]
    }

    private func fixture() throws -> Fixture {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../")
        let input = try Data(contentsOf: root.appendingPathComponent("Verification/System/desktop-authority.json"))
        let f = try JSONDecoder().decode(Fixture.self, from: input)
        let pin = try String(contentsOf: root.appendingPathComponent("Tools/upstream-desktop.txt"), encoding: .utf8)
        try #require(f.tag == pin.trimmingCharacters(in: .whitespacesAndNewlines))
        return f
    }

    @Test func responseHistories() throws {
        let rows = try fixture().requests
        try #require(rows.count == 144)
        let expected = try SystemOracle.replay(rows.map { "0 \($0[0]) \($0[1]) \($0[2])" }, mode: "authority")
        let (store, url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        try store.pool.write { db in
            let me = LinkAndSyncUnitTests.account()
            try me.save(db)
            for (i,row) in rows.enumerated() {
                let peer = UUID().uuidString.lowercased()
                let chat = try MessageStore.privateConversation(db, serviceId: peer)
                try ConversationState.setBlocked(db, serviceId: peer, groupId: nil, row[0] & 1 != 0)
                try MessageStore.updateConversationJSON(db, conversationId: chat) { $0["profileSharing"] = row[0] & 2 != 0 }
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "request", sentAt: 1,
                    source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
                var actual: [Int] = []
                for action in [row[1],row[2],row[1]] {
                    try ConversationState.applyResponse(db, conversationId: chat,
                        try #require(MessageRequestResponse(rawValue: action)), ourAci: me.aci)
                    let json = try #require(try StorageLocal.conversation(db, id: chat)?.json)
                    let deleted = try String.fetchOne(db, sql: "SELECT id FROM messages WHERE id=?", arguments: [id]) == nil
                    let blocked = try BlockedList.contains(db, contact: peer)
                    actual += [blocked ? 1 : 0, json["profileSharing"] as? Bool == true ? 1 : 0, deleted ? 1 : 0,
                               json["isReportingSpam"] as? Bool == true ? 1 : 0, json["messageRequestResponseType"] as? Int ?? -1]
                }
                try #require(actual == Array(row.dropFirst(3)), "Desktop history \(i)")
                try #require(actual.map(String.init).joined(separator: " ") == expected[i], "Lean history \(i)")
            }
        }
    }

    @Test func restoredMarkers() throws {
        let rows = try fixture().restores
        try #require(rows.count == 9)
        let expected = try SystemOracle.replay(rows.map { "1 \($0[0]) \($0[1])" }, mode: "authority")
        let (store,url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        try store.pool.write { db in
            let me = LinkAndSyncUnitTests.account()
            try me.save(db)
            for (i,row) in rows.enumerated() {
                let peer = UUID().uuidString.lowercased()
                let chat = try MessageStore.privateConversation(db, serviceId: peer)
                var importer = try BackupImporter(db: db, account: me, now: Int64(row[1]))
                importer.chats[1] = chat
                importer.recipients[2] = .init(conversationId: chat, serviceId: peer)
                var item = BackupProto_ChatItem()
                item.chatID = 1
                item.authorID = 2
                item.dateSent = 100
                item.expiresInMs = 2000
                item.expireStartDate = 1000
                item.incoming.dateReceived = 100
                switch row[0] {
                case 0: item.standardMessage.text.body = "past"
                case 1: item.remoteDeletedMessage = .init()
                default: item.adminDeletedMessage.adminID = 2
                }
                try importer.fromChatItem(item)
                let found = try Row.fetchOne(db, sql: "SELECT json, isErased FROM messages WHERE conversationId=?", arguments: [chat])
                let json = try MessageStore.jsonObject(found?["json"] as String? ?? "{}")
                let erased = json["isErased"] as? Bool == true
                #expect((found?["isErased"] as Bool? ?? false) == erased)
                let actual = [found != nil, json["body"] as? String == "past", erased,
                              json["deletedForEveryone"] as? Bool == true, json["deletedForEveryoneByAdminAci"] as? String == peer].map { $0 ? 1 : 0 }
                #expect(actual == Array(row.dropFirst(2)))
                #expect(actual.map(String.init).joined(separator: " ") == expected[i])
            }
        }
    }

    @Test func delayedDisclosure() async throws {
        let inputs = (0..<64).flatMap { mask in [2999,3000,3001].map { (mask,$0) } }
        let expected = try SystemOracle.replay(inputs.map { "2 \($0.0) \($0.1)" }, mode: "authority")
        try await LinkedClient.with { c in
            let (id,_) = try await c.receiveFromAlice("ping", withProfileKey: true)
            let aci = c.account.aci
            try await c.database.pool.write { db in
                let base = try #require(try Account.load(db))
                try ConversationState.setMessageTimer(db, messageId: id, seconds: 2, startedAt: 1000)
                let auth = try #require(try NotificationAuthorization.load(db, messageId: id, aci: aci, now: 1000))
                for (i,(mask,now)) in inputs.enumerated() {
                    try db.inSavepoint {
                        var other = base
                        if mask & 1 != 0 { other.aci = UUID().uuidString.lowercased() }
                        if mask & 2 != 0 { other.deviceId += 1 }
                        if mask & 4 != 0 { other.aciIdentity = .generate() }
                        try other.save(db)
                        if mask & 8 != 0 {
                            var settings = auth.settings
                            settings.setting = .count
                            try settings.save(db)
                        }
                        if mask & 16 != 0 {
                            try db.execute(sql: "UPDATE messages SET body='changed', json=json_set(json,'$.body','changed') WHERE id=?", arguments: [id])
                        }
                        if mask & 32 != 0 { try DeleteForMe.deleteMessage(db, id) }
                        let current = try auth.current(db, now: Int64(now))
                        try #require(String(current) == expected[i], "delayed notification \(i)")
                        return .rollback
                    }
                }
            }
        }
    }

    @Test func writerIsolation() throws {
        enum Abort: Error { case retry }
        let (database,url) = try LinkedClient.temporaryDatabase()
        defer { try? database.pool.close(); try? FileManager.default.removeItem(at: url) }
        let me = LinkAndSyncUnitTests.account(), peer = UUID().uuidString.lowercased()
        let keys = try GroupKeys.generate()
        let receiver = MessageReceiver(account: me, database: database, trustRoots: [], parser: InProcessMessageParser())
        let chat = try database.pool.write { db in
            try me.save(db)
            let chat = try GroupStore.conversation(db, keys: keys).conversationId
            var state = GroupV2State()
            state.revision = 1
            state.membersV2 = [me.aci,peer].map { GroupMember(aci: $0, role: 1, joinedAtVersion: 1) }
            try GroupStore.save(db, conversationId: chat, state: state, ourAci: me.aci)
            return chat
        }
        func envelope() -> Signalservice_Envelope {
            var e = Signalservice_Envelope()
            e.clientTimestamp = TestClock.next()
            e.serverTimestamp = e.clientTimestamp
            e.serverGuid = UUID().uuidString.lowercased()
            e.type = .unidentifiedSender
            e.destinationServiceID = me.aci
            e.content = Data([1])
            return e
        }
        func dispatch(_ db: Database, _ e: Signalservice_Envelope) throws -> [ReceiveEvent] {
            try #require(db.isInsideTransaction)
            var m = Signalservice_Content()
            m.dataMessage.body = "writer fixture"
            m.dataMessage.timestamp = e.clientTimestamp
            m.dataMessage.groupV2.masterKey = keys.masterKey
            m.dataMessage.groupV2.revision = 1
            let d = MessageReceiver.Decrypted(sender: peer, senderDevice: 1, content: m, sealed: true, groupId: nil)
            return try receiver.dispatch(d, envelope: e, db)
        }
        @Sendable func count(_ db: Database) throws -> Int {
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages WHERE body = 'writer fixture'") ?? -1
        }
        let first = envelope()
        let id = try database.pool.write { try receiver.cache(first, $0) }
        do {
            _ = try MessageReceiver.consume(database.pool, id: id) { db,_ in
                _ = try dispatch(db, first)
                try #require(try count(db) == 1)
                throw Abort.retry
            }
            Issue.record("writer did not roll back")
        } catch Abort.retry {}
        try database.pool.read { db throws -> Void in
            #expect(try count(db) == 0)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM unprocessed WHERE id=?", arguments: [id]) == 1)
        }
        let removed = Mutex(false)
        let committed = try MessageReceiver.consume(database.pool, id: id) { db,_ in
            // Queue the revocation before dispatch. The serial writer must
            // finish the entire current transaction before starting it.
            database.pool.asyncWrite({ sql in
                try #require(try count(sql) == 1)
                var state = try #require(try GroupStore.load(sql, conversationId: chat)?.state)
                state.revision += 1
                state.membersV2.removeAll { $0.aci == peer }
                try GroupStore.save(sql, conversationId: chat, state: state, ourAci: me.aci)
            }, completion: { _,result in
                if case .success = result { removed.withLock { $0 = true } }
            })
            let events = try dispatch(db, first)
            #expect(!removed.withLock { $0 })
            try #require(try count(db) == 1)
            return events
        }
        try database.pool.write { _ in try #require(removed.withLock { $0 }) }
        #expect(committed?.isEmpty == false)
        let duplicate = try MessageReceiver.consume(database.pool, id: id) { _,_ in
            Issue.record("duplicate dispatch")
            return []
        }
        #expect(duplicate == nil)
        let second = envelope()
        let next = try database.pool.write { try receiver.cache(second,$0) }
        _ = try MessageReceiver.consume(database.pool, id: next) { db,_ in try dispatch(db,second) }
        try database.pool.read { db throws -> Void in
            #expect(try count(db) == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM unprocessed") == 0)
        }
    }

    @Test(.timeLimit(.minutes(1))) func retirementFence() async throws {
        // Cancellation is not a completion signal. Hold several callbacks
        // until all of them have observed closure of the admission gate.
        let work = SessionWork()
        let (starts, signal) = AsyncStream<CheckedContinuation<Void,Never>>.makeStream()
        let finished = Mutex(0)
        for _ in 0..<5 {
            try #require(work.start {
                await withCheckedContinuation { signal.yield($0) }
                finished.withLock { $0 += 1 }
            })
        }
        var waiting: [CheckedContinuation<Void,Never>] = []
        for await continuation in starts {
            waiting.append(continuation)
            if waiting.count == 5 { break }
        }
        let drain = Task { await work.stopAndWait() }
        while !work.closed { await Task.yield() }
        #expect(!work.start { Issue.record("late callback ran") })
        #expect(finished.withLock { $0 } == 0)
        waiting.forEach { $0.resume() }
        await drain.value
        #expect(finished.withLock { $0 } == 5)
        await work.stopAndWait()

        let (database,url) = try LinkedClient.temporaryDatabase()
        defer { try? database.pool.close(); try? FileManager.default.removeItem(at: url) }
        let (started, gate) = AsyncStream<CheckedContinuation<Void,Never>>.makeStream()
        let refreshFinished = Mutex(false)
        let receiver = MessageReceiver(account: LinkAndSyncUnitTests.account(), database: database, trustRoots: [],
            parser: InProcessMessageParser(), groupRefresher: { _,_,_,_,_ in
                await withCheckedContinuation { gate.yield($0) }
                refreshFinished.withLock { $0 = true }
                return .retry
            })
        let needed = GroupRefreshNeeded(masterKey: Data(repeating: 1,count: 32), revision: 1, groupChange: nil,
                                        timestamp: 1, deleteData: nil)
        receiver.queue.async { receiver.refreshGroup(needed, heldId: "held") }
        for await release in started {
            let drain = Task { await receiver.stopAndWait() }
            while !receiver.isRetired { await Task.yield() }
            #expect(!refreshFinished.withLock { $0 })
            release.resume()
            await drain.value
            break
        }
        #expect(refreshFinished.withLock { $0 })
        let ack = Mutex(false)
        receiver.handleIncoming(Data(), serverDeliveryTimestamp: 1) { ack.withLock { $0 = true } }
        receiver.emit(.queueEmpty)
        var iterator = receiver.events.makeAsyncIterator()
        #expect(await iterator.next() == nil)
        #expect(!ack.withLock { $0 })
        #expect(receiver.deferred.withLock { $0.isEmpty })
    }

    @Test func boundAttempt() throws {
        let (database,url) = try LinkedClient.temporaryDatabase()
        defer { try? database.pool.close(); try? FileManager.default.removeItem(at: url) }
        let me = LinkAndSyncUnitTests.account(), peer = UUID().uuidString.lowercased()
        let socket = SocketManager(net: Net(env: .staging, userAgent: "SignalSafe-Tests", buildVariant: .production))
        let sender = MessageSender(account: me, database: database, socket: socket, trustRoots: [])
        let identity = IdentityKeyPair.generate().identityKey.serialize()
        let changed = IdentityKeyPair.generate().identityKey.serialize()
        let expected = try SystemOracle.replay((0..<8).map { "3 \($0)" }, mode: "authority")
        try database.pool.write { try me.save($0) }
        for i in 0..<8 {
            let id = try database.pool.write { db in
                try BlockedList.serviceIds.set(db, peer, blocked: i & 2 != 0, at: Int64(i+1))
                try ProtocolStore.setIdentity(db, serviceId: peer, key: i & 1 == 0 ? identity : changed, verified: .verified)
                let chat = try MessageStore.privateConversation(db, serviceId: peer)
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "outgoing", body: "original",
                    sentAt: UInt64(i+1), source: nil, sourceDevice: nil, serverGuid: nil, serverTimestamp: nil, unidentified: false))
                if i & 4 != 0 { try MessageModifiers.erase(db, id) }
                return id
            }
            var messages = [2,4].map { MessageSender.DeviceMessage(type: 1, destinationDeviceId: UInt32($0),
                destinationRegistrationId: 1, content: Data([UInt8($0)]).base64EncodedString()) }
            let attempt = MessageSender.DirectAttempt(peer: peer, payload: .init(content: .init(),timestamp: 123), ids: [id],
                messages: messages, identity: identity, accessKey: nil, story: false, scope: nil)
            messages.removeAll()
            let body = try #require(try JSONSerialization.jsonObject(with: attempt.body(local: me.aci)) as? [String:Any])
            let wire = try #require(body["messages"] as? [[String:Any]])
            #expect(wire.compactMap { $0["destinationDeviceId"] as? UInt32 } == attempt.devices)
            #expect(wire.compactMap { $0["content"] as? String } == ["Ag==","BA=="])
            #expect(attempt.path == "/v1/messages/\(peer)")
            let allowed: Bool
            do { try SocketManager.authorizeSubmission(attempt.authorization(sender)); allowed = true }
            catch JobError.permanent { allowed = false }
            catch SendError.untrustedIdentities { allowed = false }
            #expect(String(allowed) == expected[i])
        }
    }
}
