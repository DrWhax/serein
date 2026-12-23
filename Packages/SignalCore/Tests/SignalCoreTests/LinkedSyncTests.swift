import Foundation
import GRDB
import LibSignalClient
import MessageParsing
import SignalProtos
import SwiftProtobuf
import Testing
@testable import SignalCore

@Suite(.enabled(if: SystemOracle.available, "build the System oracle"))
struct LinkedSyncTests {
    typealias Sent = Signalservice_SyncMessage.Sent
    typealias JSON = [String:Any]

    private struct Replica {
        var account: Account
        let peer: String
        let other: String
        let key = SignalCrypto.randomBytes(32)
        let file: URL
        var store: SignalDatabase
        var receiver: MessageReceiver {
            MessageReceiver(account: account, database: store, trustRoots: [], parser: InProcessMessageParser())
        }

        init(root: URL, me: Account, device: UInt32, a: String, b: String) throws {
            account = me
            account.deviceId = device
            peer = a
            other = b
            file = root.appendingPathComponent("replica-\(device).sqlite")
            store = try SignalDatabase(url: file, key: key)
            let local = account
            try store.pool.write { db in
                try local.save(db)
                _ = try MessageStore.privateConversation(db, serviceId: a)
            }
        }

        mutating func restart() throws {
            try store.pool.close()
            store = try SignalDatabase(url: file, key: key)
        }

        func original(_ timestamp: UInt64, group: Bool = false) throws -> Sent {
            var s = Sent()
            s.timestamp = timestamp
            s.message.timestamp = timestamp
            s.message.body = "1"
            if group {
                s.message.groupV2.masterKey = Data(repeating: 32, count: 32)
                s.message.groupV2.revision = 1
            } else { s.destinationServiceID = peer }
            s.unidentifiedStatus = [try status(peer, false)]
            return s
        }

        func status(_ id: String, _ sealed: Bool) throws -> Sent.UnidentifiedDeliveryStatus {
            var item = Sent.UnidentifiedDeliveryStatus()
            item.destinationServiceIDBinary = try ServiceId.parseFrom(serviceIdString: id).serviceIdBinary
            item.unidentified = sealed
            return item
        }

        func edit(_ original: Sent, to n: Int) -> Sent {
            var s = original
            s.timestamp += UInt64(n-1)
            s.editMessage.dataMessage = s.message
            s.editMessage.dataMessage.body = String(n)
            s.editMessage.dataMessage.timestamp = s.timestamp
            s.editMessage.targetSentTimestamp = original.timestamp
            s.clearMessage()
            return s
        }

        @discardableResult
        func deliver(_ sent: Sent, _ db: Database, source: UInt32? = nil) throws -> [ReceiveEvent] {
            var content = Signalservice_Content()
            content.syncMessage.sent = sent
            let decoded = try Signalservice_Content(serializedBytes: content.serializedData())
            let d = MessageReceiver.Decrypted(sender: account.aci, senderDevice: source ?? account.deviceId % 3 + 1,
                                              content: decoded, sealed: false, groupId: nil)
            var envelope = Signalservice_Envelope()
            envelope.clientTimestamp = sent.timestamp
            return try receiver.dispatch(d, envelope: envelope, db)
        }

        func message(_ db: Database, _ time: UInt64) throws -> JSON? {
            guard let raw = try String.fetchOne(db, sql: "SELECT json FROM messages WHERE sourceServiceId=? AND sent_at=? AND type='outgoing'",
                                                arguments: [account.aci,time]) else { return nil }
            return try MessageStore.jsonObject(raw)
        }

        func project(_ db: Database, _ time: UInt64) throws -> String {
            guard let row = try message(db,time) else { return "000000" }
            let states = try #require(row["sendStateByConversationId"] as? [String:JSON])
            func rank(_ id: String) throws -> Int {
                guard let cid = try String.fetchOne(db, sql:"SELECT id FROM conversations WHERE serviceId=?", arguments:[id]),
                      let status = states[cid]?["status"] as? String else { return 0 }
                return SendStatus(rawValue: status)?.rank ?? -1
            }
            try #require(try rank(account.aci) == 2)
            let hidden = Set(row["unidentifiedDeliveries"] as? [String] ?? [])
            let history = (row["editHistory"] as? [JSON])?.count ?? 0
            let body = try #require(row["body"] as? String)
            return try "\(body)\(rank(peer))\(rank(other))\(hidden.contains(peer) ? 1 : 0)\(hidden.contains(other) ? 1 : 0)\(history)"
        }

        mutating func run(_ event: Int, time: UInt64) throws -> String {
            if event == 7 { try restart() }
            let s = try original(time, group: true)
            return try store.pool.write { db in
                switch event {
                case 0,4: try deliver(s, db)
                case 1,2:
                    var update = s
                    update.isRecipientUpdate = true
                    update.message.body = "ignored"
                    update.unidentifiedStatus = [try status(event == 1 ? other : peer, true)]
                    try deliver(update, db)
                case 3:
                    if let row = try message(db,time) {
                        let target = (row["editMessageTimestamp"] as? NSNumber)?.uint64Value ?? time
                        _ = try MessageStore.applyReceipt(db, kind: .read, from: peer, timestamps: [target],
                                                          includeMessages: true, includeStories: false)
                    }
                case 5,6: try deliver(edit(s, to: event-3), db)
                case 7: break
                default: throw JobError.permanent("fixture event")
                }
                return try project(db, time)
            }
        }
    }

