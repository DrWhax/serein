// Verification/System. This suite compares the durable projection. The app
// tests the main-actor presentation path separately in SystemViewerTests.
import Foundation
import GRDB
import LibSignalClient
import Testing
@testable import SignalCore

enum SystemOracle {
    static let path = ProcessInfo.processInfo.environment["SEREIN_SYSTEM_ORACLE"] ??
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Verification/System/.lake/build/bin/oracle").standardized.path
    static var available: Bool { FileManager.default.isExecutableFile(atPath: path) }

    static func replay(_ traces: [String], mode: String = "replay") throws -> [String] {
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
        p.arguments = [mode]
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
            let peer = UUID().uuidString.lowercased()
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "payload",
                sentAt: 100, source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil,
                unidentified: false, extra: ["isViewOnce": true]))
            try ConversationState.setMessageTimer(db, messageId: id, seconds: 2, startedAt: 1000)
            var a = MessageAttachment(contentType: "image/png", size: 5)
            a.path = "file"
            a.localKey = "local"
            try MessageAttachments.upsert(db, .init(messageId: id, type: .attachment, order: 0),
                conversationId: chat, sentAt: 100, receivedAt: 100, messageType: "incoming", a)
            try MessageAttachments.updateMessageFlags(db, messageId: id)
        }
    }

    static func prepared(_ database: SignalDatabase) throws -> (Messenger, TimelineMessage) {
        let (account, message) = try database.pool.read { db -> (Account, TimelineMessage) in
            guard let account = try Account.load(db),
                  let id = try String.fetchOne(db, sql: "SELECT id FROM messages WHERE sent_at = 100"),
                  let message = try ConversationQueries.messages(db, ids: [id]).first else { throw Failure.unexpectedState }
            return (account, message)
        }
        let socket = SocketManager(net: Net(env: .staging, userAgent: "SignalSafe-Tests", buildVariant: .production))
        return (Messenger(account: account, database: database, socket: socket, trustRoots: [],
            jobs: JobQueue(database: database)), message)
    }

    // Only called inside a Swift Testing exit-test child. Leave the database open
    // and bypass normal cleanup, including pool shutdown and WAL checkpointing.
    static func interrupt(_ url: URL, _ key: Data, _ committed: Bool) throws {
        let database = try SignalDatabase(url: url, key: key)
        let (messenger, message) = try prepared(database)
        try database.pool.write { db in
            guard try messenger.claimViewOnce(db, id: message.id, matching: message, now: 1000) != nil
                else { throw Failure.unexpectedState }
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
        let claim = name.hasPrefix("commit.") || name == "rollback.1" ? try Self.prepared(database) : nil
        do {
            try database.pool.write { db in
                switch name {
                case "rollback.1", "commit.1", "commit.2":
                    guard let (messenger, message) = claim,
                          try messenger.claimViewOnce(db, id: message.id, matching: message, now: 1000) != nil
                        else { throw Failure.unexpectedState }
                    if name == "rollback.1" { throw Failure.rollback }
                case "sync":
                    let peer = try #require(try String.fetchOne(db, sql: "SELECT sourceServiceId FROM messages WHERE sent_at = 100"))
                    let ctx = ModifierContext(sender: account.aci, timestamp: 200, serverTimestamp: 0,
                        conversationId: "", source: .sync)
                    try MessageModifiers.apply(db, PendingModifier(kind: .viewOnceOpen, targetAuthor: peer,
                        targetSentAt: 100, context: ctx, payload: Data(), storedAt: 200), ourAci: account.aci)
                case "unlink": try Unlinking.removeAllConfiguration(db)
                case "relink.1":
                    try Unlinking.prepareRelink(db)
                    var replacement = account
                    replacement.password = "replacement"
                    try replacement.save(db)
                case "delete":
                    if let id = try String.fetchOne(db, sql: "SELECT id FROM messages WHERE sent_at = 100") {
                        try DeleteForMe.deleteMessage(db, id)
                    }
                default: throw Failure.unexpectedState
                }
            }
        } catch Failure.rollback {}
    }
}

/// Independent of the oracle executable. These exercise the same Swift writer and
/// presentation check that the app uses, including the mock-server sync path.
@Suite(.serialized) struct ViewOnceGrantTests {
    @Test(.enabled(if: SystemOracle.available)) func clockAgainstLean() throws {
        var input: [String] = [], expected: [String] = []
        let boundaries: [Int64] = [0, 1, 999, 1000, 2999, 3000, 3001, 86400000, .max - 1, .max]
        for previous in boundaries {
            for elapsed in boundaries {
                for wall in boundaries {
                    input.append("\(previous) \(elapsed) \(wall)")
                    expected.append(String(MediaClock.sample(previous: previous, elapsed: elapsed, wall: wall)))
                }
            }
        }
        #expect(try SystemOracle.replay(input, mode: "clock") == expected)
    }

