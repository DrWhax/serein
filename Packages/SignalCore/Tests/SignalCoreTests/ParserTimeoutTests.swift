// Messages the parser does not finish in time: kept, and tried again for as long as it takes, one
// at a time so that bytes made to hang the parser cannot hold up everyone else's messages.

import Foundation
import GRDB
import LibSignalClient
import MessageParsing
import SignalProtos
import Synchronization
import Testing
@testable import SignalCore

@Suite struct ParserTimeoutTests {
    /// Times out on the senders in `hung`, and notes who was parsed for.
    final class Parser: StructuredMessageParser {
        let hung = Mutex<Set<String>>([])
        let asked = Mutex<[String]>([])
        func trees(_ kind: MessageParseKind, _ bytes: Data, source: String) throws -> [ProtoTree] {
            let sender = String(source.dropFirst("content:".count).dropLast(".1".count))
            asked.withLock { $0.append(sender) }
            if hung.withLock({ $0.contains(sender) }) { throw MessageParserError.timedOut }
            return try InProcessMessageParser().trees(kind, bytes, source: source)
        }
        func takeAsked() -> [String] { asked.withLock { let a = $0; $0 = []; return a } }
    }

    final class Timers: Sendable {
        let due = Mutex<[(wait: Double, run: @Sendable () -> Void)]>([])
        func take() -> [(wait: Double, run: @Sendable () -> Void)] { due.withLock { let d = $0; $0 = []; return d } }
    }

    /// The receiver on a real database, with its waits run by hand.
    final class Rig {
        let db: SignalDatabase
        let url: URL
        let account: Account
        let parser = Parser()
        private var timers = Timers()
        private(set) var receiver: MessageReceiver!

        init() throws {
            (db, url) = try LinkedClient.temporaryDatabase()
            account = Account(aci: UUID().uuidString.lowercased(), pni: nil, number: "+14155550100", deviceId: 2, password: "pw", deviceName: "test",
                              aciIdentity: .generate(), pniIdentity: nil, aciRegistrationId: 1, pniRegistrationId: nil, profileKey: nil, masterKey: nil,
                              accountEntropyPool: nil, readReceipts: false)
            try db.pool.write { [account] in try account.save($0) }
            restart()
        }
        deinit { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }

        /// A new receiver on the same database, as after the app was started again.
        func restart() {
            let timers = Timers()
            self.timers = timers
            receiver = MessageReceiver(account: account, database: db, trustRoots: [], parser: parser, jobs: nil, groupRefresher: nil,
                                       afterWait: { _, wait, run in timers.due.withLock { $0.append((wait, run)) } })
        }

        func launch() {
            receiver.processCached()
            receiver.queue.sync {}
        }

        /// A retry request, the one message that needs no session to arrive.
        func deliver(from sender: String, _ timestamp: UInt64 = 1_700_000_000_000) throws {
            var c = Signalservice_Content()
            c.decryptionErrorMessage = try DecryptionErrorMessage(originalMessageBytes: Data([0]), type: .senderKey, timestamp: timestamp,
                                                                  originalSenderDeviceId: 5).serialize()
            var e = Signalservice_Envelope()
            e.type = .plaintextContent
            e.clientTimestamp = timestamp
            e.serverTimestamp = timestamp
            e.sourceServiceID = sender
            e.sourceDeviceID = 1
            e.destinationServiceID = account.aci
            e.content = try PlaintextContent(bytes: Data([0xC0]) + c.serializedData() + [0x80]).serialize()
            let bytes = try e.serializedData()
            receiver.queue.sync { receiver.handleIncoming(bytes, serverDeliveryTimestamp: 0, sendAck: {}) }
        }

        /// Runs the one wait there is, and says how long it was; nil without one.
        func runWait() -> Double? {
            let all = timers.take()
            #expect(all.count <= 1, "one try at a time")
            guard let t = all.first else { return nil }
            receiver.queue.sync { t.run() }
            return t.wait
        }

        func kept() throws -> Int { try db.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM unprocessed") ?? 0 } }

        /// Who was let in, once the receiver is done.
        func heard() async -> [String] {
            receiver.emit(.queueEmpty)
            var out: [String] = []
            for await e in receiver.events {
                if case .queueEmpty = e { break }
                if case .decryptionErrorReported(let sender, _, _, _) = e { out.append(sender) }
            }
            return out
        }
    }

    static func person() -> String { UUID().uuidString.lowercased() }

