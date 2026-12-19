// Verification/System. Compare the durable projection only. The oracle's volatile
// viewer stages are a specification, not observations of SignalSession.
import Foundation
import GRDB
import LibSignalClient
import Testing
@testable import SignalCore

private enum SystemOracle {
    static let path = ProcessInfo.processInfo.environment["SEREIN_SYSTEM_ORACLE"] ??
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Verification/System/.lake/build/bin/oracle").standardized.path
    static var available: Bool { FileManager.default.isExecutableFile(atPath: path) }

    static func replay(_ traces: [String]) throws -> [String] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("serein-system-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("in"), output = dir.appendingPathComponent("out")
        try Data((traces.joined(separator: "\n") + "\n").utf8).write(to: input)
        try Data().write(to: output)
        let reader = try FileHandle(forReadingFrom: input)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["replay"]
        p.standardInput = reader
        p.standardOutput = writer
        try p.run()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0)
        let result = try String(contentsOf: output, encoding: .utf8).split(separator: "\n").map(String.init)
        try #require(result.count == traces.count)
        return result
    }
}

private struct SystemFixture {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("serein-recovery-\(UUID())")
    let key = SignalCrypto.randomBytes(32)
    let account = Account(aci: UUID().uuidString.lowercased(), pni: nil, number: "+14155550100",
        deviceId: 2, password: "fixture", deviceName: "system", aciIdentity: .generate(), pniIdentity: nil,
        aciRegistrationId: 1, pniRegistrationId: nil, profileKey: nil, masterKey: nil,
        accountEntropyPool: nil, readReceipts: false)
    var url: URL { dir.appendingPathComponent("db.sqlite") }

    func seed() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try SignalDatabase(url: url, key: key)
        defer { try? db.pool.close() }
        try db.pool.write { db in
            try account.save(db)
            let chat = try MessageStore.privateConversation(db, serviceId: "peer")
            let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "payload",
                sentAt: 100, source: "peer", sourceDevice: 1, serverGuid: nil, serverTimestamp: nil,
                unidentified: false, extra: ["isViewOnce": true]))
            try ConversationState.setMessageTimer(db, messageId: id, seconds: 2, startedAt: 1000)
            var a = MessageAttachment(contentType: "image/png", size: 5)
            a.path = "file"
            a.localKey = "local"
            try MessageAttachments.upsert(db, .init(messageId: id, type: .attachment, order: 0),
                conversationId: chat, sentAt: 100, receivedAt: 100, messageType: "incoming", a)
        }
    }

    static func consume(_ db: Database) throws -> Bool {
        guard let t = try MessageModifiers.target(db, author: "peer", sentAt: 100) else { return false }
        return try MessageModifiers.eraseViewOnce(db, t)
    }

    // Only called inside a Swift Testing exit-test child. Leave the database open
    // and bypass normal cleanup, including pool shutdown and WAL checkpointing.
    static func interrupt(_ url: URL, _ key: Data, _ committed: Bool) throws {
        let database = try SignalDatabase(url: url, key: key)
        try database.pool.write { db in
            guard try consume(db) else { throw Failure.unexpectedState }
            if !committed { _exit(73) }
        }
        withExtendedLifetime(database) { _exit(74) }
    }

    enum Failure: Error { case rollback, unexpectedState }

    func observation(now: Int64 = 1000) throws -> String {
        let db = try SignalDatabase(url: url, key: key)
        defer { try? db.pool.close() }
        return try db.pool.read { db in
            let loaded = try Account.load(db)
            let linked = loaded != nil
            let row = try Row.fetchOne(db, sql: "SELECT id, body, json, readStatus, seenStatus FROM messages WHERE sent_at = 100")
            let files = try String.fetchAll(db, sql: "SELECT messageId FROM message_attachments")
            var phase = "gone", permitted = false
            if let row {
                let id: String = row["id"]
                let json = try MessageStore.jsonObject(row["json"])
                let erased = json["isErased"] as? Bool == true
                phase = erased ? "spent" : "ready"
                let body: String? = row["body"]
                #expect(body == (erased ? nil : "payload"))
                #expect(json["isViewOnce"] as? Bool == true)
                #expect(files == (erased ? [] : [id]))
                #expect(((row["readStatus"] as Int?) == ReadStatus.viewed.rawValue) == erased)
                #expect(((row["seenStatus"] as Int?) == SeenStatus.seen.rawValue) == erased)
                permitted = try MediaAvailability.permits(db, path: "file", messageId: id, now: now)
            } else { #expect(files.isEmpty) }
            return phase + "." + [linked, !files.isEmpty, permitted].map { $0 ? "1" : "0" }.joined()
        }
    }

    func transaction(_ name: String) throws {
        let database = try SignalDatabase(url: url, key: key)
        defer { try? database.pool.close() }
        do {
            try database.pool.write { db in
                switch name {
                case "rollback.1":
                    guard try Self.consume(db) else { throw Failure.unexpectedState }
                    throw Failure.rollback
                case "commit.1", "commit.2":
                    guard try Self.consume(db) else { throw Failure.unexpectedState }
                case "sync":
                    let ctx = ModifierContext(sender: account.aci, timestamp: 200, serverTimestamp: 0,
                        conversationId: "", source: .sync)
                    try MessageModifiers.apply(db, PendingModifier(kind: .viewOnceOpen, targetAuthor: "peer",
                        targetSentAt: 100, context: ctx, payload: Data(), storedAt: 200), ourAci: account.aci)
                case "unlink": try Unlinking.removeAllConfiguration(db)
                case "relink.1":
                    try Unlinking.prepareRelink(db)
                    var replacement = account
                    replacement.password = "replacement"
                    try replacement.save(db)
                case "delete":
                    if let t = try MessageModifiers.target(db, author: "peer", sentAt: 100) {
                        try DeleteForMe.deleteMessage(db, t.id)
                    }
                default: throw Failure.unexpectedState
                }
            }
        } catch Failure.rollback {}
    }
}