    @Test func sleepRollbackAndRestart() throws {
        let f = SystemFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        try f.seed()
        let first = try SignalDatabase(url: f.url, key: f.key)
        let start = ContinuousClock.now
        let (_, message) = try SystemFixture.prepared(first)
        try first.pool.write { db in
            let clock = first.mediaClock
            #expect(try clock.checkpoint(db, wall: 1000, instant: start) == 1000)
            let before = try clock.checkpoint(db, wall: 500, instant: start + .milliseconds(1999))
            #expect(try MediaAvailability.permits(db, path: "file", messageId: message.id, now: before))
            let due = try clock.checkpoint(db, wall: 100, instant: start + .seconds(2))
            #expect(due == 3000)
            #expect(try !MediaAvailability.permits(db, path: "file", messageId: message.id, now: due))
        }
        try first.pool.close()
        let second = try SignalDatabase(url: f.url, key: f.key)
        defer { try? second.pool.close() }
        let (messenger, _) = try SystemFixture.prepared(second)
        try second.pool.write { db in
            let after = try second.mediaClock.checkpoint(db, wall: 2)
            #expect(after >= 3000)
            #expect(try MediaAvailability.fetch(db, now: after).paths.isEmpty)
            #expect(try messenger.claimViewOnce(db, id: message.id, matching: message, now: after) == nil)
            try Unlinking.removeAllConfiguration(db)
            #expect(try MediaClock().now(db, wall: 1) >= 3000)
        }
    }

    private enum Change: CaseIterable {
        case noChange, replacedPath, replacedKey, linkedOpen, expired, deleted, unlinked, accountKey, device, lostViewOnce

        static func removeViewOnceFlag(_ db: Database, id: String) throws {
            try db.execute(sql: "UPDATE messages SET json = json_remove(json, '$.isViewOnce') WHERE id = ?", arguments: [id])
        }
    }

    @Test func claimUsesCurrentRow() throws {
        for change in Change.allCases {
            let f = SystemFixture()
            defer { try? FileManager.default.removeItem(at: f.dir) }
            try f.seed()
            let database = try SignalDatabase(url: f.url, key: f.key)
            defer { try? database.pool.close() }
            let (messenger, message) = try SystemFixture.prepared(database)
            let item = try #require(message.attachments.first)
            try database.pool.write { db in
                switch change {
                case .noChange, .expired: break
                case .lostViewOnce: try Change.removeViewOnceFlag(db, id: message.id)
                case .replacedPath, .replacedKey:
                    var other = item.attachment
                    if change == .replacedPath { other.path = "new-file" } else { other.localKey = "new-key" }
                    try MessageAttachments.upsert(db, item.location, conversationId: message.conversationId,
                        sentAt: message.sentAt, receivedAt: message.receivedAt, messageType: "incoming", other)
                case .linkedOpen:
                    let author = try #require(message.author)
                    let t = try #require(try MessageModifiers.target(db, author: author, sentAt: 100))
                    try #require(try MessageModifiers.eraseViewOnce(db, t))
                case .deleted: try DeleteForMe.deleteMessage(db, message.id)
                case .unlinked: try Unlinking.removeAllConfiguration(db)
                case .accountKey, .device:
                    var next = f.account
                    if change == .accountKey { next.aciIdentity = .generate() } else { next.deviceId = 3 }
                    try next.save(db)
                }
            }
            let grant = try database.pool.write { db in
                try messenger.claimViewOnce(db, id: message.id, matching: message, now: change == .expired ? 3000 : 2999)
            }
            #expect((grant != nil) == (change == .noChange), "claim \(change)")
            let remains = try database.pool.read { db in try MessageAttachments.fetch(db, item.location) != nil }
            #expect(remains == ![Change.noChange, .linkedOpen, .deleted].contains(change))
        }
    }

