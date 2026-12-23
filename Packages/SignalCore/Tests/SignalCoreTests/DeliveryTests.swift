import Foundation
import GRDB
import SignalProtos
import SwiftProtobuf
import Testing
@testable import SignalCore

@Suite(.enabled(if: SystemOracle.available, "build the System oracle"))
struct DeliveryTests {
    private func replay(_ lines: [String]) throws -> [String] {
        try SystemOracle.replay(lines, mode: "delivery")
    }

    @Test func deliveryRules() throws {
        var cases = [String](), observed = [String]()
        for n in 0..<8 {
            cases += ["retry \(n)", "publish \(n)"]
            observed.append(String(DeliveryRules.retry(planned: n&1 != 0, current: n&2 != 0, sent: n&4 != 0)))
            observed.append(String(DeliveryRules.publish(same: n&1 != 0, live: n&2 != 0, cancelled: n&4 != 0)))
        }
        func pointer(_ n: Int) -> Signalservice_AttachmentPointer {
            var p = Signalservice_AttachmentPointer()
            p.cdnKey = String(n)
            return p
        }
        for long in [0,3] {
            for files in [[Int](), [1], [1,2], [1,1,2]] {
                let stored = DeliveryRules.ordered(long == 0 ? nil : pointer(long), files.map(pointer))
                let full = (long == 0 ? [] : [long]) + files
                for wire in [full, Array(full.reversed()), Array(full.dropFirst()), files, full + [1]] {
                    cases.append((["files",String(long),String(files.count)] + (files + wire).map(String.init)).joined(separator: " "))
                    observed.append(String(DeliveryRules.matches(stored, wire.map(pointer))))
                }
            }
        }
        #expect(try replay(cases) == observed)
    }

    private struct Fixture: Decodable {
        struct Row: Decodable {
            let story: Bool
            let flags: Int
            let status: String
            let selected: Bool
            init(from decoder: Swift.Decoder) throws {
                var v = try decoder.unkeyedContainer()
                story = try v.decode(Int.self) == 1
                flags = try v.decode(Int.self)
                status = try v.decode(String.self)
                selected = try v.decode(Int.self) == 1
            }
        }
        let delivery: [Row]
    }

