import Foundation
import GRDB
import LibSignalClient
import SignalProtos
import SwiftProtobuf
import Testing
@testable import SignalCore

@Suite(.enabled(if: SystemOracle.available, "build the System oracle"))
struct AcknowledgementTests {
    private func replay(_ lines: [String]) throws -> [String] {
        try SystemOracle.replay(lines, mode: "acknowledgements")
    }

    @Test func acknowledgementFlags() throws {
        let a = (0..<16).map { n in String(DeliveryRules.accept(owner: n&1 != 0, occurrence: n&2 != 0,
                                                               revision: n&4 != 0, peer: n&8 != 0)) }
        let b = (0..<8).map { n in String(DeliveryRules.mirror(edited: n&1 != 0, latest: n&2 != 0, original: n&4 != 0)) }
        let commands = (0..<16).map { "ack \($0)" } + (0..<8).map { "mirror \($0)" }
        #expect(try replay(commands) == a + b)
    }

    private static func insert(_ db: Database, me: Account, chat: String, recipients: [String]) throws -> String {
        let states = Dictionary(uniqueKeysWithValues: recipients.map { ($0, ["status": "Pending"]) })
        return try MessageStore.insert(db, .init(conversationId: chat, type: "outgoing", body: "a", sentAt: 100,
            source: me.aci, sourceDevice: me.deviceId, serverGuid: nil, serverTimestamp: nil, unidentified: false,
            extra: ["sendStateByConversationId": states]))
    }

    private static func content(_ edit: Bool = false) -> Signalservice_Content {
        var message = Signalservice_DataMessage()
        message.timestamp = edit ? 101 : 100
        message.body = edit ? "b" : "a"
        var content = Signalservice_Content()
        if edit {
            content.editMessage.targetSentTimestamp = 100
            content.editMessage.dataMessage = message
        } else { content.dataMessage = message }
        return content
    }

    private static func installEdit(_ db: Database, me: Account, id: String) throws {
        let result = try MessageStore.applyEdit(db, author: me.aci, targetSentAt: 100, newBody: "b", editSentAt: 101)
        try #require(result == id)
        try MessageStore.updateJSON(db, messageId: id) { json in
            var history = try #require(json["editHistory"] as? [RevisionState.JSON])
            history[0]["sendStateByConversationId"] = json["sendStateByConversationId"]
            json["editHistory"] = history
        }
    }