    @Test func finalReadAndSingleUse() throws {
        for change in [Change.noChange, .expired, .deleted, .unlinked, .accountKey, .device, .lostViewOnce] {
            let f = SystemFixture()
            defer { try? FileManager.default.removeItem(at: f.dir) }
            try f.seed()
            let database = try SignalDatabase(url: f.url, key: f.key)
            defer { try? database.pool.close() }
            let (messenger, message) = try SystemFixture.prepared(database)
            let (other, _) = try SystemFixture.prepared(database)
            let grant = try database.pool.write { db in
                try ConversationState.setMessageTimer(db, messageId: message.id, seconds: 60, startedAt: MessageStore.now())
                return try #require(try messenger.claimViewOnce(db, id: message.id, matching: message, now: MessageStore.now()))
            }
            try database.pool.write { db in
                switch change {
                case .expired: try ConversationState.setMessageTimer(db, messageId: message.id, seconds: 1, startedAt: 1000)
                case .lostViewOnce: try Change.removeViewOnceFlag(db, id: message.id)
                case .deleted: try DeleteForMe.deleteMessage(db, message.id)
                case .unlinked: try Unlinking.removeAllConfiguration(db)
                case .accountKey, .device:
                    var next = f.account
                    if change == .device { next.deviceId = 3 } else { next.aciIdentity = .generate() }
                    try next.save(db)
                default: break
                }
            }
            #expect(try !other.takeViewOncePresentation(grant, messageId: message.id))
            #expect(try !messenger.takeViewOncePresentation(grant, messageId: "another"))
            let visible = try messenger.takeViewOncePresentation(grant, messageId: message.id)
            #expect(visible == (change == .noChange), "presentation \(change)")
            #expect(try !messenger.takeViewOncePresentation(grant, messageId: message.id))
        }
    }

