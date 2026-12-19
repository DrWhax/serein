// Verification/Media/Media/Lifetime.lean. Run each writer in a separate transaction
// and compare the stored row and both media permission queries after every step.
import Foundation
import GRDB
import Testing
@testable import SignalCore

private struct LifetimeFixture: Sendable {
    let me = UUID().uuidString.lowercased()
    let author = UUID().uuidString.lowercased()
    let path = "shared-photo"
    let sent: UInt64 = 100
    let id: String
    let other: String

    init(_ db: Database, once: Bool, seconds: UInt32, shared: Bool) throws {
        let chat = try MessageStore.privateConversation(db, serviceId: author)
        let peer = author, file = path
        func insert(_ timestamp: UInt64, viewOnce: Bool, attach: Bool) throws -> String {
            let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "caption",
                sentAt: timestamp, source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil,
                unidentified: false, extra: ["isViewOnce": viewOnce]))
            if attach {
                var a = MessageAttachment(contentType: "image/jpeg", size: 3)
                a.path = file
                a.localKey = "local"
                try MessageAttachments.upsert(db, .init(messageId: id, type: .attachment, order: 0),
                    conversationId: chat, sentAt: Int64(timestamp), receivedAt: 1, messageType: "incoming", a)
            }
            return id
        }
        id = try insert(sent, viewOnce: once, attach: true)
        other = try insert(sent + 1, viewOnce: false, attach: shared)
        try ConversationState.setMessageTimer(db, messageId: id, seconds: seconds, startedAt: nil)
    }

    // Both paths look up the target inside the writer. Missing rows have no
    // pending modifier here, since this trace concerns a single stored occurrence.
    func consume(_ db: Database, linked: Bool) throws -> Bool {
        if linked {
            let context = ModifierContext(sender: me, timestamp: 500, serverTimestamp: 0, conversationId: "", source: .sync)
            let open = PendingModifier(kind: .viewOnceOpen, targetAuthor: author, targetSentAt: sent,
                                       context: context, payload: Data(), storedAt: 500)
            return try MessageModifiers.apply(db, open, ourAci: me, keepIfMissing: false) == id
        }
        guard let target = try MessageModifiers.target(db, author: author, sentAt: sent) else { return false }
        try #require(target.id == id)
        return try MessageModifiers.eraseViewOnce(db, target)
    }

    func observe(_ db: Database, now: Int64, won: Bool) throws -> String {
        let row = try Row.fetchOne(db, sql: """
            SELECT json, body, readStatus, seenStatus, expirationStartTimestamp, expiresAt
            FROM messages WHERE id = ?
            """, arguments: [id])
        var phase = "deleted", start = "-", expiry = "-"
        if let row {
            let json = try MessageStore.jsonObject(row["json"])
            if json["isErased"] as? Bool == true {
                phase = "consumed"
                #expect(json["isViewOnce"] as? Bool == true)
                #expect(json["body"] == nil && (row["body"] as String?) == nil)
                #expect((row["readStatus"] as Int) == ReadStatus.viewed.rawValue)
                #expect((row["seenStatus"] as Int) == SeenStatus.seen.rawValue)
                #expect(json["readStatus"] as? Int == ReadStatus.viewed.rawValue)
                #expect(json["seenStatus"] as? Int == SeenStatus.seen.rawValue)
            } else {
                phase = json["isViewOnce"] as? Bool == true ? "unopened" : "ordinary"
                #expect((row["body"] as String?) == "caption")
            }
            if let value = row["expirationStartTimestamp"] as Int64? { start = String(value) }
            // The schema uses Number.MAX_SAFE_INTEGER for a row without a deadline.
            if let value = row["expiresAt"] as Int64?, value != 9_007_199_254_740_991 { expiry = String(value) }
        }
        let references = try MessageAttachments.fetch(db, messageId: id)
        let mine = try MediaAvailability.permits(db, path: path, messageId: id, now: now)
        let theirs = try MediaAvailability.permits(db, path: path, messageId: other, now: now)
        let any = try MediaAvailability.permits(db, path: path, now: now)
        let fetched = try MediaAvailability.fetch(db, now: now)
        #expect(mine == (fetched.messagePaths[id]?.contains(path) == true))
        #expect(theirs == (fetched.messagePaths[other]?.contains(path) == true))
        #expect(any == fetched.paths.contains(path))
        let flags = [won, !references.isEmpty, mine, theirs, any].map { $0 ? "1" : "0" }.joined()
        return "\(phase):\(start):\(expiry):\(flags)"
    }
}

