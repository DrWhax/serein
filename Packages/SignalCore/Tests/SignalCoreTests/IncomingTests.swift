import Foundation
import GRDB
import LibSignalClient
import MessageParsing
import SignalProtos
import Synchronization
import Testing
@testable import SignalCore

@Suite(.enabled(if: SystemOracle.available, "build the oracle: Tools/verify-system.sh"))
struct IncomingTests {
    @Test func targetWire() throws {
        let limit = UInt64(Int64.max / 2)
        var values: [UInt64] = [0, 1, limit - 1, limit, limit + 1, UInt64(Int64.max), .max]
        for shift in stride(from: 7, through: 63, by: 7) {
            let pivot = UInt64(1) << shift
            values += [pivot - 1, pivot, pivot + 1]
        }
        let cases = (0..<4).flatMap { kind in values.map { (kind,$0) } }
        let expected = try SystemOracle.replay(cases.map { "wire \($0.0) \($0.1)" }, mode: "incoming")
        for (i, (kind, stamp)) in cases.enumerated() {
            let parts = expected[i].split(separator: " ")
            let bytes = Data(try parts[1].split(separator: ",").map { try #require(UInt8($0)) })
            let content = try Signalservice_Content(serializedBytes: bytes)
            let parsed = try InProcessMessageParser().content(bytes, source: "target-wire")
            #expect(parsed == content)
            switch kind {
            case 0:
                #expect(content.editMessage.hasTargetSentTimestamp)
                #expect(content.editMessage.targetSentTimestamp == stamp)
            case 1:
                #expect(content.dataMessage.reaction.hasTargetSentTimestamp)
                #expect(content.dataMessage.reaction.targetSentTimestamp == stamp)
            case 2:
                #expect(content.dataMessage.delete.hasTargetSentTimestamp)
                #expect(content.dataMessage.delete.targetSentTimestamp == stamp)
            default:
                #expect(content.dataMessage.quote.hasID)
                #expect(content.dataMessage.quote.id == stamp)
            }
            let output: Data = try content.serializedBytes()
            #expect(output == bytes)
            let valid: Bool
            do { try InboundTimestamps.validate(parsed); valid = true }
            catch ReceiveError.invalidEnvelope { valid = false }
            #expect(String(valid) == parts[0])
        }
    }

    @Test func revisionIdentity() throws {
        let (database,url) = try LinkedClient.temporaryDatabase()
        defer { try? database.pool.close(); try? FileManager.default.removeItem(at: url) }
        let me = LinkAndSyncUnitTests.account()
        let peers = (0..<2).map { _ in UUID().uuidString.lowercased() }
        let expected = try SystemOracle.replay((0..<16).map { "target \($0)" }, mode: "incoming")
        try database.pool.write { db in
            try me.save(db)
            let chats = try peers.map { try MessageStore.privateConversation(db, serviceId: $0) }
            let ids = try peers.indices.map { i in
                let id = try MessageStore.insert(db, .init(conversationId: chats[i], type: "incoming",
                    body: "original", sentAt: 100, source: peers[i], sourceDevice: 1,
                    serverGuid: nil, serverTimestamp: 100, unidentified: false))
                for ts: UInt64 in [200,300] {
                    let edited = try MessageStore.applyEdit(db, author: peers[i], targetSentAt: 100,
                                                            newBody: "edit \(i)-\(ts)", editSentAt: ts)
                    try #require(edited == id)
                }
                return id
            }
            for i in peers.indices {
                for mask in 0..<16 {
                    for kind in [PendingModifier.Kind.edit, .reaction, .delete] {
                        try db.inSavepoint {
                            let peer = peers[i]
                            let chat = chats[mask & 4 == 0 ? i : 1-i]
                            let ts = UInt64([100,200,300,400][mask % 4])
                            if mask & 8 != 0 {
                                try MessageModifiers.erase(db, ids[i]) { $0["deletedForEveryone"] = true }
                            }
                            let t = try MessageModifiers.target(db, author: peer, sentAt: ts)
                            if let t { try #require(t.id == ids[i] && t.conversationId == chats[i]) }
                            let q = try Messenger.composerQuote(db, quoting: ids[i], conversationId: chats[i], ourAci: me.aci)
                            if let q {
                                #expect(q.authorAci == peer && q.sentAt == 100 && q.messageId == ids[i])
                                #expect(q.text == "edit \(i)-300")
                            }
                            let context = ModifierContext(sender: peer, timestamp: 500, serverTimestamp: 500,
                                                          conversationId: chat, source: .someoneElse)
                            var content = Signalservice_Content()
                            let payload: Data
                            if kind == .edit {
                                content.editMessage.targetSentTimestamp = ts
                                content.editMessage.dataMessage.timestamp = 500
                                content.editMessage.dataMessage.body = "new"
                                payload = try content.editMessage.serializedBytes()
                            } else if kind == .reaction {
                                content.dataMessage.reaction.targetAuthorAci = peer
                                content.dataMessage.reaction.targetSentTimestamp = ts
                                content.dataMessage.reaction.emoji = "👍"
                                payload = try content.dataMessage.reaction.serializedBytes()
                            } else {
                                content.dataMessage.delete.targetSentTimestamp = ts
                                payload = Data()
                            }
                            let change = PendingModifier(kind: kind, targetAuthor: peer, targetSentAt: ts,
                                                         context: context, payload: payload, storedAt: 500)
                            let applied = try MessageModifiers.apply(db, change, ourAci: me.aci, keepIfMissing: false)
                            if let applied { try #require(applied == ids[i]) }
                            let other = try Messenger.composerQuote(db, quoting: ids[1-i], conversationId: chats[1-i], ourAci: me.aci)
                            #expect(other?.text == "edit \(1-i)-300")
                            let result = "\(t != nil) \(applied != nil) \(q != nil)"
                            try #require(result == expected[mask], "\(kind) mask \(mask)")
                            return .rollback
                        }
                    }
                }
            }
        }
    }

    @Test func contactOrdering() async throws {
        let expected = try SystemOracle.replay((0..<256).map { "contact \($0)" }, mode: "incoming")
        try await LinkedClient.with { c in
            let ctx = StorageMergeContext(account: c.account, version: 8, isFirstSync: false,
                now: MessageStore.now(), messageQueueTime: 0, binaryServiceIds: false, sender: c.messenger.sender)
            try await c.database.pool.write { db in
                let identity = IdentityKeyPair.generate().identityKey.serialize()
                let replacement = IdentityKeyPair.generate().identityKey.serialize()
                for n in 0..<256 {
                    func flag(_ i: Int) -> Bool { n & (1 << i) != 0 }
                    let peer = UUID().uuidString.lowercased()
                    let id = try MessageStore.privateConversation(db, serviceId: peer)
                    try ProtocolStore.setIdentity(db, serviceId: peer, key: identity, verified: flag(2) ? .verified : .unverified)
                    try ConversationState.setBlocked(db, serviceId: peer, groupId: nil, flag(0))
                    try MessageStore.updateConversationJSON(db, conversationId: id) {
                        $0["profileSharing"] = flag(1)
                        $0["expireTimer"] = 77
                    }
                    var phone = Signalservice_ContactDetails()
                    phone.aci = peer
                    phone.name = "phone"
                    phone.expireTimer = 15
                    let decoded = try Signalservice_ContactDetails(serializedBytes: phone.serializedBytes() as Data)
                    var record = Signalservice_ContactRecord()
                    record.aci = peer
                    record.identityKey = flag(3) ? identity : replacement
                    record.blocked = flag(4)
                    record.whitelisted = flag(5)
                    record.identityState = flag(6) ? .verified : .unverified
                    if !flag(7) { try ContactSync.apply(db, [decoded]) }
                    _ = try StorageRecords.mergeContact(db, record, storageID: "contact-order-\(n)", ctx: ctx)
                    if flag(7) { try ContactSync.apply(db, [decoded]) }
                    let json = try #require(try StorageLocal.conversation(db, id: id)?.json)
                    let blocked = try BlockedList.serviceIds.blockedAt(db, peer).blocked
                    let sharing = json["profileSharing"] as? Bool == true
                    let trusted = try ProtocolStore.verifiedStatus(db, serviceId: peer) == .verified
                    let name = json["name"] as? String == "phone" ? 1 : 0
                    let timer = json["expireTimer"] as? Int ?? -1
                    let actual = "\(blocked) \(sharing) \(trusted) \(name) \(timer)"
                    try #require(actual == expected[n], "contact mask \(n)")
                }
            }
        }
    }

    @Test func checkpointMatrix() async throws {
        let expected = try SystemOracle.replay((0..<32).map { "resume \($0)" }, mode: "incoming")
        let me = LinkAndSyncUnitTests.account()
        let source = BackupFixture(ourAci: me.aci, aliceAci: UUID().uuidString.lowercased())
        let key = Data(repeating: 8, count: 32)
        let complete = try TemporaryFile(try source.archive(ephemeralKey: key))
        defer { complete.remove() }
        let partial = try TemporaryFile(try source.archive(ephemeralKey: key, omitAccount: true))
        defer { partial.remove() }
        let held = ["cdn":"2", "key":"fixture", "size":"84"]
        for mask in 0..<32 {
            let actual = mask & 4 == 0 ? held : ["cdn":"2", "key":"replacement", "size":"84"]
            let secret = (mask & 2 == 0 ? key : Data(count: 32)).base64EncodedString()
            let file = mask & 8 == 0 ? complete.url : partial.url
            let url = complete.url.deletingLastPathComponent().appendingPathComponent("\(mask).sqlite")
            let dbKey = SignalCrypto.randomBytes(32)
            let db = try SignalDatabase(url: url, key: dbKey)
            try await db.pool.write { db in
                var active = me
                if mask & 1 != 0 { active.deviceId += 1 }
                try active.save(db)
                try Items.set(db, LinkAndSync.archiveItem, actual)
                try Items.set(db, LinkAndSync.ephemeralKeyItem, secret)
            }
            let cancel = Mutex(false)
            do {
                _ = try await LinkAndSync.importArchive(file: file, ephemeralKey: key, account: me, database: db,
                    parser: InProcessMessageParser.withGzip(), checkpoint: held, isCanceled: { cancel.withLock { $0 } },
                    progress: { p in
                        if mask & 16 != 0, case .importing(let done, _) = p, done > 0 {
                            cancel.withLock { $0 = true }
                        }
                    })
                #expect(mask == 0)
            } catch is SupersededTransfer {
                #expect(mask & 7 != 0)
            } catch LinkAndSyncError.canceled {
                #expect(mask & 7 == 0 && mask & 16 != 0)
            } catch LinkAndSyncError.malformed {
                #expect(mask & 7 == 0 && mask & 8 != 0)
            }
            try db.pool.close()
            let reopened = try SignalDatabase(url: url, key: dbKey)
            defer { try? reopened.pool.close() }
            let result = try await reopened.pool.read { db in
                let pending = try Items.get(db, LinkAndSync.archiveItem, as: [String:String].self)
                let stored = try Items.get(db, LinkAndSync.ephemeralKeyItem, as: String.self)
                #expect(pending == (mask == 0 ? nil : actual))
                #expect(stored == (mask == 0 ? nil : secret))
                let rows = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages") ?? -1
                return "\(pending != nil) \(rows)"
            }
            #expect(result == expected[mask])
        }
    }

    @Test func restoreAfterExit() async throws {
        let me = LinkAndSyncUnitTests.account()
        let source = BackupFixture(ourAci: me.aci, aliceAci: UUID().uuidString.lowercased(), includeDeletionMarkers: true)
        let file = try TemporaryFile(try source.archive(ephemeralKey: Data(repeating: 8, count: 32)))
        defer { file.remove() }
        let archive = file.url
        let dbURL = archive.deletingLastPathComponent().appendingPathComponent("exit.sqlite")
        let dbKey = SignalCrypto.randomBytes(32)
        let checkpoint = ["cdn":"2", "key":"fixture"]
        let db = try SignalDatabase(url: dbURL, key: dbKey)
        try await db.pool.write { db in
            try me.save(db)
            try Items.set(db, LinkAndSync.archiveItem, checkpoint)
            try Items.set(db, LinkAndSync.ephemeralKeyItem, Data(repeating: 8, count: 32).base64EncodedString())
        }
        try db.pool.close()
        await #expect(processExitsWith: .exitCode(85)) { [dbURL = dbURL as URL, dbKey = dbKey as Data, archive = archive as URL] in
            let store = try SignalDatabase(url: dbURL, key: dbKey)
            guard let account = try await store.pool.read({ try Account.load($0) }) else { return }
            _ = try await LinkAndSync.importArchive(file: archive, ephemeralKey: Data(repeating: 8, count: 32),
                account: account, database: store, parser: InProcessMessageParser.withGzip(),
                checkpoint: ["cdn":"2","key":"fixture"], progress: { progress in
                    if case .importing(let done, let total) = progress, done > 0, done == total - 32 { _exit(85) }
                })
        }
        let resumed = try SignalDatabase(url: dbURL, key: dbKey)
        defer { try? resumed.pool.close() }
        try await resumed.pool.read { db throws in
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages") == 0)
            #expect(try Items.get(db, LinkAndSync.archiveItem, as: [String:String].self) == checkpoint)
            #expect(try Items.get(db, "backupMediaRootKey", as: String.self) == nil)
        }
        func retry() async throws -> BackupImportResult {
            try await LinkAndSync.importArchive(file: archive, ephemeralKey: Data(repeating: 8, count: 32),
                account: me, database: resumed, parser: InProcessMessageParser.withGzip(), checkpoint: checkpoint)
        }
        let restored = try await retry()
        #expect(restored.messages == 8)
        await #expect(throws: SupersededTransfer.self) { try await retry() }
        try await resumed.pool.read { db throws in
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages") == 8)
            for offset in [9101,9102] {
                let row = try #require(try Row.fetchOne(db, sql: """
                    SELECT body, json, isErased FROM messages WHERE sent_at = ?
                    """, arguments: [Int64(source.base) + Int64(offset)]))
                let json = try MessageStore.jsonObject(row["json"])
                #expect((row["body"] as String?) == nil && json["body"] == nil)
                #expect(row["isErased"] as Bool? == true && json["deletedForEveryone"] as? Bool == true)
                #expect((json["deletedForEveryoneByAdminAci"] as? String) == (offset == 9102 ? source.aliceAci : nil))
            }
            #expect(try Items.get(db, LinkAndSync.archiveItem, as: [String:String].self) == nil)
        }
    }

    @Test func cumulativeRecords() throws {
        let cap = MessageParserLimits.maxBackupRecords
        let inputs = [0,1,cap/2,cap-1,cap,cap+1,Int.max]
        let cases = inputs.flatMap { used in inputs.map { (used,$0) } }
        let answers = try SystemOracle.replay(cases.map { "count \($0.0) \($0.1)" }, mode: "incoming")
        for (i,(used,adding)) in cases.enumerated() {
            let result = try? LinkAndSync.countRecords(used, adding: adding)
            #expect((result.map(String.init) ?? "none") == answers[i])
        }
        #expect(throws: LinkAndSyncError.self) { try LinkAndSync.countRecords(-1, adding: 1) }
        #expect(throws: LinkAndSyncError.self) { try LinkAndSync.countRecords(1, adding: -1) }
    }

    @Test func concurrentReservations() async throws {
        let file = try TemporaryFile(Data())
        defer { file.remove() }
        let url = file.url.deletingLastPathComponent().appendingPathComponent("budget.sqlite")
        let key = SignalCrypto.randomBytes(32)
        let store = try SignalDatabase(url: url, key: key)
        let attachment = MessageAttachment(contentType: "application/octet-stream", size: 512)
        let id = try await store.pool.write { db in
            let peer = UUID().uuidString.lowercased()
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            return try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "",
                sentAt: 100, source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: 100, unidentified: false))
        }
        @Sendable func job(_ i: Int) -> AttachmentDownloadJob {
            AttachmentDownloadJob(messageId: id, attachmentType: .attachment, signature: "fixture-\(i)",
                receivedAt: 100, sentAt: 100, attachment: attachment)
        }
        let cost = Int64(job(0).ciphertextSize)
        let cap = ResourceAccounting.automaticLimit
        try await store.pool.write { db in
            // Charge actual inbox and UTF-8 job bytes. Leave exactly eight reservations.
            try db.execute(sql: "INSERT INTO jobs(id,queueType,timestamp,data) VALUES ('x','fixture',1,'é')")
            try db.execute(sql: """
                INSERT INTO unprocessed(id,type,timestamp,attempts,receivedAtCounter,urgent,story,
                    serverGuid,serverTimestamp,isEncrypted,content,messageAgeSec,destinationServiceId)
                VALUES ('u',1,1,0,1,1,0,'g',1,1,?,0,'local')
                """, arguments: [Data(count: 67)])
            let committed = try #require(try Int64.fetchOne(db, sql: "SELECT SUM(bytes) FROM serein_resourceBytes"))
            #expect(committed == 69)
            try db.execute(sql: "INSERT INTO serein_exportStages VALUES ('stage','root',1,2,?)",
                           arguments: [cap - committed - 8 * cost])
        }
        let trace = try SystemOracle.replay((0...8).map { "charge \(cap) \(cap - Int64(8-$0)*cost) \(cost)" },
                                            mode: "incoming")
        let counts = try await withThrowingTaskGroup(of: Int?.self, returning: [Int].self) { group in
            for i in 0..<32 {
                group.addTask {
                    try await store.pool.write { db -> Int? in
                        guard try AttachmentDownloads.hasAutomaticCapacity(db, for: attachment) else { return nil }
                        try AttachmentDownloads.add(db, job(i))
                        return try AttachmentDownloads.count(db)
                    }
                }
            }
            var counts = [Int]()
            for try await n in group { if let n { counts.append(n) } }
            return counts.sorted()
        }
        #expect(counts == Array(1...8))
        for i in counts { #expect(String(cap - Int64(8-i)*cost) == trace[i-1]) }
        #expect(trace[8] == String(cap))
        try store.pool.close()
        let reopened = try SignalDatabase(url: url, key: key)
        defer { try? reopened.pool.close() }
        try await reopened.pool.write { db throws in
            #expect(try AttachmentDownloads.count(db) == 8)
            #expect(try !AttachmentDownloads.hasAutomaticCapacity(db, for: attachment))
            try db.inSavepoint {
                try db.execute(sql: "DELETE FROM attachment_downloads")
                #expect(try AttachmentDownloads.hasAutomaticCapacity(db, for: attachment))
                return .rollback
            }
            #expect(try !AttachmentDownloads.hasAutomaticCapacity(db, for: attachment))
            try db.execute(sql: "DELETE FROM serein_exportStages")
            #expect(try AttachmentDownloads.hasAutomaticCapacity(db, for: attachment))
        }
    }

    @Test func linkDevicePlan() throws {
        let peers = (0..<2).map { _ in UUID().uuidString.lowercased() }
        let expected = try SystemOracle.replay((0..<128).map { "link \($0)" }, mode: "incoming")
        for n in 0..<128 {
            let order = n & 64 == 0 ? peers : Array(peers.reversed())
            var results = [String:[UInt32]]()
            for p in peers.indices {
                results[peers[p]] = [1,2,3].filter { n & (1 << (3*p + Int($0) - 1)) != 0 }
            }
            do {
                let plan = try GroupSender.callLinkAudience(order, distributed: results)
                #expect(plan.peers == order)
                let addresses = try plan.addresses().map { address in
                    let i = try #require(peers.firstIndex(of: address.name))
                    return String(10*i + Int(address.deviceId))
                }
                #expect(addresses.joined(separator: ",") == expected[n])
            } catch CallingError.noRecipient {
                #expect(expected[n] == "none")
            }
        }
        let only = [peers[0]: [UInt32(1)]]
        for request in [peers, [peers[1]], [peers[0],peers[0]], []] {
            #expect(throws: CallingError.self) { try GroupSender.callLinkAudience(request, distributed: only) }
        }
    }
}
