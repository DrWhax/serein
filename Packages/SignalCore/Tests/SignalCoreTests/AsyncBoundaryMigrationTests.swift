import Foundation
import GRDB
import Testing
@testable import SignalCore

@Suite struct AsyncBoundaryMigrationTests {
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