@Suite(.serialized, .enabled(if: SystemOracle.available, "build the oracle: Tools/verify-system.sh"))
struct SystemStoreConformanceTests {
    @Test func durableHandoffs() throws {
        let traces = [
            "begin decode.1 rollback.1 restart begin decode.2 commit.2 show.2 close",
            "begin decode.1 commit.1 restart begin",
            "begin decode.1 sync restart",
            "begin decode.1 unlink relink.1 begin decode.2 commit.2",
            "begin decode.1 commit.1 unlink relink.1 restart",
            "begin fail.1 begin decode.2 commit.2",
            "begin decode.1 advance.1999 advance.1 restart delete",
            "begin decode.1 delete restart",
        ]
        let expected = try SystemOracle.replay(traces)
        for (i, line) in traces.enumerated() {
            let f = SystemFixture()
            defer { try? FileManager.default.removeItem(at: f.dir) }
            try f.seed()
            var now: Int64 = 1000
            var states: [String] = []
            for event in line.split(separator: " ").map(String.init) {
                switch event {
                case "begin", "restart", "close", "decode.1", "decode.2", "fail.1", "show.2": break
                case "advance.1999": now += 1999
                case "advance.1": now += 1
                default: try f.transaction(event)
                }
                states.append(try f.observation(now: now))
            }
            #expect(states.joined(separator: " ") == expected[i], "disagree \(line)")
        }
    }

    @Test func abruptRecovery() async throws {
        let traces = ["begin decode.1 before.1 restart", "begin decode.1 after.1 restart"]
        let expected = try SystemOracle.replay(traces)
        for (index, committed) in [false, true].enumerated() {
            let f = SystemFixture()
            defer { try? FileManager.default.removeItem(at: f.dir) }
            try f.seed()
            let url = f.url, key = f.key
            let before = try f.observation()
            await #expect(processExitsWith: .exitCode(committed ? 74 : 73)) { [url = url as URL, key = key as Data, committed = committed as Bool] in
                try SystemFixture.interrupt(url, key, committed)
            }
            let after = try f.observation()
            let restart = try f.observation()
            #expect([before, before, after, restart].joined(separator: " ") == expected[index])
        }
    }
}
