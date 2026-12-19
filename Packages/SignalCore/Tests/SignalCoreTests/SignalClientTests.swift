// The app's client against the mock server: link, then a fresh client on the same folder
// resumes the stored account and receives.

import Foundation
import MessageParsing
import GRDB
import LibSignalClient
import SignalMediaDecoder
import SignalProtos
import Testing
@testable import SignalCore

struct FixedKeyStore: DatabaseKeyStore {
    let key: Data
    func loadOrCreateKey() throws -> Data { key }
    func deleteKey() throws {}
}

@Suite(.serialized) struct SignalClientTests {
    @Test func linksThenResumesAfterRestart() async throws {
        let server = try await MockServerHarness.start()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("signalsafe-client-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = FixedKeyStore(key: SignalCrypto.randomBytes(32))
        func config() -> SignalClient.Config {
            SignalClient.Config(net: Net.localTestServer(userAgent: "SignalSafe-Tests", chatPort: UInt16(server.ready.port),
                                                         rootCertificateDer: server.ready.certificateAuthorityDER),
                                endpoints: .mockServer(port: server.ready.port, rootCertificateDER: server.ready.certificateAuthorityDER),
                                trustRoots: server.ready.trustRoots, serverPublicParams: Data(base64Encoded: server.ready.serverPublicParams)!,
                                genericServerPublicParams: Data(base64Encoded: server.ready.genericServerPublicParams)!)
        }
        let first = try SignalClient(config: config(), directory: dir, keyStore: keys, media: MediaDecoder(), parser: InProcessMessageParser())
        #expect(try await first.storedAccount() == nil)
        let (urls, sink) = AsyncStream<String>.makeStream()
        let phone = Task { for await url in urls { return try await server.call("provision", ["url": url]) }; throw HarnessError(description: "no url") }
        let account = try await first.link(deviceName: "SignalSafe test") { url in sink.yield(url); sink.finish() }
        _ = try await phone.value
        #expect(account.deviceId > 1)

        // A new process: same folder and key, no linking.
        await first.shutdown()
        let (lines, lineSink) = AsyncStream<String>.makeStream()
        SignalClient.diagnostics.withLock { $0 = { lineSink.yield($0) } }
        defer { SignalClient.diagnostics.withLock { $0 = nil } }
        let second = try SignalClient(config: config(), directory: dir, keyStore: keys, media: MediaDecoder(), parser: InProcessMessageParser())
        // An envelope the first run stored and did not get to (not a good one: it is dropped).
        try await second.database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO unprocessed (id, type, timestamp, attempts, receivedAtCounter, urgent, story, serverGuid, serverTimestamp,
                    isEncrypted, content, messageAgeSec, destinationServiceId, sourceServiceId, sourceDevice)
                VALUES ('left', ?, 1, 1, 1, 1, 0, 'left', 1, 1, x'00', 0, ?, ?, 1)
                """, arguments: [Signalservice_Envelope.TypeEnum.plaintextContent.rawValue, account.aci, UUID().uuidString.lowercased()])
        }
        let session = try #require(try await second.resume())
        #expect(session.account.aci == account.aci)
        // Each start declares the device's capabilities again (afterEveryLinkedStartup).
        try await SignalClient.withTimeout(.seconds(15)) {
            for await line in lines where line.hasPrefix("capabilities") {
                #expect(line == "capabilities registered")
                return
            }
        }
        // The resumed session keeps house: expiring messages and pins on a timer, pre-keys on theirs.
        #expect(await session.maintenance.isRunning)
        let events = await second.events()
        let t = TestClock.next()
        try await server.call("sendText", ["from": "alice", "text": "after restart", "timestamp": t])
        for await e in events {
            if case .message(_, _, _, _, t, let body, _, _) = e { #expect(body == "after restart"); break }
        }
        let left = try await second.database.pool.read { try String.fetchAll($0, sql: "SELECT id FROM unprocessed") }
        #expect(left == [], "what the first run left was gone through")
        // What the app shows: the inbox row with its preview, then the reply in the timeline.
        var inbox = second.database.inboxUpdates().makeAsyncIterator()
        let rows = try #require(try await inbox.next())
        let chat = try #require(rows.first)
        #expect(chat.kind == .private && chat.unreadCount == 1 && chat.lastMessage?.body == "after restart")
        var timeline = second.database.timelineUpdates(conversationId: chat.id).makeAsyncIterator()
        #expect(try await timeline.next()?.map(\.body) == ["after restart"])
        _ = try await session.messenger.sendText("reply", to: try #require(chat.serviceId))
        while let next = try await timeline.next() {
            if next.last?.body == "reply", next.last?.status == .sent { break }
        }
        #expect(try await inbox.next()?.first?.lastMessage?.direction == .outgoing)
        await second.shutdown()
        await server.stop()
    }
}
