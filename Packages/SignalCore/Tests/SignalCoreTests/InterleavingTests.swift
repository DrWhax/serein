import Foundation
import PolicyCore
import GRDB
import LibSignalClient
import SignalProtos
import Testing
@testable import SignalCore

private struct Observations {
    var inputs: [String] = []
    var outputs: [String] = []

    mutating func add(_ input: String, _ output: String) {
        inputs.append(input)
        outputs.append(output)
    }

    func check(mode: String = "interleaving") throws {
        let expected = try SystemOracle.replay(inputs, mode: mode)
        try #require(!inputs.isEmpty && outputs.count == expected.count)
        for i in inputs.indices { #expect(outputs[i] == expected[i], "\(inputs[i])") }
    }
}

@Suite(.serialized, .enabled(if: SystemOracle.available, "build the oracle: Tools/verify-system.sh"))
struct InterleavingTests {
    @Test func generatedDecisions() throws {
        var results = Observations()
        for mask in 0..<32 {
            let b = (0..<5).map { mask & (1 << $0) != 0 }
            let fields = b.map { $0 ? "1" : "0" }
            if mask < 4 {
                results.add("acceptsTimer " + fields.prefix(2).joined(separator: " "),
                            VerifiedPolicy.acceptsTimer(present: b[0], current: b[1]) ? "1" : "0")
                results.add("storageSharing " + fields.prefix(2).joined(separator: " "),
                            VerifiedPolicy.storageSharing(blocked: b[0], whitelisted: b[1]) ? "1" : "0")
            }
            if mask < 16 {
                let args = fields.prefix(4).joined(separator: " ")
                results.add("resend " + args, VerifiedPolicy.resend(blocked: b[0], unchanged: b[1], includesRequester: b[2], covered: b[3]) ? "1" : "0")
                results.add("viewOnce " + args, VerifiedPolicy.viewOnce(marked: b[0], erased: b[1], viewed: b[2], deleted: b[3]) ? "1" : "0")
                results.add("attachment " + args, VerifiedPolicy.attachment(slot: b[0], validBytes: b[1], validCost: b[2], fitsBytes: b[3]) ? "1" : "0")
            }
            results.add("mayPost " + fields.joined(separator: " "),
                        VerifiedPolicy.mayPost(ours: b[0], sender: b[1], terminated: b[2], announcements: b[3], admin: b[4]) ? "1" : "0")
            results.add("profile " + fields.joined(separator: " "),
                        VerifiedPolicy.profile(owner: b[0], key: b[1], sharing: b[2], blocked: b[3], hidden: b[4]) ? "1" : "0")
        }
        try #require(results.inputs.count == 120)
        try results.check(mode: "policy")
    }