    @Test func acknowledgementCrash() async throws {
        for commit in [false,true] {
            let dir = try TemporaryFile(Data())
            defer { dir.remove() }
            let url = dir.url.deletingLastPathComponent().appendingPathComponent("ack.sqlite")
            let key = SignalCrypto.randomBytes(32)
            let first = try SignalDatabase(url: url, key: key)
            let me = LinkAndSyncUnitTests.account(), peer = UUID().uuidString.lowercased()
            let plan = try await first.pool.write { db in
                try me.save(db)
                let cid = try MessageStore.privateConversation(db, serviceId: peer)
                let id = try Self.insert(db, me: me, chat: cid, recipients: [cid])
                let job = try ConversationJob.queued(db, account: me, conversationId: cid, messageId: id)
                try JobQueue.insert(db, queueType: ConversationJob.queueType, payload: job)
                return try #require(job.delivery)
            }
            try first.pool.close()
            await #expect(processExitsWith: .exitCode(commit ? 82 : 81)) {
                [url = url as URL, key = key as Data, commit = commit as Bool, peer = peer as String] in
                let store = try SignalDatabase(url: url, key: key)
                try store.pool.write { db in
                    let account = try #require(try Account.load(db))
                    let raw = try #require(try String.fetchOne(db, sql: "SELECT data FROM jobs WHERE queueType='conversation'"))
                    let job = try JSONDecoder().decode(ConversationJob.self, from: Data(raw.utf8))
                    let plan = try #require(job.delivery)
                    let bytes = try AcknowledgementTests.content().serializedData()
                    try plan.acknowledge(db, account: account, timestamp: 100, ids: [plan.parent.id],
                                         groupId: Data(), peers: [peer], proto: bytes, sealed: true)
                    try SendLog.record(db, timestamp: 100, contentHint: 0, proto: bytes, urgent: true,
                                       recipient: peer, devices: [1], messageIds: [plan.parent.id], now: 100)
                    if !commit { _exit(81) }
                }
                withExtendedLifetime(store) { _exit(82) }
            }
            let next = try SignalDatabase(url: url, key: key)
            defer { try? next.pool.close() }
            try await next.pool.read { db in
                let pending = try plan.targets(db, owner: .init(me), chat: plan.parent.chat, groupId: Data())
                let logged = try Int.fetchOne(db, sql: "SELECT count(*) FROM sendLogRecipients")
                #expect(pending.contains(peer) == !commit)
                #expect(logged == (commit ? 1 : 0))
                if commit {
                    let snapshot = try TranscriptSnapshot(db, plan: plan, account: me, candidate: Signalservice_Content())
                    #expect(snapshot.sent.message.body == "a")
                    #expect(snapshot.audience == [peer:true])
                }
            }
            // Resume after the actual process exit. Only the uncommitted
            // attempt may be submitted again, even though both saw a reply.
            let expected = try SystemOracle.replay([commit ? "retry 127" : "retry 123"], mode: "handoffs")
            let trace = try await next.pool.write { db in
                var submitted = 1
                var trace = [try Self.observeRetry(db,plan,me,peer,submitted,body:"a")]
                for _ in 0..<2 {
                    if try plan.targets(db, owner: .init(me), chat: plan.parent.chat, groupId: Data()).contains(peer) {
                        let bytes = try Self.content().serializedData()
                        submitted += 1
                        try plan.acknowledge(db, account: me, timestamp: 100, ids: [plan.parent.id],
                                             groupId: Data(), peers: [peer], proto: bytes, sealed: true)
                        try SendLog.record(db, timestamp: 100, contentHint: 0, proto: bytes, urgent: true,
                                           recipient: peer, devices: [1], messageIds: [plan.parent.id], now: 100)
                    }
                    trace.append(try Self.observeRetry(db,plan,me,peer,submitted,body:"a"))
                }
                return trace.joined(separator: ",")
            }
            #expect(trace == expected[0])
        }
    }

    // The server can have delivered the ciphertext even if the local
    // transaction aborts. Observe both sends at the other phone.
    @Test func acceptedBeforeCommit() async throws {
        let reference = try SystemOracle.replay(["retry 123"], mode: "handoffs")
        try await LinkedClient.with { c in
            _ = try await c.receiveFromAlice("session")
            let peer = c.aliceAci, stamp = TestClock.next()
            let plan = try await c.database.pool.write { db in
                let chat = try MessageStore.privateConversation(db, serviceId: peer)
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "outgoing", body: "retry",
                    sentAt: stamp, source: c.account.aci, sourceDevice: c.account.deviceId, serverGuid: nil,
                    serverTimestamp: nil, unidentified: false, extra: ["sendStateByConversationId":[chat:["status":"Pending"]]]))
                let plan = try DeliveryPlan(db, account: c.account, id: id)
                try db.execute(sql: """
                    CREATE TRIGGER interruptAck BEFORE INSERT ON sendLogRecipients
                    WHEN NEW.recipientServiceId = '\(peer)'
                    BEGIN SELECT RAISE(ABORT,'fixture interrupted acknowledgement'); END
                    """)
                return plan
            }
            var content = Signalservice_Content()
            content.dataMessage.timestamp = stamp
            content.dataMessage.body = "retry"
            var payload = OutgoingPayload(content: content, timestamp: stamp)
            payload.delivery = .queued(plan, editFiles: nil)
            let ids = [plan.parent.id]
            var observations = [String](), delivered = 0
            for round in 0..<3 {
                do {
                    _ = try await c.messenger.sender.send(payload, to: peer, sealed: false, messageIds: ids)
                    try #require(round == 1)
                } catch let error as DatabaseError {
                    try #require(round == 0 && error.message == "fixture interrupted acknowledgement")
                    try await c.database.pool.write { try $0.execute(sql: "DROP TRIGGER interruptAck") }
                } catch JobError.permanent(let reason) {
                    try #require(round == 2 && reason == "delivery changed")
                }
                if round < 2 {
                    let seen = try await c.waitForMessage(to: "alice")
                    try #require(seen.timestamp == stamp && seen.body == "retry")
                    delivered += 1
                }
                let count = delivered
                observations.append(try await c.database.pool.read { db in
                    try Self.observeRetry(db, plan, c.account, peer, count)
                })
            }
            #expect(observations.joined(separator: ",") == reference[0])
            let pending = try await c.server.json("pendingMessages", ["account":"alice"])
            #expect(pending["count"] as? Int == 0)
        }
    }

    private static func observeRetry(_ db: Database, _ plan: DeliveryPlan, _ me: Account,
                                     _ peer: String, _ count: Int, body expectedBody: String = "retry") throws -> String {
        let state = try DeliveryPlan.states(db, plan.parent.id, edit: nil)
        let sent = state[plan.parent.chat]?["status"] as? String == "Sent"
        let logged = try SendLog.find(db, recipient: peer, deviceId: 1, timestamp: plan.timestamp, now: Int64(plan.timestamp))
        let pending = try plan.targets(db, owner: .init(me), chat: plan.parent.chat, groupId: Data())
        try #require(pending.isSubset(of: [peer]))
        if let logged {
            let body = try Signalservice_Content(serializedBytes: logged.proto)
            try #require(body.dataMessage.timestamp == plan.timestamp && body.dataMessage.body == expectedBody)
        }
        return "\(count):\(sent):\(logged != nil):\(pending.contains(peer))"
    }

    @Test func durableRetryHistories() throws {
        let reference = try SystemOracle.replay((0..<128).map { "retry \($0)" }, mode: "handoffs")
        let dir = try TemporaryFile(Data())
        defer { dir.remove() }
        let url = dir.url.deletingLastPathComponent().appendingPathComponent("attempts.sqlite")
        let key = SignalCrypto.randomBytes(32), me = LinkAndSyncUnitTests.account()
        let initial = try SignalDatabase(url: url, key: key)
        let jobs = try initial.pool.write { db in
            try me.save(db)
            return try reference.indices.map { n -> (String, DeliveryPlan) in
                let peer = UUID().uuidString.lowercased()
                let chat = try MessageStore.privateConversation(db, serviceId: peer)
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "outgoing", body: "retry",
                    sentAt: UInt64(100+n), source: me.aci, sourceDevice: me.deviceId, serverGuid: nil,
                    serverTimestamp: nil, unidentified: false, extra: ["sendStateByConversationId":[chat:["status":"Pending"]]]))
                let job = try ConversationJob.queued(db, account: me, conversationId: chat, messageId: id)
                try JobQueue.insert(db, queueType: ConversationJob.queueType, payload: job)
                return (peer,try #require(job.delivery))
            }
        }
        try initial.pool.close()
        var counts = Array(repeating: 0, count: jobs.count)
        var traces = Array(repeating: [String](), count: jobs.count)
        for round in 0..<3 {
            let store = try SignalDatabase(url: url, key: key)
            try store.pool.write { db in
                let rows = try String.fetchAll(db, sql: "SELECT data FROM jobs WHERE queueType='conversation'")
                let restored = try rows.map { try JSONDecoder().decode(ConversationJob.self, from: Data($0.utf8)) }
                let byID = try Dictionary(uniqueKeysWithValues: restored.map { job in
                    let plan = try #require(job.delivery)
                    return (plan.parent.id,plan)
                })
                try #require(byID.count == jobs.count)
                for (n,(peer,original)) in jobs.enumerated() {
                    let plan = try #require(byID[original.parent.id])
                    try #require(plan.parent == original.parent && plan.recipients == original.recipients)
                    try #require(plan.group == original.group && plan.edit == original.edit && plan.wireHash == original.wireHash)
                    let current = try plan.targets(db, owner: .init(me), chat: plan.parent.chat, groupId: Data())
                    let mask = round == 0 ? n : (round == 1 ? n >> 4 : 7)
                    if current.contains(peer) && mask & 1 != 0 {
                        counts[n] += 1
                        if mask & 2 != 0 {
                            var content = Self.content()
                            content.dataMessage.body = "retry"
                            content.dataMessage.timestamp = plan.timestamp
                            let bytes = try content.serializedData()
                            try db.inSavepoint {
                                try plan.acknowledge(db, account: me, timestamp: plan.timestamp, ids: [plan.parent.id],
                                    groupId: Data(), peers: [peer], proto: bytes, sealed: false)
                                try SendLog.record(db, timestamp: plan.timestamp, contentHint: 0, proto: bytes, urgent: true,
                                    recipient: peer, devices: [1], messageIds: [plan.parent.id], now: Int64(plan.timestamp))
                                return mask & 4 != 0 ? .commit : .rollback
                            }
                        }
                    }
                    if round == 0 && n & 8 == 0 {
                        try db.execute(sql: "UPDATE conversations SET serviceId=? WHERE id=?",
                                       arguments: [UUID().uuidString.lowercased(),plan.parent.chat])
                    }
                    traces[n].append(try Self.observeRetry(db, plan, me, peer, counts[n]))
                }
            }
            try store.pool.close()
        }
        for i in jobs.indices { try #require(traces[i].joined(separator: ",") == reference[i], "retry \(i)") }
    }

    @Test func partialAcceptance() async throws {
        let (store,url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        let rig = try await GroupReservationTests.Rig(database: store)
        let me = rig.group.account, group = rig.keys.groupId, peers = rig.members
        try await store.pool.write { db in
            try me.save(db)
            let cids = try peers.map { try MessageStore.privateConversation(db, serviceId: $0) }
            let id = try Self.insert(db, me: me, chat: rig.conversation, recipients: cids)
            let plan = try DeliveryPlan(db, account: me, id: id)
            var data = Self.content()
            data.dataMessage.groupV2.masterKey = rig.keys.masterKey
            let bytes = try data.serializedData()
            func ack(_ recipients: [String], _ sealed: Bool) throws {
                try plan.acknowledge(db, account: me, timestamp: 100, ids: [id], groupId: group,
                                     peers: recipients, proto: bytes, sealed: sealed)
            }
            try ack([peers[0]], true)
            try MessageStore.markFailed(db, messageId: id, error: "interrupted after first recipient")
            let pending = try plan.targets(db, owner: .init(me), chat: rig.conversation, groupId: group)
            #expect(pending == Set(peers.dropFirst()))
            let initial = try TranscriptSnapshot(db, plan: plan, account: me, candidate: data)
            #expect(initial.audience == [peers[0]:true])
            try ack([peers[1]], false)
            #expect(throws: JobError.self) { try initial.validate(db, account: me) }
            let final = try TranscriptSnapshot(db, plan: plan, account: me, candidate: data)
            #expect(final.audience == [peers[0]:true,peers[1]:false])
            #expect(final.sent.unidentifiedStatus.count == 2)
            #expect(final.sent.message == data.dataMessage)
            #expect(throws: JobError.self) { try ack(["outsider"], false) }
            #expect(throws: JobError.self) { try ack([peers[0],"outsider"], false) }
            var replacement = me
            replacement.deviceId += 1
            #expect(throws: JobError.self) {
                try plan.acknowledge(db, account: replacement, timestamp: 100, ids: [id], groupId: group,
                                     peers: [peers[2]], proto: bytes, sealed: false)
            }
            try db.execute(sql: "UPDATE messages SET received_at=received_at+1 WHERE id=?", arguments: [id])
            #expect(throws: JobError.self) { try ack([peers[2]], false) }
        }
    }

    @Test func legacyDeliveryMigration() throws {
        let dir = try TemporaryFile(Data())
        defer { dir.remove() }
        let url = dir.url.deletingLastPathComponent().appendingPathComponent("legacy.sqlite")
        let key = SignalCrypto.randomBytes(32)
        let store = try SignalDatabase(url: url, key: key)
        let me = LinkAndSyncUnitTests.account(), peer = UUID().uuidString.lowercased()
        try store.pool.write { db in
            try me.save(db)
            let cid = try MessageStore.privateConversation(db, serviceId: peer)
            let id = try Self.insert(db, me: me, chat: cid, recipients: [cid])
            try Self.installEdit(db, me: me, id: id)
            let normal = ConversationJob.normalMessage(conversationId: cid, messageId: id)
            let edit = ConversationJob.modifierSend(conversationId: cid, content: try Self.content(true).serializedData(), timestamp: 101)
            for job in [normal,edit] { try JobQueue.insert(db, queueType: ConversationJob.queueType, payload: job) }
            try db.execute(sql: "UPDATE jobs SET data=json_set(data,'$.futureField',42)")
            try db.inSavepoint {
                try #require(try ConversationJob.migrateDelivery(db, account: me) == 2)
                return .rollback
            }
            try #require(try ConversationJob.migrateDelivery(db, account: me) == 2)
        }
        try store.pool.close()
        let next = try SignalDatabase(url: url, key: key)
        defer { try? next.pool.close() }
        try next.pool.write { db in
            try #require(try ConversationJob.migrateDelivery(db, account: me) == 0)
            let raw = try String.fetchAll(db, sql: "SELECT data FROM jobs ORDER BY timestamp")
            let plans = try raw.map { data in
                try #require(try MessageStore.jsonObject(data)["futureField"] as? Int == 42)
                return try #require(try JSONDecoder().decode(ConversationJob.self, from: Data(data.utf8)).delivery)
            }
            try #require(plans.count == 2)
            #expect(plans.map(\.timestamp) == [100,101])
            try db.execute(sql: "UPDATE conversations SET serviceId=? WHERE serviceId=?", arguments: [UUID().uuidString,peer])
            for plan in plans {
                let targets = try plan.targets(db, owner: .init(me), chat: plan.parent.chat, groupId: Data())
                #expect(targets.isEmpty)
            }
        }
    }

    @Test func transcriptProjection() throws {
        let (store,url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        let me = LinkAndSyncUnitTests.account(), peer = UUID().uuidString.lowercased()
        try store.pool.write { db in
            try me.save(db)
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            let id = try Self.insert(db, me: me, chat: chat, recipients: [chat])
            let plan = try DeliveryPlan(db, account: me, id: id)
            var data = Self.content()
            data.dataMessage.isViewOnce = true
            data.dataMessage.attachments = [Signalservice_AttachmentPointer()]
            let bytes = try data.serializedData()
            try plan.acknowledge(db, account: me, timestamp: 100, ids: [id], groupId: Data(), peers: [peer], proto: bytes, sealed: true)
            var changed = data
            changed.dataMessage.body = "another revision"
            #expect(throws: JobError.self) { try TranscriptSnapshot(db, plan: plan, account: me, candidate: changed) }
            let snapshot = try TranscriptSnapshot(db, plan: plan, account: me, candidate: data)
            #expect(snapshot.sent.message.attachments.isEmpty)
            #expect(snapshot.sent.destinationServiceIDBinary == (try ServiceId.parseFrom(serviceIdString: peer).serviceIdBinary))
            let grant = DeliveryCheck.transcript(snapshot)
            try grant.validate(db, account: me, ids: [id], groupId: Data(), targets: [me.aci])
            #expect(throws: JobError.self) { try grant.validate(db, account: me, ids: [id], groupId: Data(), targets: [peer]) }
            try db.execute(sql: "UPDATE messages SET isErased=1 WHERE id=?", arguments: [id])
            #expect(throws: JobError.self) { try snapshot.validate(db, account: me) }
        }
    }

    private struct Fixture: Decodable {
        struct History: Decodable {
            let events: [Int]
            let devices: [Int]
            let trace: [String]
            let transcripts: [String]
        }
        let acknowledgements: [History]
    }

    @Test func acknowledgementHistories() throws {
        let dir = URL(fileURLWithPath: SystemOracle.path).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let rows = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf:
            dir.appendingPathComponent("desktop-acknowledgements.json"))).acknowledgements
        try #require(rows.count == 128 && rows.allSatisfy { $0.events.count == 18 })
        let traces = try replay(rows.map { "trace " + $0.events.map(String.init).joined(separator: " ") })
        let (store,url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        let me = LinkAndSyncUnitTests.account()
        let peers = [UUID().uuidString.lowercased(), UUID().uuidString.lowercased()]
        try store.pool.write { db in
            try me.save(db)
            let cids = try peers.map { try MessageStore.privateConversation(db, serviceId: $0) }
            for (index, row) in rows.enumerated() {
                try #require(traces[index] == row.trace.joined(separator: ","))
                try db.inSavepoint {
                    let keys = try GroupKeys(masterKey: Data(repeating: 8, count: 32))
                    let chat = try GroupStore.conversation(db, keys: keys).conversationId
                    var group = GroupV2State()
                    group.membersV2 = (peers + [me.aci]).map { GroupMember(aci: $0, role: 1, joinedAtVersion: 0) }
                    try GroupStore.save(db, conversationId: chat, state: group, ourAci: me.aci)
                    let id = try Self.insert(db, me: me, chat: chat, recipients: cids)
                    var transcripts = [String]()
                    try #require(Set(row.devices) == [1,2,3])
                    let first = try DeliveryPlan(db, account: me, id: id)
                    try Self.installEdit(db, me: me, id: id)
                    let edit = try DeliveryPlan(db, account: me, id: id, edit: 101, wire: Self.content(true).serializedData())
                    for (step, event) in row.events.enumerated() {
                        let slot = event / 4, op = event % 4, peer = peers[slot % 2]
                        let plan = slot < 2 ? first : edit
                        if op == 0 {
                            var content = Self.content(slot >= 2)
                            if slot >= 2 { content.editMessage.dataMessage.groupV2.masterKey = keys.masterKey }
                            else { content.dataMessage.groupV2.masterKey = keys.masterKey }
                            try plan.acknowledge(db, account: me, timestamp: plan.timestamp, ids: [id], groupId: keys.groupId,
                                peers: [peer], proto: content.serializedData(), sealed: false)
                            let sent = try TranscriptSnapshot(db, plan: plan, account: me, candidate: content).sent
                            let destinations = try sent.unidentifiedStatus.map { status -> String in
                                let aci = try #require(MessageReceiver.serviceIdString(binary: status.destinationServiceIDBinary, string: nil))
                                return try #require([peers[0]:"a",peers[1]:"b"][aci])
                            }
                            let body = sent.hasEditMessage ? sent.editMessage.dataMessage.body : sent.message.body
                            transcripts.append(destinations.sorted().joined() + ":" + body)
                        } else {
                            let kind: ReceiptKind = op == 1 ? .delivery : op == 2 ? .read : .viewed
                            _ = try MessageStore.applyReceipt(db, kind: kind, from: peer, timestamps: [plan.timestamp],
                                                              includeMessages: true, includeStories: false)
                        }
                        let raw = try #require(try String.fetchOne(db, sql: "SELECT json FROM messages WHERE id=?", arguments: [id]))
                        let json = try MessageStore.jsonObject(raw)
                        let history = try #require(json["editHistory"] as? [RevisionState.JSON])
                        let actual = [history[1],history[0],json].map { record in
                            let states = record["sendStateByConversationId"] as? RevisionState.States
                            return cids.map { cid in
                                let status = states?[cid]?["status"] as? String ?? ""
                                return String(SendStatus(rawValue: status)?.rank ?? -1)
                            }.joined()
                        }.joined()
                        try #require(actual == row.trace[step], "history \(index), step \(step)")
                    }
                    try #require(transcripts == row.transcripts)
                    return .rollback
                }
            }
        }
    }
}