    @Test func aMessageIsKeptUntilTheParserFinishesIt() async throws {
        let rig = try Rig(), alice = Self.person()
        rig.parser.hung.withLock { $0 = [alice] }
        try rig.deliver(from: alice)
        // Well past any count of tries, at waits that grow to ten minutes.
        var waits: [Double] = []
        for _ in 0..<40 { waits.append(try #require(rig.runWait())) }
        #expect(waits.prefix(4) == [1, 2, 4, 8] && waits.last == 600 && waits == waits.sorted())
        #expect(try rig.kept() == 1)
        rig.parser.hung.withLock { $0 = [] }
        _ = rig.runWait()
        #expect(await rig.heard() == [alice])
        #expect(try rig.kept() == 0)
        #expect(rig.runWait() == nil, "nothing is left to wait for")
    }

    @Test func messagesThatNeverParseHoldUpNobody() async throws {
        let rig = try Rig(), hostile = (0..<20).map { _ in Self.person() }, alice = Self.person(), bob = Self.person()
        rig.parser.hung.withLock { $0 = Set(hostile + [bob]) }
        for h in hostile { try rig.deliver(from: h) }
        _ = rig.parser.takeAsked()
        // A good message is let in at once, without another try for the others.
        try rig.deliver(from: alice)
        #expect(rig.parser.takeAsked() == [alice])
        #expect(await rig.heard() == [alice])
        // Each wait costs one try, whatever the number of them.
        for _ in 0..<25 {
            #expect(rig.runWait() != nil)
            #expect(rig.parser.takeAsked().count == 1)
        }
        // A good one that met a busy moment goes before those that failed more often.
        try rig.deliver(from: bob)
        rig.parser.hung.withLock { _ = $0.remove(bob) }
        _ = rig.parser.takeAsked()
        _ = rig.runWait()
        #expect(rig.parser.takeAsked() == [bob])
        #expect(await rig.heard() == [bob])
        #expect(try rig.kept() == hostile.count)
        // It got through, so the next does not wait ten minutes.
        #expect(rig.runWait() == 1)
    }

    @Test func aRestartKeepsTryingWithoutARush() async throws {
        let rig = try Rig(), slow = (0..<5).map { _ in Self.person() }
        rig.parser.hung.withLock { $0 = Set(slow) }
        for s in slow { try rig.deliver(from: s) }
        rig.restart()
        _ = rig.parser.takeAsked()
        rig.launch()
        #expect(rig.parser.takeAsked() == [], "the start does not wait for a deadline each")
        rig.parser.hung.withLock { $0 = [] }
        while rig.runWait() != nil {}
        #expect(await rig.heard() == slow)
        #expect(try rig.kept() == 0)
    }

    /// Acknowledged and stored, then the app ended before it was processed: the server does not
    /// send it again.
    @Test func whatTheLastRunLeftIsProcessedAtTheStart() async throws {
        let rig = try Rig(), alice = Self.person()
        rig.receiver.groupPause.withLock { $0 = true }   // stored, and not processed
        try rig.deliver(from: alice)
        #expect(try rig.kept() == 1)
        rig.restart()
        rig.launch()
        #expect(await rig.heard() == [alice])
        #expect(try rig.kept() == 0)
    }

    @Test func bytesThatAreNoMessageDoNotStay() async throws {
        let rig = try Rig()
        var e = Signalservice_Envelope()
        e.type = .doubleRatchet
        e.clientTimestamp = 1_700_000_000_000
        e.serverTimestamp = e.clientTimestamp
        e.sourceServiceID = Self.person()
        e.sourceDeviceID = 1
        e.destinationServiceID = rig.account.aci
        e.content = Data([0])
        let bytes = try e.serializedData()
        rig.receiver.queue.sync { rig.receiver.handleIncoming(bytes, serverDeliveryTimestamp: 0, sendAck: {}) }
        #expect(try rig.kept() == 0)
    }

    @Test func aMessageTheAppDoesNotSurviveIsSetAside() async throws {
        let rig = try Rig(), alice = Self.person(), bob = Self.person()
        rig.receiver.groupPause.withLock { $0 = true }
        try rig.deliver(from: alice)
        try rig.deliver(from: bob)
        func crashes(_ n: Int) throws {
            try rig.db.pool.write { try $0.execute(sql: "UPDATE unprocessed SET unfinished = ? WHERE sourceServiceId = ?", arguments: [n, alice]) }
        }
        try crashes(MessageReceiver.unfinishedLimit)
        rig.restart()
        rig.launch()
        #expect(await rig.heard() == [bob])
        #expect(try rig.kept() == 1)
        // Fewer are forgiven, and a try that ends is not counted.
        try crashes(MessageReceiver.unfinishedLimit - 1)
        rig.parser.hung.withLock { $0 = [alice] }
        rig.launch()
        #expect(try await rig.db.pool.read { try Int.fetchOne($0, sql: "SELECT unfinished FROM unprocessed") } == 0)
        rig.parser.hung.withLock { $0 = [] }
        _ = rig.runWait()
        #expect(await rig.heard() == [alice])
    }
}