    @Test func timerSchedules() async throws {
        let (database, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        let results = try await database.pool.write { db in
            var results = Observations()
            let peer = UUID().uuidString.lowercased()
            let id = try MessageStore.privateConversation(db, serviceId: peer)
            for v: UInt32 in [1, 2, 7, .max] {
                for w: UInt32 in [0, 1, 2, 7, 8, .max] {
                    for d: UInt32 in [0, 60, 90] {
                        for kind in 0...4 {
                            try MessageStore.updateConversationJSON(db, conversationId: id) {
                                $0["expireTimerVersion"] = v
                                $0["expireTimer"] = 60
                            }
                            switch kind {
                            case 1:
                                try BackupImporter.writeConversation(db, ["id": id, "type": "private", "serviceId": peer,
                                    "expireTimerVersion": w, "expireTimer": d])
                            case 2:
                                _ = try ConversationState.setLocalTimer(db, conversationId: id, seconds: d, ourAci: peer, timestamp: 1)
                            default:
                                try ConversationState.applyIncomingTimer(db, conversationId: id, seconds: d, version: w, from: peer,
                                                                         sentAt: 1, isGroup: kind == 3, isUpdate: kind == 4)
                            }
                            let t = try ConversationState.timer(db, conversationId: id)
                            results.add("timer \(v) 60 \(kind) \(w) \(d)", "\(t.version) \(t.seconds ?? 0)")
                        }
                    }
                }
            }
            // Two devices receive the same versioned updates in different orders.
            for versions: [UInt32] in [[1, 3, 2, 8, 1, 8, 0], [8, 0, 7, 3, 2, 8, 1]] {
                let chat = try MessageStore.privateConversation(db, serviceId: UUID().uuidString.lowercased())
                for version in versions {
                    try ConversationState.applyIncomingTimer(db, conversationId: chat, seconds: version == 8 ? 90 : 0,
                        version: version, from: peer, sentAt: 1, isGroup: false, isUpdate: false)
                }
                let t = try ConversationState.timer(db, conversationId: chat)
                #expect(t.version == 8 && t.seconds == 90)
            }
            return results
        }
        try results.check()
    }

    @Test func delayedBlockSnapshots() async throws {
        try await LinkedClient.with { c in
            let observations = try await c.database.pool.write { db in
                var results = Observations()
                let d = MessageReceiver.Decrypted(sender: c.account.aci, senderDevice: 1, content: .init(), sealed: true)
                for mask in 0..<8 {
                    let pending = mask & 1, blocked = (mask >> 1) & 1, incoming = (mask >> 2) & 1
                    let peer = UUID().uuidString.lowercased()
                    let id = try MessageStore.privateConversation(db, serviceId: peer)
                    try ConversationState.setBlocked(db, serviceId: peer, groupId: nil, blocked == 1)
                    try MessageStore.updateConversationJSON(db, conversationId: id) {
                        $0["needsStorageServiceSync"] = pending == 1
                        $0["profileSharing"] = blocked == 0
                    }
                    var sync = Signalservice_SyncMessage(), snapshot = Signalservice_SyncMessage.Blocked()
                    if incoming == 1 { snapshot.acis = [peer] }
                    sync.blocked = snapshot
                    for _ in 0..<2 {
                        _ = try c.receiver.handleSyncMessage(sync, d, db)
                        let actual = try BlockedList.contains(db, contact: peer)
                        results.add("block \(blocked) 1 \(incoming)", actual ? "1" : "0")
                    }
                    if pending == 1 && blocked == 1 {
                        var accept = Signalservice_SyncMessage.MessageRequestResponse()
                        accept.type = .accept
                        accept.threadAciBinary = try #require(StorageLocal.uuidBytes(peer))
                        sync.messageRequestResponse = accept
                        _ = try c.receiver.handleSyncMessage(sync, d, db)
                        #expect(try !BlockedList.contains(db, contact: peer))
                        #expect(try MessageSender.mayShareProfile(db, peer: peer))
                    }
                }
                return results
            }
            try observations.check()
        }
    }

    @Test func profileAndRevocation() async throws {
        try await LinkedClient.with { c in
            let sender = c.messenger.sender, peer = c.aliceAci
            let key = try #require(c.account.profileKey)
            let identity = IdentityKeyPair.generate().identityKey.serialize()
            let (chat, message) = try await c.database.pool.write { db in
                let chat = try MessageStore.privateConversation(db, serviceId: peer)
                try MessageStore.setProfileSharing(db, conversationId: chat)
                try ProtocolStore.setIdentity(db, serviceId: peer, key: identity, verified: .verified)
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "outgoing", body: "held", sentAt: 7,
                    source: nil, sourceDevice: nil, serverGuid: nil, serverTimestamp: nil, unidentified: false))
                return (chat, id)
            }
            var results = Observations()
            for kind in 0..<4 {
                var content = Signalservice_Content()
                switch kind {
                case 0: content.dataMessage.body = "ordinary"
                case 1: content.dataMessage.reaction.emoji = "👍"
                case 2: content.editMessage.dataMessage.body = "edit"
                default: content.storyMessage.textAttachment.text = "story"
                }
                if kind == 2 { content.editMessage.dataMessage.profileKey = key }
                else if kind == 3 { content.storyMessage.profileKey = key }
                else { content.dataMessage.profileKey = key }
                let payload = OutgoingPayload(content: content, timestamp: 7)
                let allowed = try await sender.preparingProfile(payload, to: peer)
                #expect(allowed.attachedProfileKey == key)
                let held = sender.authorization(to: peer, groupId: Data(), messageIds: [message], encryptedIdentity: identity,
                                                profileKey: allowed.attachedProfileKey)
                try held()
                try await c.database.pool.write { db in
                    try MessageStore.updateConversationJSON(db, conversationId: chat) { $0["profileSharing"] = false }
                }
                #expect(throws: (any Error).self) { try held() }
                let stripped = try await sender.preparingProfile(payload, to: peer)
                #expect(stripped.attachedProfileKey == nil)
                try await c.database.pool.write { try MessageStore.setProfileSharing($0, conversationId: chat) }
            }
            let held = sender.authorization(to: peer, groupId: Data(), messageIds: [message], encryptedIdentity: identity, profileKey: key)
            let other = IdentityKeyPair.generate().identityKey.serialize()
            for mask in 0..<32 {
                let b = (0..<5).map { (mask >> $0) & 1 }
                try await c.database.pool.write { db in
                    try ConversationState.setBlocked(db, serviceId: peer, groupId: nil, b[1] == 1)
                    try MessageStore.updateConversationJSON(db, conversationId: chat) {
                        $0["profileSharing"] = b[0] == 1
                        $0["removalStage"] = b[2] == 1 ? "justNotification" : nil
                    }
                    try ProtocolStore.setIdentity(db, serviceId: peer, key: b[3] == 1 ? identity : other, verified: .verified)
                    try MessageStore.updateJSON(db, messageId: message) { $0["isErased"] = b[4] == 0 }
                }
                let outcome = (try? held()) != nil
                results.add("send 1 1 \(b[0]) \(b[1]) \(b[2]) \(b[3]) 1 \(b[4])", outcome ? "1" : "0")
            }
            try results.check()
        }
    }