    @Test func concurrentPublicOpens() async throws {
        try await LinkedClient.with { c in
            let time = try await c.send(["body": "open", "isViewOnce": true])
            let id = try await c.messageId(sentAt: time)
            let message = try await c.database.pool.write { db in
                let before = try #require(try ConversationQueries.messages(db, ids: [id]).first)
                var a = MessageAttachment(contentType: "image/png", size: 5)
                a.path = "file"
                a.localKey = "local"
                try MessageAttachments.upsert(db, .init(messageId: id, type: .attachment, order: 0),
                    conversationId: before.conversationId, sentAt: before.sentAt, receivedAt: before.receivedAt,
                    messageType: "incoming", a)
                try MessageAttachments.updateMessageFlags(db, messageId: id)
                return try #require(try ConversationQueries.messages(db, ids: [id]).first)
            }
            let messenger = c.messenger
            let grants = try await withThrowingTaskGroup(of: Messenger.ViewOnceGrant?.self) { group in
                for _ in 0..<8 { group.addTask { try await messenger.openViewOnce(message) } }
                var grants: [Messenger.ViewOnceGrant] = []
                for try await grant in group { if let grant { grants.append(grant) } }
                return grants
            }
            try #require(grants.count == 1)
            #expect(try messenger.takeViewOncePresentation(grants[0], messageId: id))
            #expect(try !messenger.takeViewOncePresentation(grants[0], messageId: id))
            #expect(try await !messenger.openViewOnce(id))
            _ = try await c.server.json("waitForSyncMessage", ["kind": "viewOnceOpen"])
        }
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

    // Terminate a child while its SQLCipher pool is open. The file unlink
    // survives even when the surrounding queue transaction is rolled back.
    private static func stopSweep(_ url: URL, _ key: Data, _ cut: Int) throws {
        let database = try SignalDatabase(url: url, key: key)
        let files = try AttachmentStore(root: url.deletingLastPathComponent().appendingPathComponent("files"))
        try database.pool.write { db in
            try db.execute(sql: "DELETE FROM message_attachments")
            if cut == 0 { _exit(80) }
        }
        if cut == 1 { _exit(81) }
        try database.pool.write { db in
            guard try files.deletePendingFiles(db) == 1 else { throw SystemFixture.Failure.unexpectedState }
            if cut == 2 { _exit(82) }
        }
        withExtendedLifetime(database) { _exit(83) }
    }

    @Test func interruptedSweep() async throws {
        let oracle = try SystemOracle.replay((0..<4).map { "5 \($0)" }, mode: "dispatch")
        for cut in 0..<4 {
            let f = SystemFixture()
            defer { try? FileManager.default.removeItem(at: f.dir) }
            try f.seed()
            let url = f.url, key = f.key
            let files = try AttachmentStore(root: f.dir.appendingPathComponent("files"))
            let path = try files.write(Data([7,8,9]))
            let initial = try SignalDatabase(url: url, key: key)
            try await initial.pool.write { db in
                try db.execute(sql: "UPDATE message_attachments SET path = ?", arguments: [path])
            }
            try initial.pool.close()
            await #expect(processExitsWith: .exitCode(CInt(80 + cut))) { [url = url as URL, key = key as Data, cut = cut as Int] in
                try SystemStoreConformanceTests.stopSweep(url, key, cut)
            }
            var observations = [String]()
            for round in 0..<3 {
                let db = try SignalDatabase(url: url, key: key)
                defer { try? db.pool.close() }
                let state = try await db.pool.write { db in
                    if round > 0 { try files.deletePendingFiles(db) }
                    let owner = try AttachmentStore.isReferenced(db, path)
                    let queued = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM serein_pendingFileDeletes WHERE path=?", arguments: [path]) == 1
                    let present = try FileManager.default.fileExists(atPath: files.url(path).path)
                    if present { try #require(try files.read(path) == Data([7,8,9])) }
                    return "\(owner) \(queued) \(present)"
                }
                observations.append(state)
            }
            #expect(observations.joined(separator: "/") == oracle[cut])
        }
    }

    @Test func concurrentFileTransfer() async throws {
        let f = SystemFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        try f.seed()
        let files = try AttachmentStore(root: f.dir.appendingPathComponent("files"))
        let store = try SignalDatabase(url: f.url, key: f.key)
        defer { try? store.pool.close() }
        for i in 0..<32 {
            let bytes = Data([UInt8(i)])
            let path = try files.write(bytes)
            try await store.pool.write { db in
                try db.execute(sql: """
                    INSERT INTO attachment_downloads(messageId,attachmentType,attachmentSignature,receivedAt,
                        sentAt,contentType,size,attachmentJson,active,attempts)
                    SELECT id,'attachment','sig',100,100,'image/png',1,json_object('path',?),1,0 FROM messages
                    """, arguments: [path])
                try db.execute(sql: "INSERT INTO serein_pendingFileDeletes(path) VALUES (?)", arguments: [path])
            }
            // Race two independent writers. Either ordering must preserve the
            // continuously referenced blob and the queue must be drained.
            async let sweeping = store.pool.write { db in
                try files.deletePendingFiles(db)
            }
            async let publishing: Void = store.pool.write { db in
                try db.execute(sql: "UPDATE message_attachments SET path=?", arguments: [path])
                try db.execute(sql: "DELETE FROM attachment_downloads")
            }
            let (removed, _) = try await (sweeping, publishing)
            #expect(removed == 0)
            #expect(try files.read(path) == bytes)
            let pending = try await store.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM serein_pendingFileDeletes") }
            #expect(pending == 0)
        }
        let orphans = try await store.pool.write { try files.deleteOrphans($0) }
        #expect(orphans == 31)
    }

    @Test func sharedPathOwnership() throws {
        let oracle = try SystemOracle.replay((0..<256).map { "4 \($0)" }, mode: "dispatch")
        let f = SystemFixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        try f.seed()
        let files = try AttachmentStore(root: f.dir.appendingPathComponent("files"))
        let store = try SignalDatabase(url: f.url, key: f.key)
        defer { try? store.pool.close() }
        try store.pool.write { db in
            let id = try #require(try String.fetchOne(db, sql: "SELECT id FROM messages"))
            try db.execute(sql: "INSERT INTO sticker_packs(id,key) VALUES ('p','k')")
            for mask in 0..<256 {
                try db.inSavepoint {
                    let bytes = Data([UInt8(mask)])
                    let path = try files.write(bytes)
                    func ref(_ i: Int) -> String? { mask & (1 << i) == 0 ? nil : path }
                    try db.execute(sql: "INSERT INTO serein_pendingFileDeletes(path) VALUES (?)", arguments: [path])
                    try db.execute(sql: """
                        UPDATE message_attachments SET path=?, thumbnailPath=?, screenshotPath=?, downloadPath=?
                        """, arguments: [ref(0), ref(1), ref(2), ref(3)])
                    try db.execute(sql: "INSERT INTO stickers(id,packId,path) VALUES (1,'p',?)", arguments: [ref(4)])
                    try db.execute(sql: """
                        UPDATE conversations SET json=json_set(json,'$.avatar.path',?,'$.profileAvatar.path',?)
                        """, arguments: [ref(5),ref(6)])
                    try db.execute(sql: """
                        INSERT INTO attachment_downloads(messageId,attachmentType,attachmentSignature,receivedAt,
                            sentAt,contentType,size,attachmentJson,active,attempts)
                        VALUES (?,'attachment','sig',100,100,'image/png',1,json_object('path',?),1,0)
                        """, arguments: [id,ref(7)])
                    let removed = try files.deletePendingFiles(db)
                    let owner = try AttachmentStore.isReferenced(db, path)
                    let queued = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM serein_pendingFileDeletes") != 0
                    let present = try FileManager.default.fileExists(atPath: files.url(path).path)
                    try #require("\(owner) \(queued) \(present)" == oracle[mask], "file mask \(mask)")
                    try #require(removed == (mask == 0 ? 1 : 0))
                    if present { try #require(try files.read(path) == bytes) }
                    return .rollback
                }
            }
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