    @Test func deliveryDesktop() throws {
        let dir = URL(fileURLWithPath: SystemOracle.path).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: dir.appendingPathComponent("desktop-delivery.json"))
        let rows = try JSONDecoder().decode(Fixture.self, from: data).delivery
        try #require(rows.count == 896)
        var cases = [String](), observed = [String]()
        for row in rows {
            let n = row.flags
            let rank = row.status == "Skipped" ? 6 : try #require(SendStatus(rawValue: row.status)).rank
            cases.append("desktop \(row.story ? 1 : 0) \(n) \(rank)")
            // Desktop excludes duplicate distribution-list entries. Serein
            // merges those lists into one grant before selecting a recipient.
            let pending = DeliveryRules.retry(planned: n&1 != 0, current: row.story ? n&32 == 0 : n&2 != 0,
                                              sent: rank >= SendStatus.sent.rank)
            let allowed = Transitions.submitIdentity(sameKey: true, needsApproval: n&16 != 0, blocked: n&4 != 0)
            let selected = pending && allowed && n&8 == 0
            try #require(selected == row.selected, "Desktop \(row.status) flags \(n)")
            observed.append(String(selected))
        }
        #expect(try replay(cases) == observed)
    }

    @Test func deliveryRestart() async throws {
        let dir = try TemporaryFile(Data())
        defer { dir.remove() }
        let url = dir.url.deletingLastPathComponent().appendingPathComponent("jobs.sqlite")
        let key = SignalCrypto.randomBytes(32)
        let store = try SignalDatabase(url: url, key: key)
        let rig = try await GroupReservationTests.Rig(database: store)
        let me = rig.group.account, chat = rig.conversation, peers = rig.members
        let id = try await store.pool.write { db in
            try me.save(db)
            let cids = try peers.map { try MessageStore.privateConversation(db, serviceId: $0) }
            let id = try MessageStore.insert(db, .init(conversationId: chat, type: "outgoing", body: "original", sentAt: 101,
                source: me.aci, sourceDevice: me.deviceId, serverGuid: nil, serverTimestamp: nil, unidentified: false,
                extra: ["sendStateByConversationId": [cids[0]: ["status":"Pending"], cids[1]: ["status":"Pending"]]]))
            let job = try ConversationJob.queued(db, account: me, conversationId: chat, messageId: id)
            try JobQueue.insert(db, queueType: ConversationJob.queueType, payload: job)
            try MessageStore.updateJSON(db, messageId: id) {
                MessageStore.setSendStatus(&$0, conversationId: cids[0], .delivered)
                MessageStore.setSendStatus(&$0, conversationId: cids[2], .pending)
            }
            return id
        }
        try store.pool.close()
        let reopened = try SignalDatabase(url: url, key: key)
        defer { try? reopened.pool.close() }
        try await reopened.pool.write { db in
            let raw = try #require(try String.fetchOne(db, sql: "SELECT data FROM jobs WHERE queueType='conversation'"))
            let job = try JSONDecoder().decode(ConversationJob.self, from: Data(raw.utf8))
            let plan = try #require(job.delivery)
            let grant = DeliveryCheck.queued(plan, editFiles: nil)
            func check(_ peer: String) throws {
                try grant.validate(db, account: me, ids: [id], groupId: rig.keys.groupId, targets: [peer])
            }
            try check(peers[1])
            #expect(throws: JobError.self) { try check(peers[0]) }
            #expect(throws: JobError.self) { try check(peers[2]) }
            try db.inSavepoint {
                var replacement = me
                replacement.aciRegistrationId += 1
                try replacement.save(db)
                #expect(throws: JobError.self) { try check(peers[1]) }
                return .rollback
            }
            try db.inSavepoint {
                try db.execute(sql: "UPDATE messages SET received_at=received_at+1 WHERE id=?", arguments: [id])
                #expect(throws: JobError.self) { try check(peers[1]) }
                return .rollback
            }
            var state = GroupV2State()
            state.revision = 2
            state.membersV2 = [me.aci, peers[2]].map { GroupMember(aci: $0, role: 1, joinedAtVersion: 0) }
            try GroupStore.save(db, conversationId: chat, state: state, ourAci: me.aci)
            #expect(throws: JobError.self) { try check(peers[1]) }
        }
    }

    @Test func deliveryStories() throws {
        let answers = try replay((0..<128).map { "story \($0)" })
        let (store,url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        let me = LinkAndSyncUnitTests.account(), peer = UUID().uuidString.lowercased()
        try store.pool.write { db in
            try me.save(db)
            let ours = try MessageStore.privateConversation(db, serviceId: me.aci)
            _ = try MessageStore.privateConversation(db, serviceId: peer)
            let lists = try (0..<3).map { try StoryDistributionLists.create(db, name: "List \($0)", members: [peer]) }
            var story = Signalservice_StoryMessage()
            story.textAttachment.text = "hello"
            let ids = try lists.map { list in
                try #require(try StoryStore.insert(db, .init(conversationId: ours, source: me.aci, sourceDevice: me.deviceId,
                    sentAt: UInt64(MessageStore.now()), story: story, outgoing: true, distributionListId: list)))
            }
            let parents = try ids.prefix(2).map { try UploadParent(db, id: $0, owner: .init(me)) }
            for n in 0..<128 {
                for i in 0..<2 {
                    try StoryDistributionLists.update(db, listId: lists[i], allowsReplies: n & (4 << i) != 0,
                        members: n & (1 << i) != 0 ? [peer] : [])
                    try db.execute(sql: "UPDATE storyDistributions SET deletedAtTimestamp=? WHERE id=?",
                                   arguments: [n & (16 << i) == 0 ? 1 : nil, lists[i]])
                }
                story.allowsReplies = n & 64 != 0
                let grant = StoryGrant(parents: parents, peers: [peer], group: Data(), lists: Array(lists.prefix(2)), story: story)
                let ok: Bool
                do {
                    try grant.validate(db, account: me, ids: Array(ids.prefix(2)), groupId: Data(), targets: [peer])
                    ok = true
                } catch JobError.permanent { ok = false }
                try #require(String(ok) == answers[n], "story \(n)")
            }
        }
    }

    @Test func deliveryCopies() async throws {
        try await LinkedClient.with { c in
            try await c.receiveFromAlice("hi", withProfileKey: true)
            let lists = try await c.database.pool.write { db in
                try ["a","b"].map { try StoryDistributionLists.create(db, name: $0, members: [c.aliceAci]) }
            }
            let ids = try await c.messenger.sendStory(.file(.init(data: Data([1,2,3]), contentType: "application/octet-stream")), listIds: lists)
            try #require(ids.count == 2)
            #expect(try await c.waitForStory().hasFile)
            let rows = try await c.database.pool.read { db in
                try ids.map { try MessageAttachments.fetch(db, .init(messageId: $0, type: .attachment, order: 0)) }
            }
            #expect(rows[0]?.cdnKey != nil && rows[0]?.pointer() == rows[1]?.pointer())
        }
    }

    @Test func deliveryEdit() async throws {
        try await LinkedClient.with { c in
            let sent = try await c.messenger.sendText("original", to: c.aliceAci)
            _ = try await c.waitForMessage(to: "alice")
            await c.jobs.stopAndWait()
            let body = String(repeating: "hello", count: 500)
            let before = try c.attachmentStore.allPaths()
            try await c.messenger.edit(sent.messageId, newBody: body)
            #expect(try c.attachmentStore.allPaths() == before)
            let job = try await c.database.pool.read { db in
                let rows = try String.fetchAll(db, sql: "SELECT data FROM jobs WHERE queueType='conversation'")
                return try #require(try rows.map { try JSONDecoder().decode(ConversationJob.self, from: Data($0.utf8)) }
                    .first { $0.delivery?.edit != nil })
            }
            let plan = try #require(job.delivery)
            let bytes = try #require(Data(base64Encoded: job.content ?? ""))
            let content = try Signalservice_Content(serializedBytes: bytes)
            #expect(content.editMessage.dataMessage.attachments.first?.contentType == LongText.contentType)
            try await c.database.pool.read { db in
                try plan.checkEdit(db, content: content, bytes: bytes, timestamp: job.timestamp!)
                #expect(throws: JobError.self) {
                    try plan.checkEdit(db, content: content, bytes: bytes + Data([0]), timestamp: job.timestamp!)
                }
            }
            try await c.messenger.run(job)
            let edit = try await c.server.json("waitForEdit", ["account":"alice"])
            #expect(edit["body"] as? String == LongText.trim(body))
            try await c.database.pool.read { db in
                let remaining = try plan.targets(db, owner: .init(c.account), chat: plan.parent.chat, groupId: Data())
                #expect(remaining.isEmpty)
            }
        }
    }

    @Test func deliveryCleanup() throws {
        let dir = try TemporaryFile(Data())
        defer { dir.remove() }
        let root = dir.url.deletingLastPathComponent(), url = root.appendingPathComponent("cleanup.sqlite")
        let files = try AttachmentStore(root: root.appendingPathComponent("files"))
        let key = SignalCrypto.randomBytes(32)
        let store = try SignalDatabase(url: url, key: key)
        let path = try files.write(Data([1,2,3]))
        try store.pool.write { db in
            try db.execute(sql: "INSERT INTO serein_pendingFileDeletes(path) VALUES (?)", arguments: [path])
            #expect(try files.deletePendingFiles(db, remove: { _ in throw CancellationError() }) == 0)
        }
        try store.pool.close()
        let next = try SignalDatabase(url: url, key: key)
        defer { try? next.pool.close() }
        try next.pool.write { db in
            let removed = try files.deletePendingFiles(db)
            let repeated = try files.deletePendingFiles(db)
            #expect(removed == 1 && repeated == 0)
        }
        #expect(try files.allPaths().isEmpty)
    }
}