    @Test func desktopStorageMerge() async throws {
        struct Reference: Decodable { let tag: String; let rows: [[Int]] }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../")
        let reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: root.appendingPathComponent("Verification/System/storage-merge.json")))
        let pin = try String(contentsOf: root.appendingPathComponent("Tools/upstream-desktop.txt"), encoding: .utf8)
        try #require(reference.tag == pin.trimmingCharacters(in: .whitespacesAndNewlines) && reference.rows.count == 16)
        try await LinkedClient.with { c in
            let ctx = StorageMergeContext(account: c.account, version: 9, isFirstSync: false, now: MessageStore.now(),
                                          messageQueueTime: 0, binaryServiceIds: false, sender: c.messenger.sender)
            let keys = try GroupKeys.generate()
            let cases = try await c.database.pool.write { db throws -> Observations in
                var cases = Observations()
                let groupChat = try GroupStore.conversation(db, keys: keys).conversationId
                let peer = UUID().uuidString.lowercased()
                let contactChat = try MessageStore.privateConversation(db, serviceId: peer)
                let future = 4_102_444_800_000
                for incoming in 0..<16 {
                    var group = Signalservice_GroupV2Record()
                    group.masterKey = keys.masterKey
                    group.blocked = incoming & 1 != 0
                    group.whitelisted = incoming & 2 != 0
                    group.archived = incoming & 4 != 0
                    group.mutedUntilTimestamp = incoming & 8 == 0 ? 0 : UInt64(future)
                    for index in 0..<64 {
                        let local = index % 32
                        let isGroup = index < 32
                        let chat = isGroup ? groupChat : contactChat
                        let list: BlockedList = isGroup ? .groups : .serviceIds
                        let id = isGroup ? keys.groupIdBase64 : peer
                        let mute = local & 8 == 0 ? 0 : future
                        try list.set(db, id, blocked: local & 1 != 0)
                        try MessageStore.updateConversationJSON(db, conversationId: chat) {
                            $0["profileSharing"] = local & 2 != 0
                            $0["isArchived"] = local & 4 != 0
                            $0["muteExpiresAt"] = mute
                            $0["needsStorageServiceSync"] = local & 16 != 0
                            $0["messageRequestResponseType"] = 5
                        }
                        if isGroup {
                            _ = try StorageRecords.mergeGroupV2(db, group, storageID: "group", ctx: ctx)
                        } else {
                            var contact = Signalservice_ContactRecord()
                            contact.aci = peer
                            contact.blocked = group.blocked
                            contact.whitelisted = group.whitelisted
                            contact.archived = group.archived
                            contact.mutedUntilTimestamp = group.mutedUntilTimestamp
                            _ = try StorageRecords.mergeContact(db, contact, storageID: "contact", ctx: ctx)
                        }
                        let json = try #require(try StorageLocal.conversation(db, id: chat)?.json)
                        let blocked = try list.blockedAt(db, id).blocked
                        let row = [blocked ? 1 : 0, try #require(json["profileSharing"] as? Bool) ? 1 : 0,
                                   try #require(json["isArchived"] as? Bool) ? 1 : 0, json["muteExpiresAt"] as? Int ?? 0,
                                   try #require(json["needsStorageServiceSync"] as? Bool) ? 1 : 0,
                                   try #require(json["messageRequestResponseType"] as? Int)]
                        try #require(row == reference.rows[incoming], "group \(isGroup) local \(local) incoming \(incoming)")
                        let inputs = [local >> 4, local & 1, (local >> 1) & 1, (local >> 2) & 1, mute,
                                      incoming & 1, (incoming >> 1) & 1, (incoming >> 2) & 1, Int(group.mutedUntilTimestamp)]
                        cases.add("merge " + inputs.map(String.init).joined(separator: " "), row.prefix(5).map(String.init).joined(separator: " "))
                    }
                }
                return cases
            }
            try #require(cases.inputs.count == 1024)
            try cases.check()
        }
    }

    @Test func blockSnapshotFormats() async throws {
        let (database, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        try await database.pool.write { db throws -> Void in
            let peer = UUID().uuidString.lowercased()
            let group = Data(repeating: 7, count: 32)
            try BlockedList.serviceIds.set(db, peer, blocked: true, at: 71)
            try BlockedList.numbers.set(db, "+15551234567", blocked: true, at: 72)
            try BlockedList.groups.set(db, group.base64EncodedString(), blocked: true, at: 73)
            var both = try BlockedList.syncMessage(db)
            #expect(both.acisBinary.count == 1 && both.numbers.count == 1 && both.groupIds == [group])
            #expect(both.blockedAcis.first?.timestamp == 71 && both.blockedE164S.first?.timestamp == 72)
            #expect(both.blockedGroups.first?.timestamp == 73)
            both.blockedAcis = []
            both.blockedGroups[0].timestamp = 99
            let modern = try BlockedList.snapshot(db, both)
            #expect(modern.acis.isEmpty && modern.groups.first?.blockedAt == 99)
            var legacy = Signalservice_SyncMessage.Blocked()
            legacy.groupIds = [group, Data(count: 3)]
            let prior = try BlockedList.snapshot(db, legacy)
            #expect(prior.acis.first?.id == peer && prior.acis.first?.blockedAt == 71)
            #expect(prior.groups.count == 1 && prior.groups.first?.blockedAt == 73)
            let empty = try BlockedList.snapshot(db, .init())
            #expect(empty.acis.isEmpty && empty.groups.isEmpty && empty.numbers.isEmpty)
        }
    }

    @Test func erasedCopies() async throws {
        let (database, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        let results = try await database.pool.write { db in
            let me = LinkAndSyncUnitTests.account()
            try me.save(db)
            var results = Observations()
            for include in 0...1 {
                let peer = UUID().uuidString.lowercased()
                let chat = try MessageStore.privateConversation(db, serviceId: peer)
                let source = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "searchneedle", sentAt: 42,
                    source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
                try MessageStore.updateConversationJSON(db, conversationId: chat) { $0["quotedMessageId"] = source; $0["draft"] = "keep me" }
                let reply = try MessageStore.insert(db, .init(conversationId: chat, type: "outgoing", body: "reply", sentAt: 43,
                    source: nil, sourceDevice: nil, serverGuid: nil, serverTimestamp: nil, unidentified: false,
                    extra: ["quote": ["authorAci": peer, "id": 42, "text": "searchneedle"]]))
                if include == 1 {
                    var a = MessageAttachment(contentType: "image/png", size: 100)
                    a.path = "test-thumbnail"
                    try MessageAttachments.upsert(db, .init(messageId: reply, type: .quote, order: 0),
                                                  conversationId: chat, sentAt: 43, receivedAt: 43, messageType: "outgoing", a)
                    try db.execute(sql: "UPDATE message_attachments SET thumbnailSize = 10 WHERE messageId = ?", arguments: [reply])
                    #expect(try !ResourceAccounting.allowsAutomatic(db, queued: 4, adding: 1, limit: 114))
                    #expect(try ResourceAccounting.allowsAutomatic(db, queued: 4, adding: 1, limit: 115))
                }
                _ = try SendLog.record(db, timestamp: 43, contentHint: 0, proto: Data([1]), urgent: false,
                                       recipient: peer, devices: [1], messageIds: [reply], now: 43)
                #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages_fts WHERE messages_fts MATCH 'searchneedle'") == 1)
                try MessageModifiers.erase(db, source)
                try MessageModifiers.erase(db, source)
                #expect(try NotificationPolicy.pending(db, messageId: source, ourAci: me.aci) == nil)
                #expect(try String.fetchOne(db, sql: "SELECT json_extract(json,'$.draft') FROM conversations WHERE id = ?", arguments: [chat]) == "keep me")
                let visible = try Int.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM messages_fts WHERE messages_fts MATCH 'searchneedle')
                    OR EXISTS(SELECT 1 FROM conversations WHERE json_extract(json,'$.quotedMessageId') IS NOT NULL)
                    OR EXISTS(SELECT 1 FROM messages WHERE body = 'searchneedle' OR json_extract(json,'$.quote') IS NOT NULL)
                    OR EXISTS(SELECT 1 FROM message_attachments)
                    OR EXISTS(SELECT 1 FROM sendLogPayloads)
                    """)
                let pending = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM serein_pendingFileDeletes")
                results.add("erase \(include)", "\(visible ?? -1)\(pending ?? -1)")
            }
            return results
        }
        try results.check()
    }

    @Test func memberGrantExpires() async throws {
        try await LinkedClient.with { c in
            let group = try GroupKeys.generate(), peer = c.aliceAci, account = c.account
            let key = try #require(account.profileKey)
            let id = try await c.database.pool.write { db in
                let stored = try GroupStore.conversation(db, keys: group)
                var state = GroupV2State()
                state.membersV2 = [account.aci, peer].map { GroupMember(aci: $0, role: GroupRole.default, joinedAtVersion: 0) }
                try GroupStore.save(db, conversationId: stored.conversationId, state: state, ourAci: account.aci)
                try MessageStore.setProfileSharing(db, conversationId: stored.conversationId)
                return stored.conversationId
            }
            let sender = c.messenger.sender
            let held = sender.authorization(to: peer, groupId: group.groupId, messageIds: [], groupUpdate: true, profileKey: key)
            try held()
            try await c.database.pool.write { db in
                var state = try #require(try GroupStore.load(db, conversationId: id)?.state)
                state.revision += 1
                state.membersV2.removeAll { $0.aci == peer }
                try GroupStore.save(db, conversationId: id, state: state, ourAci: account.aci)
            }
            #expect(throws: SendError.self) { try held() }
            try sender.authorization(to: peer, groupId: group.groupId, messageIds: [], groupUpdate: true)()
            #expect(throws: SendError.self) { try sender.authorization(to: peer, groupId: group.groupId, messageIds: [])() }
        }
    }

    @Test func exportCrashRecovery() async throws {
        let parent = try TemporaryFile(Data())
        defer { parent.remove() }
        let root = parent.url.deletingLastPathComponent()
        let dbURL = root.appendingPathComponent("db.sqlite"), key = SignalCrypto.randomBytes(32)
        await #expect(processExitsWith: .exitCode(83)) { [root = root as URL, dbURL = dbURL as URL, key = key as Data] in
            let db = try SignalDatabase(url: dbURL, key: key)
            let interrupted = try PlaintextExport.Stage(parent: root)
            try db.pool.write { try interrupted.register($0, bytes: 123) }
            try Data("plaintext".utf8).write(to: interrupted.dir.appendingPathComponent("main.jsonl"))
            withExtendedLifetime(interrupted) { _exit(83) }
        }
        let fm = FileManager.default
        func stages() throws -> [String] { try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".serein-export-") } }
        try #require(try stages().count == 1)
        let db = try SignalDatabase(url: dbURL, key: key)
        #expect(try stages().isEmpty)
        let temporary = "SELECT bytes FROM serein_resourceBytes WHERE kind = 'temporary'"
        #expect(try await db.pool.read { try Int64.fetchOne($0, sql: temporary) } == 0)
        let live = try PlaintextExport.Stage(parent: root)
        let replaced = try PlaintextExport.Stage(parent: root)
        enum Interrupted: Error { case rollback }
        await #expect(throws: Interrupted.rollback) {
            try await db.pool.write { d -> Void in
                try live.register(d, bytes: 100)
                #expect(try Int64.fetchOne(d, sql: temporary) == 100)
                throw Interrupted.rollback
            }
        }
        #expect(try await db.pool.read { try Int64.fetchOne($0, sql: temporary) } == 0)
        try await db.pool.write { d in
            try live.register(d, bytes: 100)
            try replaced.register(d, bytes: 200)
        }
        try replaced.lease.close()
        try fm.moveItem(at: replaced.dir, to: root.appendingPathComponent("published"))
        try fm.createDirectory(at: replaced.dir, withIntermediateDirectories: false)
        let reopen = try SignalDatabase(url: dbURL, key: key)
        #expect(try await reopen.pool.read { try Int64.fetchOne($0, sql: temporary) } == 300)
        var results = Observations()
        results.add("reap 1 1", fm.fileExists(atPath: live.dir.path) ? "0" : "1")
        results.add("reap 0 0", fm.fileExists(atPath: replaced.dir.path) ? "0" : "1")
        try live.lease.close()
        try await reopen.pool.write { db in try PlaintextExport.recoverInterrupted(db) }
        // The unresolved directory keeps its reservation until ownership is known.
        #expect(try await reopen.pool.read { try Int64.fetchOne($0, sql: temporary) } == 200)
        results.add("reap 0 1", fm.fileExists(atPath: live.dir.path) ? "0" : "1")
        #expect(fm.fileExists(atPath: root.appendingPathComponent("published").path))
        try results.check()
    }

    @Test func combinedBudget() throws {
        var results = Observations()
        for cap: Int64 in [0, 50, 100, .max] {
            for cost: Int64 in [0, 49, 50, 51, .max] {
                let ok = ResourceAccounting.fits([5, 25, 10, 10, cost], limit: cap)
                results.add("budget \(cap) 5 25 10 10 \(cost)", ok ? "1" : "0")
            }
        }
        #expect(!ResourceAccounting.fits([0,-1]))
        try results.check()
    }
}