    private func withReplica(_ body: (Replica) throws -> Void) throws {
        let dir = try TemporaryFile(Data())
        defer { dir.remove() }
        let local = try Replica(root: dir.url.deletingLastPathComponent(), me: LinkAndSyncUnitTests.account(), device: 2,
                                a: UUID().uuidString.lowercased(), b: UUID().uuidString.lowercased())
        defer { try? local.store.pool.close() }
        try body(local)
    }

    @Test func linkedPredicates() throws {
        let inputs = (0..<4).map { "route \($0)" } + (0..<8).map { "visible \($0)" }
        let routes = (0..<4).map { n in String(DeliveryRules.transcript(update: n&1 != 0, exists: n&2 != 0)) }
        let views = (0..<8).map { n in String(DeliveryRules.visible(erased: n&1 != 0, deleted: n&2 != 0, expired: n&4 != 0)) }
        #expect(try SystemOracle.replay(inputs, mode: "linkedSync") == routes + views)
    }

    private struct Fixture: Decodable {
        struct History: Decodable { let events: [Int]; let trace: [String] }
        let linkedSync: [[History]]
    }

    @Test func linkedReplicaHistories() throws {
        let dir = URL(fileURLWithPath: SystemOracle.path).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let rows = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf:
            dir.appendingPathComponent("desktop-linked-sync.json"))).linkedSync
        try #require(rows.count == 32 && rows.allSatisfy { $0.count == 3 })
        let inputs = rows.flatMap { $0 }.map { "trace " + $0.events.map(String.init).joined(separator:" ") }
        let expected = try SystemOracle.replay(inputs, mode: "linkedSync")
        let temp = try TemporaryFile(Data())
        defer { temp.remove() }
        let me = LinkAndSyncUnitTests.account(), a = UUID().uuidString.lowercased(), b = UUID().uuidString.lowercased()
        var devices = try (1...3).map { try Replica(root: temp.url.deletingLastPathComponent(), me: me, device: UInt32($0), a: a, b: b) }
        defer { for device in devices { try? device.store.pool.close() } }
        var competing = false
        for (i, schedule) in rows.enumerated() {
            var final = [String]()
            for (j, row) in schedule.enumerated() {
                try #require(row.events.count == 15 && row.trace.count == 15 && row.events.contains(7))
                try #require(expected[i*3+j] == row.trace.joined(separator: ","), "Lean at \(i), replica \(j)")
                for (k,e) in row.events.enumerated() {
                    let actual = try devices[j].run(e, time: UInt64(1000+i*10))
                    try #require(actual == row.trace[k], "schedule \(i), replica \(j), event \(k)")
                }
                final.append(try #require(row.trace.last))
            }
            try #require(Set(final.map { $0.dropFirst() }).count == 1)
            if Set(final).count > 1 { competing = true }
        }
        #expect(competing)
    }

    @Test func linkedMetadata() throws {
        try withReplica { r in
            try r.store.pool.write { db in
                var s = try r.original(100)
                s.unidentifiedStatus = []
                try r.deliver(s,db)
                #expect(try r.project(db,100) == "100000")
                var duplicate = s
                duplicate.message.body = "replacement"
                duplicate.unidentifiedStatus = [try r.status(r.peer,true)]
                try r.deliver(duplicate,db)
                #expect(try r.project(db,100) == "100000")
                duplicate.isRecipientUpdate = true
                var legacy = Sent.UnidentifiedDeliveryStatus()
                legacy.destinationServiceID = r.other
                duplicate.unidentifiedStatus += [legacy, legacy, .init()]
                try r.deliver(duplicate,db)
                #expect(try r.project(db,100) == "122100")
                _ = try MessageStore.applyReceipt(db, kind: .viewed, from: r.peer, timestamps: [100],
                                                  includeMessages: true, includeStories: false)
                try r.deliver(duplicate,db)
                #expect(try r.project(db,100) == "152100")
                #expect(throws: ReceiveError.self) { try r.deliver(duplicate,db,source:r.account.deviceId) }
                var missing = duplicate
                missing.timestamp = 200
                missing.message.timestamp = 200
                try r.deliver(missing,db)
                #expect(try r.message(db,200) == nil)
            }
        }
    }

    @Test func linkedEditChain() throws {
        try withReplica { r in
            let s = try r.original(100)
            let revision = r.edit(s,to:2)
            var next = r.edit(s,to:3)
            next.editMessage.targetSentTimestamp = revision.timestamp
            try r.store.pool.write { db in
                try r.deliver(next,db)
                try r.deliver(revision,db)
                let events = try r.deliver(s,db)
                #expect(try r.project(db,100) == "320003")
                #expect(events.contains { if case .sentTranscript(_,_,_,_, "3") = $0 { true } else { false } })
                let row = try #require(try r.message(db,100))
                let history = try #require(row["editHistory"] as? [JSON])
                #expect(history.compactMap { $0["timestamp"] as? Int } == [102,101,100])
                let early = try #require(history[1]["sendStateByConversationId"] as? [String:JSON])
                #expect(early.count == 2)
                #expect(try Items.get(db, MessageModifiers.pendingKey, as: [PendingModifier].self)?.isEmpty == true)
            }
        }
    }

    @Test func linkedUpdateFlag() throws {
        try withReplica { r in
            try r.store.pool.write { db in
                let s = try r.original(100)
                try r.deliver(s,db)
                let id = try #require(try r.message(db,100)?["id"] as? String)
                let plan = try DeliveryPlan(db, account: r.account, id: id)
                var original = Signalservice_Content()
                original.dataMessage = s.message
                try plan.acknowledge(db, account: r.account, timestamp: 100, ids: [id], groupId: Data(), peers: [r.peer],
                                     proto: original.serializedData(), sealed: true)
                let first = try TranscriptSnapshot(db, plan: plan, account: r.account, candidate: original)
                #expect(!first.sent.isRecipientUpdate)
                func confirm(_ snapshot: TranscriptSnapshot) throws {
                    var content = Signalservice_Content()
                    content.syncMessage.sent = snapshot.sent
                    let payload = OutgoingPayload(content: content, timestamp: snapshot.sent.timestamp)
                    try DeliveryCheck.transcript(snapshot).accepted(db, account: r.account, payload: payload,
                        ids: [id], peers: [r.account.aci], proto: content.serializedData(), sealed: false)
                }
                var edit = Signalservice_Content()
                edit.editMessage = r.edit(s,to:2).editMessage
                try r.deliver(r.edit(s,to:2),db)
                let bytes = try edit.serializedData()
                let revision = try DeliveryPlan(db, account: r.account, id: id, edit: 101, wire: bytes)
                try revision.acknowledge(db, account: r.account, timestamp: 101, ids: [id], groupId: Data(), peers: [r.peer],
                                         proto: bytes, sealed: false)
                let edited = try TranscriptSnapshot(db, plan: revision, account: r.account, candidate: edit)
                try confirm(edited)
                let afterEdit = try TranscriptSnapshot(db, plan: plan, account: r.account, candidate: original)
                #expect(!afterEdit.sent.isRecipientUpdate)
                try confirm(first)
                let repeated = try TranscriptSnapshot(db, plan: plan, account: r.account, candidate: original)
                let repeatedEdit = try TranscriptSnapshot(db, plan: revision, account: r.account, candidate: edit)
                #expect(repeated.sent.isRecipientUpdate && !repeatedEdit.sent.isRecipientUpdate)
            }
        }
    }

    @Test func linkedRetirement() throws {
        try withReplica { r in
            try r.store.pool.write { db in
                var original = try r.original(100)
                original.message.isViewOnce = true
                original.message.attachments = [.init()]
                original.message.preview = [.init()]
                let events = try r.deliver(original,db)
                #expect(!events.contains { if case .sentTranscript = $0 { true } else { false } })
                var update = try r.original(100)
                update.isRecipientUpdate = true
                try r.deliver(update,db)
                try r.deliver(r.edit(update,to:2),db)
                let erased = try #require(try r.message(db,100))
                #expect(erased["body"] == nil && erased["editHistory"] == nil && erased["preview"] == nil)
                #expect(try Int.fetchOne(db, sql:"SELECT count(*) FROM message_attachments") == 0)

                let ordinary = try r.original(200)
                var deletion = try r.original(205)
                deletion.message.clearBody()
                deletion.message.delete.targetSentTimestamp = 200
                try r.deliver(deletion,db)
                let deletedEvents = try r.deliver(ordinary,db)
                #expect(!deletedEvents.contains { if case .sentTranscript = $0 { true } else { false } })
                try r.deliver(ordinary,db)
                try r.deliver(r.edit(ordinary,to:2),db)
                let removed = try #require(try r.message(db,200))
                #expect(removed["deletedForEveryone"] as? Bool == true && removed["body"] == nil)

                var expired = try r.original(300)
                expired.message.expireTimer = 1
                expired.expirationStartTimestamp = 300
                try r.deliver(expired,db)
                #expect(try r.message(db,300) == nil)
                let fresh = try r.original(400)
                try r.deliver(fresh,db)
                let id = try #require(try r.message(db,400)?["id"] as? String)
                try ConversationState.setMessageTimer(db, messageId: id, seconds: 1, startedAt: 400)
                try r.deliver(r.edit(fresh,to:2),db)
                #expect(try r.message(db,400)?["editHistory"] == nil)
                try ConversationState.deleteExpired(db, now: 1400)
                var late = fresh
                late.isRecipientUpdate = true
                try r.deliver(late,db)
                #expect(try r.message(db,400) == nil)
            }
        }
    }
}
