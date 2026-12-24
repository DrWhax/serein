import Foundation
import GRDB
import Testing
import LibSignalClient
@testable import SignalCore

@Suite struct AsyncBoundaryMigrationTests {
    private static func interruptRevocation(_ url: URL, _ key: Data, _ chat: String, _ me: String, _ durable: Bool) throws {
        let store = try SignalDatabase(url: url, key: key)
        try store.pool.write { db in
            try ConversationState.applyResponse(db, conversationId: chat, .blockAndDelete, ourAci: me)
            if !durable { _exit(86) }
        }
        withExtendedLifetime(store) { _exit(87) }
    }

    @Test func interruptedRevocation() async throws {
        for durable in [false, true] {
            let dir = try TemporaryFile(Data())
            defer { dir.remove() }
            let url = dir.url.deletingLastPathComponent().appendingPathComponent("revocation.sqlite")
            let key = SignalCrypto.randomBytes(32)
            let owner = LinkAndSyncUnitTests.account(), me = owner.aci
            let peer = UUID().uuidString.lowercased(), other = UUID().uuidString.lowercased()
            let store = try SignalDatabase(url: url, key: key)
            let chat = try await store.pool.write { db -> String in
                try owner.save(db)
                for contact in [peer, other] {
                    let id = try MessageStore.privateConversation(db, serviceId: contact)
                    try MessageStore.setProfileSharing(db, conversationId: id)
                    _ = try MessageStore.insert(db, .init(conversationId: id, type: "incoming", body: "before",
                        sentAt: 1, source: contact, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
                }
                return try MessageStore.privateConversation(db, serviceId: peer)
            }
            try store.pool.close()
            await #expect(processExitsWith: .exitCode(durable ? 87 : 86)) {
                [url = url as URL, key = key as Data, chat = chat as String, me = me as String, durable = durable as Bool] in
                try AsyncBoundaryMigrationTests.interruptRevocation(url, key, chat, me, durable)
            }
            for pass in 0...2 {
                let db = try SignalDatabase(url: url, key: key)
                if pass > 0 {
                    try await db.pool.write {
                        try ConversationState.applyResponse($0, conversationId: chat, .blockAndDelete, ourAci: me)
                    }
                }
                let revoked = durable || pass > 0
                try await db.pool.read { db in
                    #expect(try owner.ownsCurrentLink(db))
                    #expect(try BlockedList.contains(db, contact: peer) == revoked)
                    #expect(try MessageSender.mayShareProfile(db, peer: peer) == !revoked)
                    #expect(try MessageSender.mayShareProfile(db, peer: other))
                    let remaining = try String.fetchAll(db, sql: "SELECT conversationId FROM messages WHERE body = 'before'")
                    #expect(remaining.contains(chat) == !revoked)
                    #expect(remaining.count == (revoked ? 1 : 2))
                }
                try db.pool.close()
            }
        }
    }

    /// Snapshot complete protected rows at every production schema boundary.
    /// Guards include Note to Self credentials, both kinds of block and
    /// grants, expiry, erased content, a missing row and peer trust.
    @Test func migrationPrivacy() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let key = SignalCrypto.randomBytes(32)
        var queue = try Self.open(url, key)
        let migrator = SignalDatabase.migrator
        let versions = ["upstream-1870", "serein-send-log-authorization", Self.leaseMigration,
                        "serein-pending-file-deletes", "upstream-1890-hidden-sticker-packs",
                        "upstream-1910-profiles", "serein-unprocessed-retries", "serein-resource-accounting"]
        try migrator.migrate(queue, upTo: versions[0])
        let me = LinkAndSyncUnitTests.account()
        let peer = UUID().uuidString.lowercased()
        let group = try GroupKeys.generate()
        try queue.write { db in
            try me.save(db)
            try db.execute(sql: "INSERT INTO sendLogPayloads (timestamp,contentHint,proto,urgent) VALUES (100,0,?,1)",
                           arguments: [Data([1])])
            try db.execute(sql: "INSERT INTO sendLogRecipients (payloadId,recipientServiceId,deviceId) VALUES (?,?,1)",
                           arguments: [db.lastInsertedRowID,peer])
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            try MessageStore.setProfileSharing(db, conversationId: chat)
            try ProtocolStore.setIdentity(db, serviceId: peer, key: IdentityKeyPair.generate().identityKey.serialize(), verified: .verified)
            try BlockedList.serviceIds.set(db, UUID().uuidString.lowercased(), blocked: true, at: 11)
            try BlockedList.groups.set(db, group.groupIdBase64, blocked: true, at: 12)
            try MessageStore.updateConversationJSON(db, conversationId: chat) {
                $0["expireTimerVersion"] = 13
                $0["expireTimer"] = 30
            }
            for i in 1...3 {
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "input",
                    sentAt: UInt64(i), source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
                if i == 1 { try ConversationState.setMessageTimer(db, messageId: id, seconds: 30, startedAt: 1000) }
                if i == 2 { try MessageModifiers.erase(db, id) }
                if i == 3 { try DeleteForMe.deleteMessage(db, id) }
            }
        }
        func snapshot(_ db: Database) throws -> [[Row]] {
            try ["items", "identityKeys", "conversations", "messages", "sendLogPayloads"].map { name in
                try Row.fetchAll(db, sql: "SELECT * FROM \(name) ORDER BY id")
            }
        }
        let initial = try queue.read(snapshot)
        for name in versions.dropFirst() {
            try migrator.migrate(queue, upTo: name)
            try queue.close()
            queue = try Self.open(url, key)
            try migrator.migrate(queue, upTo: name)
            try queue.read { db in
                let legacy = try #require(try SendLog.find(db, recipient: peer, deviceId: 1, timestamp: 100, now: 100))
                #expect(legacy.groupId == nil)
                let result = try SendLog.answer(db, requester: peer, deviceId: 1, timestamp: 100,
                                                answered: 0, ourAci: me.aci, now: 100)
                #expect(result == .nothing)
            }
            let after = try queue.read(snapshot)
            // Report the table number only. Rows contain generated credentials.
            for i in initial.indices {
                let same = initial[i] == after[i]
                try #require(same, "protected table \(i) changed during \(name)")
            }
        }
        try queue.close()
        let live = try SignalDatabase(url: url, key: key)
        defer { try? live.pool.close() }
        try live.pool.read { db throws in
            let installed = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
            #expect(installed == versions)
            let preserved = try snapshot(db) == initial
            #expect(preserved)
            #expect(try me.ownsCurrentLink(db))
            #expect(try ProtocolStore.verifiedStatus(db, serviceId: peer) == .verified)
            #expect(try BlockedList.groups.blockedAt(db, group.groupIdBase64).blocked)
            #expect(try MessageSender.mayShareProfile(db, peer: peer))
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM messages") == 2)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM messages WHERE isErased=1 AND body IS NULL") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT expiresAt FROM messages WHERE sent_at=1") == 31000)
        }
    }

    // Build independent historical databases. Every seed starts at its own
    // schema boundary, then goes straight through the shipping open path.
    @Test func historicalGroupJobs() throws {
        struct Fixture {
            let peer, contact, group, message, job: String
            let keys: GroupKeys
        }
        let versions = SignalDatabase.migrator.migrations
        try #require(versions.count == 8)
        let expected = try SystemOracle.replay((0..<128).map { "migration \($0)" }, mode:"sessionPolicy")
        for (offset,version) in versions.enumerated() {
            let dir = try TemporaryFile(Data())
            defer { dir.remove() }
            let url = dir.url.deletingLastPathComponent().appendingPathComponent("upgrade.sqlite")
            let key = SignalCrypto.randomBytes(32)
            let legacy = try Self.open(url,key)
            try SignalDatabase.migrator.migrate(legacy,upTo:version)
            let owner = LinkAndSyncUnitTests.account()
            let cases = try legacy.write { db in
                try owner.save(db)
                return try (0..<16).map { n -> Fixture in
                    let peer = UUID().uuidString.lowercased()
                    let contact = try MessageStore.privateConversation(db,serviceId:peer)
                    try MessageStore.updateConversationJSON(db,conversationId:contact) { $0["profileSharing"] = n&2 != 0 }
                    try ConversationState.setBlocked(db,serviceId:peer,groupId:nil,n&4 != 0)
                    let keys = try GroupKeys.generate()
                    let group = try GroupStore.conversation(db, keys:keys).conversationId
                    var state = GroupV2State()
                    state.revision = 17
                    state.membersV2 = [.init(aci:owner.aci,role:GroupRole.administrator,joinedAtVersion:0)]
                    if n&8 != 0 { state.membersV2.append(.init(aci:peer,role:GroupRole.default,joinedAtVersion:7)) }
                    try GroupStore.save(db,conversationId:group,state:state,ourAci:owner.aci)
                    let id = try MessageStore.insert(db,.init(conversationId:group,type:"outgoing",body:"seed",
                        sentAt:UInt64(100+n),source:owner.aci,sourceDevice:owner.deviceId,serverGuid:nil,
                        serverTimestamp:nil,unidentified:false,extra:["sendStateByConversationId":[contact:["status":"Pending"]]]))
                    let job = try JobQueue.insert(db,queueType:ConversationJob.queueType,
                                                  payload:ConversationJob.normalMessage(conversationId:group,messageId:id))
                    try db.execute(sql: "UPDATE jobs SET data=json_set(data,'$.futureField',?) WHERE id=?",arguments:[n,job])
                    if n&1 != 0 { try MessageModifiers.erase(db,id) { $0["deletedForEveryone"] = true } }
                    return Fixture(peer:peer,contact:contact,group:group,message:id,job:job,keys:keys)
                }
            }
            func snapshot(_ db: Database) throws -> [[Row]] {
                try ["items","conversations","messages"].map { name in
                    try Row.fetchAll(db,sql:"SELECT * FROM \(name) ORDER BY id")
                }
            }
            let before = try legacy.read(snapshot)
            let jobs = try legacy.read { try Row.fetchAll($0,sql:"SELECT * FROM jobs ORDER BY id") }
            try legacy.close()
            var migrated: [Row]?
            for pass in 0...1 {
                let live = try SignalDatabase(url:url,key:key)
                defer { try? live.pool.close() }
                try live.pool.write { db in
                    let unchanged = try snapshot(db) == before
                    try #require(unchanged, "protected rows at \(version)")
                    let installed = try SignalDatabase.migrator.appliedMigrations(db)
                    try #require(installed == versions)
                    let sameJobs = try Row.fetchAll(db,sql:"SELECT * FROM jobs ORDER BY id") == (migrated ?? jobs)
                    try #require(sameJobs, "pending jobs at \(version)")
                    var other = owner
                    other.deviceId += 1
                    #expect(try ConversationJob.migrateDelivery(db,account:other) == 0)
                    #expect(try ConversationJob.migrateDelivery(db,account:owner) == (pass == 0 ? 8 : 0))
                    #expect(try ConversationJob.migrateDelivery(db,account:owner) == 0)
                    for (n,f) in cases.enumerated() {
                        let group = try #require(try GroupStore.load(db,conversationId:f.group)?.state)
                        #expect(group.revision == 17 && group.isAdmin(owner.aci))
                        let sharing = try MessageSender.mayShareProfile(db,peer:f.peer)
                        let member = group.isMember(f.peer)
                        let raw = try #require(try String.fetchOne(db,sql:"SELECT data FROM jobs WHERE id=?",arguments:[f.job]))
                        let job = try JSONDecoder().decode(ConversationJob.self,from:Data(raw.utf8))
                        #expect(job.messageId == f.message && job.conversationId == f.group)
                        #expect(try MessageStore.jsonObject(raw)["futureField"] as? Int == n)
                        let deleted = try Bool.fetchOne(db,sql:"""
                            SELECT isErased=1 AND body IS NULL AND json_extract(json,'$.deletedForEveryone')=1
                            FROM messages WHERE id=?
                            """,arguments:[f.message]) == true
                        let targets = try job.delivery?.targets(db,owner:.init(owner),chat:f.group,groupId:f.keys.groupId) ?? []
                        let result = "\(installed.count) \(deleted) \(sharing) \(member) \(job.delivery != nil) \(targets.contains(f.peer))"
                        try #require(result == expected[offset*16+n], "upgrade \(version) seed \(n)")
                        if let plan = job.delivery {
                            #expect(plan.recipients[f.contact] == f.peer)
                            try db.inSavepoint {
                                try db.execute(sql:"UPDATE conversations SET serviceId=? WHERE id=?",
                                               arguments:[UUID().uuidString.lowercased(),f.contact])
                                #expect(try plan.targets(db,owner:.init(owner),chat:f.group,groupId:f.keys.groupId).isEmpty)
                                return .rollback
                            }
                        }
                    }
                    migrated = try Row.fetchAll(db,sql:"SELECT * FROM jobs ORDER BY id")
                }
            }
        }
    }

    private static let leaseMigration = "serein-attachment-download-leases"

    private static func open(_ url: URL, _ key: Data) throws -> DatabaseQueue {
        var config = Configuration()
        config.prepareDatabase { db in
            try db.usePassphrase("x'\(key.hex)'")
            try db.execute(sql: "PRAGMA synchronous = FULL")
        }
        return try DatabaseQueue(path: url.path, configuration: config)
    }

    private static func seed(_ url: URL, _ key: Data) throws {
        let queue = try open(url, key)
        try SignalDatabase.migrator.migrate(queue, upTo: "serein-send-log-authorization")
        try queue.write { db in
            let chat = try MessageStore.privateConversation(db, serviceId: "peer")
            for n in 1...3 {
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "before",
                    sentAt: UInt64(n), source: "peer", sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
                var attachment = MessageAttachment(contentType: "application/pdf", size: n)
                attachment.pending = true
                let json = String(decoding: try JSONEncoder().encode(attachment), as: UTF8.self)
                try db.execute(sql: """
                    INSERT INTO attachment_downloads
                    (messageId, attachmentType, attachmentSignature, receivedAt, sentAt, contentType, size, attachmentJson, active, attempts)
                    VALUES (?, 'attachment', '.', ?, ?, 'application/pdf', ?, ?, 1, 2)
                    """, arguments: [id, n, n, n, json])
            }
        }
        try queue.close()
    }

    private static func interrupt(_ url: URL, _ key: Data, committed: Bool) throws {
        let queue = try open(url, key)
        if !committed {
            // Same connection as the real GRDB migrator. Exit on the second
            // updated row, after ALTER TABLE and a partial lease backfill.
            try queue.write { db in
                db.add(function: DatabaseFunction("exitDuringBackfill", argumentCount: 0) { _ -> Int in
                    _exit(80)
                })
                try db.execute(sql: """
                    CREATE TEMP TABLE touched(n INTEGER);
                    CREATE TEMP TRIGGER stop_backfill AFTER UPDATE ON attachment_downloads BEGIN
                        INSERT INTO touched VALUES(1);
                        SELECT exitDuringBackfill() WHERE (SELECT count(*) FROM touched) = 2;
                    END;
                    """)
            }
        }
        try SignalDatabase.migrator.migrate(queue, upTo: leaseMigration)
        withExtendedLifetime(queue) { _exit(committed ? 81 : 82) }
    }

    private static func inspect(_ url: URL, _ key: Data, committed: Bool) throws -> [String] {
        let queue = try open(url, key)
        defer { try? queue.close() }
        return try queue.read { db throws -> [String] in
            let recorded = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM grdb_migrations WHERE identifier = ?)",
                                             arguments: [leaseMigration])
            let present = try db.columns(in: "attachment_downloads").contains { $0.name == "leaseId" }
            try #require(recorded == committed && present == committed)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM messages WHERE body = 'before'") == 3)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM attachment_downloads WHERE attempts = 2") == 3)
            guard committed else { return [] }
            let leases = try String.fetchAll(db, sql: "SELECT leaseId FROM attachment_downloads ORDER BY sentAt")
            #expect(Set(leases).count == 3 && leases.allSatisfy { $0.count == 32 })
            return leases
        }
    }

    @Test func interruptedLeaseMigration() async throws {
        for committed in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("db.sqlite"), key = SignalCrypto.randomBytes(32)
            try Self.seed(url, key)
            await #expect(processExitsWith: .exitCode(committed ? 81 : 80)) { [url = url as URL, key = key as Data, committed = committed as Bool] in
                try AsyncBoundaryMigrationTests.interrupt(url, key, committed: committed)
            }
            let before = try Self.inspect(url, key, committed: committed)
            let database = try SignalDatabase(url: url, key: key)
            try await database.pool.write { db in
                try AttachmentDownloads.resetActive(db)
                let jobs = try AttachmentDownloads.next(db, limit: 3, prioritize: [], now: 10)
                #expect(jobs.count == 3 && jobs.allSatisfy { $0.attempts == 2 })
            }
            try database.pool.close()
            let after = try Self.inspect(url, key, committed: true)
            if committed { #expect(before == after) }
            let again = try SignalDatabase(url: url, key: key)
            try again.pool.close()
            #expect(try Self.inspect(url, key, committed: true) == after)
        }
    }

    @Test func existingHistorySurvivesAndOldJobsReceiveStableLeases() throws {
        let queue = try DatabaseQueue()
        try SignalDatabase.migrator.migrate(queue, upTo: "upstream-1870")
        let message = try queue.write { db in
            let conversation = try MessageStore.privateConversation(db, serviceId: "peer")
            let id = try MessageStore.insert(db, .init(conversationId: conversation, type: "incoming", body: "keep history", sentAt: 1,
                source: "peer", sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
            var a = MessageAttachment(contentType: "application/octet-stream", size: 3); a.pending = true
            let json = String(decoding: try JSONEncoder().encode(a), as: UTF8.self)
            try db.execute(sql: """
                INSERT INTO attachment_downloads
                  (messageId, attachmentType, attachmentSignature, receivedAt, sentAt, contentType, size, attachmentJson, active, attempts)
                VALUES (?, 'attachment', '.', 1, 1, 'application/octet-stream', 3, ?, 0, 0)
                """, arguments: [id, json])
            try db.execute(sql: "INSERT INTO sendLogPayloads (id, timestamp, contentHint, proto, urgent) VALUES (1, 1, 0, ?, 1)", arguments: [Data([1])])
            try db.execute(sql: "INSERT INTO sendLogRecipients (payloadId, recipientServiceId, deviceId) VALUES (1, 'peer', 1)")
            return id
        }
        try SignalDatabase.migrator.migrate(queue)
        let lease = try queue.read { db in
            #expect(try String.fetchOne(db, sql: "SELECT body FROM messages WHERE id = ?", arguments: [message]) == "keep history")
            #expect(try SendLog.answer(db, requester: "peer", deviceId: 1, timestamp: 1, answered: 0, ourAci: "me", now: 1) == .nothing)
            let job = try #require(try AttachmentDownloads.next(db, limit: 1, prioritize: [], now: 1).first)
            return try #require(job.leaseId)
        }
        #expect(!lease.isEmpty)
        try SignalDatabase.migrator.migrate(queue)
        try queue.write { db in
            #expect(try String.fetchOne(db, sql: "SELECT leaseId FROM attachment_downloads WHERE messageId = ?", arguments: [message]) == lease)
            let id = try SendLog.record(db, timestamp: 2, contentHint: 0, proto: Data([2]), urgent: false,
                recipient: "peer", devices: [1], messageIds: [], now: 2, groupId: Data([7]))
            try db.execute(sql: "DELETE FROM sendLogPayloads WHERE id = ?", arguments: [id])
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM serein_sendLogAuthorization WHERE payloadId = ?", arguments: [id]) == 0)
        }
    }
}
