// The phone unlinks this device: it stops connecting, the old keys go and the chats stay; linked
// again to the same account it carries on with them, and another account's link is refused.

import Foundation
import GRDB
import LibSignalClient
import MessageParsing
import SignalMediaDecoder
import Synchronization
import Testing
@testable import SignalCore

@Suite(.serialized) struct UnlinkTests {
    static func count(_ client: SignalClient, _ table: String) async throws -> Int {
        try await client.database.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM \(table)") ?? 0 }
    }

    /// Links `client` as a phone that scans its code; returns the code's URL too.
    static func link(_ client: SignalClient, _ server: MockServerHarness) async throws -> (Account, String) {
        let (urls, sink) = AsyncStream<String>.makeStream()
        let phone = Task { for await url in urls { _ = try await server.call("provision", ["url": url]); return url }; throw HarnessError(description: "no url") }
        let account = try await client.link(deviceName: "SignalSafe test") { url in sink.yield(url); sink.finish() }
        return (account, try await phone.value)
    }

    @Test func keepsTheChatsAndLinksAgain() async throws {
        let server = try await MockServerHarness.start()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("signalsafe-unlink-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = FixedKeyStore(key: SignalCrypto.randomBytes(32))
        func client() throws -> SignalClient {
            let config = SignalClient.Config(net: Net.localTestServer(userAgent: "SignalSafe-Tests", chatPort: UInt16(server.ready.port),
                                                                      rootCertificateDer: server.ready.certificateAuthorityDER),
                                             endpoints: .mockServer(port: server.ready.port, rootCertificateDER: server.ready.certificateAuthorityDER),
                                             trustRoots: server.ready.trustRoots, serverPublicParams: Data(base64Encoded: server.ready.serverPublicParams)!,
                                             genericServerPublicParams: Data(base64Encoded: server.ready.genericServerPublicParams)!)
            return try SignalClient(config: config, directory: dir, keyStore: keys, media: MediaDecoder(), parser: InProcessMessageParser())
        }
        let first = try client()
        let unlinked = Mutex(0)
        await first.setOnUnlinked { unlinked.withLock { $0 += 1 } }
        #expect(await first.isUnlinked() == false)      // never linked
        let (account, firstURL) = try await Self.link(first, server)
        #expect(firstURL.contains(LinkAndSync.capability))
        let events = await first.events()
        try await server.call("sendText", ["from": "alice", "text": "before", "timestamp": TestClock.next()])
        for await e in events { if case .message = e { break } }
        try await first.database.pool.write { try Items.set($0, "blocked-uuids", ["someone"]) }
        let order = try await first.database.pool.read { try Items.get($0, "receivedAtCounter", as: Int64.self) }

        // Unlinked while connected: the server closes the connection and refuses the next one.
        let current = try #require(await first.session)
        let gate = AsyncTestGate()
        let retired = Mutex(false)
        await first.setOnUnlinking { owner in retired.withLock { $0 = owner === current.messenger } }
        await current.jobs.register("held-for-unlink") { _ in await gate.hold() }
        _ = try await current.jobs.enqueue(queueType: "held-for-unlink", payload: 1)
        do {
            try await gate.waitUntilEntered()
            _ = try await server.call("unlinkDesktop")
            try await PasswordRotationTests.waitUntil("retirement before drain") { retired.withLock { $0 } }
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if await current.jobs.draining != 0, await !current.downloads.running,
                   await !current.stickerJobs.wantsRunning, await !current.maintenance.isRunning { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(await current.jobs.draining != 0)
            #expect(await !current.downloads.running)
            #expect(await !current.stickerJobs.wantsRunning)
            #expect(await !current.maintenance.isRunning)
            #expect(unlinked.withLock { $0 } == 0)
        } catch { await gate.release(); throw error }
        await gate.release()
        try await PasswordRotationTests.waitUntil("the unlink") { unlinked.withLock { $0 } == 1 }
        #expect(await first.isUnlinked())
        #expect(await first.session == nil)
        #expect(try await first.storedAccount() == nil)
        #expect(await first.socket.isConnected == false)
        #expect(await first.socket.reconnectTask == nil)
        for table in ["sessions", "preKeys", "signedPreKeys", "kyberPreKeys", "senderKeys", "jobs"] {
            #expect(try await Self.count(first, table) == 0, "\(table)")
        }
        #expect(try await Self.count(first, "messages") == 1)
        let items = try await first.database.pool.read { try Set(String.fetchAll($0, sql: "SELECT id FROM items")) }
        #expect(items.isSubset(of: Unlinking.preservedItems) && items.isSuperset(of: ["uuid_id", "blocked-uuids", "receivedAtCounter"]))
        #expect(items.isDisjoint(with: ["password", "identityKeyMap", "masterKey"]))
        await first.shutdown()

        // The next start finds it unlinked and asks the server nothing.
        let second = try client()
        #expect(try await second.resume() == nil)
        #expect(await second.isUnlinked())
        let (again, secondURL) = try await Self.link(second, server)
        // The phone's history would not be imported over these chats, so it is not asked for.
        #expect(!secondURL.contains(LinkAndSync.capability))
        #expect(again.aci == account.aci && again.password != account.password)
        #expect(await second.isUnlinked() == false)
        let moreEvents = await second.events()
        try await server.call("sendText", ["from": "alice", "text": "after", "timestamp": TestClock.next()])
        for await e in moreEvents { if case .message = e { break } }
        let chat = try #require(try await second.database.pool.read { try String.fetchOne($0, sql: "SELECT id FROM conversations WHERE serviceId = ?",
                                                                                       arguments: [server.ready.alice.aci.lowercased()]) })
        let shown = try await second.database.pool.read { try ConversationQueries.messages($0, conversationId: chat) }
        #expect(shown.filter { $0.notice == nil }.map(\.body) == ["before", "after"])
        #expect(try await second.database.pool.read { try Items.get($0, "receivedAtCounter", as: Int64.self) } ?? 0 > order ?? .max)