@Suite(.serialized) struct MediaLifetimeConformanceTests {
    private enum Event: Equatable {
        case read, local, sync, sweep, delete, restart
        case advance(Int64)

        var code: String {
            switch self {
            case .read: "read"
            case .local: "local"
            case .sync: "sync"
            case .sweep: "sweep"
            case .delete: "delete"
            case .restart: "restart"
            case .advance(let ms): "+\(ms)"
            }
        }
    }

    private func schedules(seconds: UInt32) -> [[Event]] {
        let span = max(1, Int64(seconds)) * 1000
        return [
            [.local, .local, .sync, .restart, .local],
            [.sync, .restart, .local, .sync],
            [.delete, .sync, .local, .sweep],
            [.advance(span), .sweep, .read, .advance(span), .sweep],
            [.read, .advance(span - 1), .read, .sweep, .advance(1), .sweep, .sweep],
            [.read, .advance(span), .restart, .sweep, .local],
            [.read, .advance(span + 1), .read, .sweep, .sync],
            [.read, .local, .restart, .advance(span), .sweep],
            [.read, .sync, .local, .advance(span - 1), .sweep, .advance(1), .sweep],
            [.read, .advance(span - 1), .restart, .read, .advance(1), .sweep],
            [.local, .read, .advance(span), .sweep, .restart, .sync],
            [.read, .advance(span), .delete, .restart, .sweep]
        ]
    }

    @Test(.enabled(if: MediaOracle.available, "build the oracle: Tools/verify-media.sh"))
    func storedLifetimes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lifetime-\(UUID()).sqlite")
        let key = SignalCrypto.randomBytes(32)
        var database = try SignalDatabase(url: url, key: key)
        defer {
            try? database.pool.close()
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        var cases: [String] = [], results: [String] = []
        for seconds: UInt32 in [0, 1, 2, 60] {
            for once in [false, true] {
                for shared in [false, true] {
                    for events in schedules(seconds: seconds) {
                        let fixture = try database.pool.write { db in
                            try db.execute(sql: "DELETE FROM message_attachments")
                            try db.execute(sql: "DELETE FROM messages")
                            return try LifetimeFixture(db, once: once, seconds: seconds, shared: shared)
                        }
                        var now: Int64 = 1000
                        var states = [try database.pool.read { try fixture.observe($0, now: now, won: false) }]
                        for event in events {
                            var won = false
                            switch event {
                            case .read:
                                try database.pool.write { try ConversationState.startTimers($0, messageIds: [fixture.id], at: now) }
                            case .advance(let delay): now += delay
                            case .local, .sync:
                                won = try database.pool.write { try fixture.consume($0, linked: event == .sync) }
                            case .sweep:
                                _ = try database.pool.write { try ConversationState.deleteExpired($0, now: now) }
                            case .delete:
                                try database.pool.write { try DeleteForMe.deleteMessage($0, fixture.id) }
                            case .restart:
                                try database.pool.close()
                                database = try SignalDatabase(url: url, key: key)
                            }
                            states.append(try database.pool.read { try fixture.observe($0, now: now, won: won) })
                        }
                        let initial = "\(once ? "once" : "ordinary") \(seconds) \(shared ? 1 : 0)"
                        cases.append("\(initial) | \(events.map(\.code).joined(separator: " "))")
                        results.append(states.joined(separator: " "))
                    }
                }
            }
        }
        let model = try MediaOracle.call("lifetime", cases)
        try #require(model.count == cases.count && cases.count == 192 && results.count == cases.count)
        let mismatches = cases.indices.filter { model[$0] != results[$0] }
        for i in mismatches.prefix(3) {
            Issue.record("disagree \(cases[i]): model \(model[i]) | Swift \(results[i])")
        }
        #expect(mismatches.isEmpty)
    }

    @Test func competingOpens() async throws {
        try await QueueRig.withDatabase { database in
            for _ in 0..<16 {
                let fixture = try await database.pool.write { db in
                    try db.execute(sql: "DELETE FROM message_attachments")
                    try db.execute(sql: "DELETE FROM messages")
                    return try LifetimeFixture(db, once: true, seconds: 0, shared: true)
                }
                let wins = try await withThrowingTaskGroup(of: Bool.self) { group in
                    for i in 0..<8 {
                        group.addTask {
                            try await database.pool.write { try fixture.consume($0, linked: i.isMultiple(of: 2)) }
                        }
                    }
                    var count = 0
                    for try await won in group where won { count += 1 }
                    return count
                }
                #expect(wins == 1)
                let stored = try await database.pool.read { try fixture.observe($0, now: 1000, won: false) }
                #expect(stored == "consumed:-:-:00011")
            }
        }
    }
}