        // Unlinked while the app was not running: found at the next start.
        await second.shutdown()
        _ = try await server.call("unlinkDesktop")
        let third = try client()
        #expect(try await third.resume() == nil)
        #expect(await third.isUnlinked())
        #expect(try await Self.count(third, "messages") >= 2)

        // Another account's phone scans the code: refused, with nothing here touched.
        try await third.database.pool.write { try Items.set($0, "uuid_id", "\(UUID().uuidString.lowercased()).2") }
        await #expect(throws: LinkError.differentAccount) { _ = try await Self.link(third, server) }
        #expect(try await Self.count(third, "messages") >= 2)
        await third.shutdown()
        await server.stop()
    }

    /// Two passwords known (a change is under way): one round of refusals is no verdict.
    @Test func aPasswordChangeUnderWayIsNotAnUnlink() async throws {
        try await LinkedClient.with { c in
            let told = Mutex(0)
            await c.socket.disconnect()
            _ = try await DevicePasswords(database: c.database).begin()
            await c.socket.setCredentials(try #require(try await c.database.pool.read { try Account.load($0) }).credentials)
            await c.socket.setOnUnlinked { told.withLock { $0 += 1 } }
            _ = try await c.server.call("unlinkDesktop")
            await #expect(throws: (any Error).self) { try await c.socket.connect(listener: c.receiver) }
            #expect(await c.socket.isUnlinked == false)
            try await PasswordRotationTests.waitUntil("the second round") { await c.socket.isUnlinked }
            #expect(told.withLock { $0 } == 1)
        }
    }

    /// The forward dialog and the media gallery ask for messages the timeline has not loaded.
    @Test func messagesAreFoundByIdHoweverOld() async throws {
        let (database, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        let ids = try await database.pool.write { db -> [String] in
            let chat = try MessageStore.privateConversation(db, serviceId: UUID().uuidString.lowercased())
            for i in 0..<5 {
                try db.execute(sql: """
                    INSERT INTO messages (id, conversationId, type, body, sent_at, received_at, json) VALUES (?, ?, ?, ?, ?, ?, '{}')
                    """, arguments: ["m\(i)", chat, i == 4 ? "story" : "incoming", "text \(i)", i + 1, i + 1])
            }
            #expect(try ConversationQueries.messages(db, conversationId: chat, limit: 2).map(\.id) == ["m2", "m3"])
            return try ConversationQueries.messages(db, ids: ["m3", "m0", "gone", "m4"]).map(\.id)
        }
        #expect(ids == ["m3", "m0"])     // in the order asked for; a story is no chat message
    }
}
