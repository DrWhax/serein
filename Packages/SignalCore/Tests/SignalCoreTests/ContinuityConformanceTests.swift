import Foundation
import GRDB
import LibSignalClient
import MessageParsing
import SignalProtos
import Synchronization
import Testing
@testable import SignalCore

private func bit(_ b: Bool) -> String { b ? "1" : "0" }

private struct Cases {
    var lines: [String] = []
    var observed: [String] = []

    mutating func add(_ line: String, _ result: String) {
        lines.append(line)
        observed.append(result)
    }

    func check() throws {
        let expected = try SystemOracle.replay(lines, mode: "continuity")
        try #require(!lines.isEmpty && expected.count == lines.count)
        for i in lines.indices {
            #expect(observed[i] == expected[i], "\(lines[i])")
        }
    }
}

@Suite(.serialized, .enabled(if: SystemOracle.available, "build with Tools/verify-system.sh"))
struct ContinuityConformanceTests {
    @Test func restoreAtCommit() async throws {
        let account = LinkAndSyncUnitTests.account(), key = Data(repeating: 8, count: 32)
        let fixture = BackupFixture(ourAci: account.aci, aliceAci: UUID().uuidString.lowercased())
        let archive = try fixture.archive(ephemeralKey: key)
        let file = try TemporaryFile(archive)
        defer { file.remove() }
        let checkpoint = ["key": "test", "cdn": "2", "size": String(archive.count)]
        let url = file.url.deletingLastPathComponent().appendingPathComponent("store.sqlite")
        let databaseKey = SignalCrypto.randomBytes(32)
        var cases = Cases()
        for step in ["device", "secret", "archive", "integrity", "missing", "cancel", "success", "replay"] {
            let store = try SignalDatabase(url: url, key: databaseKey)
            if step != "replay" {
                try await store.pool.write { db in
                    var live = account
                    if step == "device" { live.deviceId += 1 }
                    try live.save(db)
                    try Items.set(db, LinkAndSync.ephemeralKeyItem, (step == "secret" ? Data(count: 32) : key).base64EncodedString())
                    try Items.set(db, LinkAndSync.archiveItem, step == "archive" ? ["key": "other"] : checkpoint)
                }
            }
            var bytes = step == "missing" ? try fixture.archive(ephemeralKey: key, omitAccount: true) : archive
            if step == "integrity" { bytes[0] ^= 1 }
            try bytes.write(to: file.url)
            let cancel = Mutex(false)
            do {
                _ = try await LinkAndSync.importArchive(file: file.url, ephemeralKey: key, account: account, database: store,
                    parser: InProcessMessageParser.withGzip(), checkpoint: checkpoint, isCanceled: { cancel.withLock { $0 } },
                    progress: { p in
                        if step == "cancel", case .importing(let done, let total) = p, done == total - 32 {
                            cancel.withLock { $0 = true }
                        }
                    })
                #expect(step == "success")
            } catch {
                #expect(step != "success", "\(error)")
                if step == "cancel" { #expect(error as? LinkAndSyncError == .canceled && cancel.withLock { $0 }) }
            }
            try store.pool.close()
            let reopened = try SignalDatabase(url: url, key: databaseKey)
            let result = try await reopened.pool.read { db in
                let n = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages") ?? -1
                let pending = try Items.get(db, LinkAndSync.ephemeralKeyItem, as: String.self) != nil
                let location = try Items.get(db, LinkAndSync.archiveItem, as: [String: String].self)
                #expect(pending == (location != nil))
                if pending {
                    #expect(try Items.get(db, "backupMediaRootKey", as: String.self) == nil)
                    #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversations") == 0)
                }
                return "\(n) \(bit(pending))"
            }
            try reopened.pool.close()
            if step == "replay" { #expect(result == "6 0"); continue }
            cases.add("restore \(bit(step != "device")) \(bit(step != "secret" && step != "archive")) \(bit(step != "integrity")) \(bit(step != "missing")) \(bit(step == "cancel")) 1", result)
        }
        try cases.check()
    }

    @Test func linkHoldsDelivery() async throws {
        try await LinkedClient.with { c in
            let chat = try #require(await c.socket.authenticated)
            let listener = HoldingListener()
            let receipts = Mutex(0)
            for index in 1...3 {
                listener.chatConnection(chat, didReceiveIncomingMessage: Data([UInt8(index)]),
                                        serverDeliveryTimestamp: UInt64(index), sendAck: { receipts.withLock { $0 += 1 } })
            }
            listener.chatConnectionDidReceiveQueueEmpty(chat)
            #expect(receipts.withLock { $0 } == 0)
        }
    }

    @Test func storageConflicts() async throws {
        try await LinkedClient.with { c in
            let ctx = StorageMergeContext(account: c.account, version: 8, isFirstSync: false, now: MessageStore.now(),
                                          messageQueueTime: 0, binaryServiceIds: false, sender: c.messenger.sender)
            let cases = try await c.database.pool.write { db in
                var cases = Cases()
                let key = try StorageService.storageKey(db)
                try Items.set(db, "manifestVersion", UInt64(7))
                var replacement = c.account
                replacement.deviceId += 1
                try replacement.save(db)
                let staleOwner = (try? c.storage.checkManifestBase(db, key: key, version: 7)) != nil
                cases.add("base 0 1 7", bit(staleOwner))
                try c.account.save(db)
                for v in [7, 8] {
                    try Items.set(db, "manifestVersion", UInt64(v))
                    for k in [key, Data(count: 32)] {
                        let accepted = (try? c.storage.checkManifestBase(db, key: k, version: 7)) != nil
                        cases.add("base 1 \(bit(k == key)) \(v)", bit(accepted))
                    }
                }
                for mask in 0..<128 {
                    let bits = (0..<7).map { mask & (1 << $0) != 0 }
                    let peer = UUID().uuidString.lowercased()
                    let id = try MessageStore.privateConversation(db, serviceId: peer)
                    let identity = IdentityKeyPair.generate().identityKey.serialize()
                    try ProtocolStore.setIdentity(db, serviceId: peer, key: identity, verified: bits[3] ? .verified : .unverified)
                    try ConversationState.setBlocked(db, serviceId: peer, groupId: nil, bits[1])
                    try MessageStore.updateConversationJSON(db, conversationId: id) {
                        $0["needsStorageServiceSync"] = bits[0]
                        $0["profileSharing"] = bits[2]
                    }
                    var contact = Signalservice_ContactRecord()
                    contact.aci = peer
                    contact.identityKey = bits[0] ? identity : IdentityKeyPair.generate().identityKey.serialize()
                    contact.blocked = bits[4]
                    contact.whitelisted = bits[5]
                    contact.identityState = bits[6] ? .verified : .unverified
                    _ = try StorageRecords.mergeContact(db, contact, storageID: "fixture-\(mask)", ctx: ctx)
                    let blocked = try BlockedList.serviceIds.blockedAt(db, peer).blocked
                    let sharing = try StorageLocal.conversation(db, id: id)?.json["profileSharing"] as? Bool == true
                    let trust = try ProtocolStore.verifiedStatus(db, serviceId: peer) == .verified
                    cases.add("contact " + bits.map(bit).joined(separator: " "), bit(blocked) + bit(sharing) + bit(trust))
                }
                return cases
            }
            try cases.check()
        }
    }

    @Test func profileResultAfterRotation() async throws {
        try await LinkedClient.with { c in
            let peer = UUID().uuidString.lowercased(), first = Data(repeating: 1, count: 32), second = Data(repeating: 2, count: 32)
            try await c.database.pool.write { db in
                _ = try MessageStore.setProfileKey(db, serviceId: peer, first)
                try c.profiles.checkProfileResult(db, serviceId: peer, key: first)
                _ = try MessageStore.setProfileKey(db, serviceId: peer, second)
                #expect(throws: ProfileError.self) { try c.profiles.checkProfileResult(db, serviceId: peer, key: first) }
                try c.profiles.checkProfileResult(db, serviceId: peer, key: second)
                try ConversationState.setBlocked(db, serviceId: peer, groupId: nil, true)
                #expect(throws: ProfileError.self) { try c.profiles.checkProfileResult(db, serviceId: peer, key: second) }
            }
        }
    }

    @Test func rosterTransitions() throws {
        let peer = "peer", me = "admin"
        var cases = Cases()
        for role in 0...3 {
            for version in 6...9 {
                for op in 0...4 {
                    var state = GroupV2State()
                    state.revision = 7
                    let invite = GroupPendingMember(serviceId: peer, addedByUserId: me, timestamp: 1, role: GroupRole.default)
                    if role == 1 { state.pendingMembersV2 = [invite] }
                    if role >= 2 { state.membersV2 = [GroupMember(aci: peer, role: role - 1, joinedAtVersion: 1)] }
                    var change = DecryptedGroupActions(sourceServiceId: me, version: version)
                    switch op {
                    case 0: change.addMembersPendingProfileKey = [invite]
                    case 1: change.promoteMembersPendingProfileKey = [.init(aci: peer, pni: nil, profileKey: Data(count: 32))]
                    case 2, 3: change.modifyMemberRoles = [(peer, op == 2 ? GroupRole.administrator : GroupRole.default)]
                    default: change.deleteMembers = [peer]
                    }
                    if GroupChangeApply.follows(state.revision, version) {
                        state = GroupChangeApply.apply(change, to: state, ourAci: me).state
                    }
                    let actual = state.isAdmin(peer) ? 3 : state.isMember(peer) ? 2 : state.pendingMembersV2.isEmpty ? 0 : 1
                    cases.add("group \(role) 7 \(version) \(op)", "\(actual) \(state.revision)")
                }
            }
        }
        try cases.check()
    }

    @Test func profileAndStoryChanges() async throws {
        let (database, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        let cases = try await database.pool.write { db in
            var account = LinkAndSyncUnitTests.account()
            let key = Data(repeating: 7, count: 32)
            account.profileKey = key
            try account.save(db)
            let peer = UUID().uuidString.lowercased()
            let id = try MessageStore.privateConversation(db, serviceId: peer)
            var cases = Cases()
            for mask in 0..<32 {
                let b = (0..<5).map { mask & (1 << $0) != 0 }
                try ConversationState.setBlocked(db, serviceId: peer, groupId: nil, b[3])
                try MessageStore.updateConversationJSON(db, conversationId: id) {
                    $0["profileSharing"] = b[2]
                    $0["removalStage"] = b[4] ? "justNotification" : nil
                }
                var owner = account
                if !b[0] { owner.deviceId += 1 }
                let allowed = (try? MessageSender.authorizeProfile(db, peer: peer, account: owner, key: b[1] ? key : Data(count: 32))) != nil
                cases.add("profile " + b.map(bit).joined(separator: " "), bit(allowed))
            }
            try ConversationState.setBlocked(db, serviceId: peer, groupId: nil, false)
            let ours = try MessageStore.privateConversation(db, serviceId: account.aci)
            let start: UInt64 = 1_700_000_000_000
            var story = Signalservice_StoryMessage()
            story.textAttachment.text = "private"
            for exclude in [false, true] {
                let list = try StoryDistributionLists.create(db, id: exclude ? StoryStore.myStoryId : nil, name: "test", members: [])
                let inserted = try StoryStore.insert(db, .init(conversationId: ours, source: account.aci, sourceDevice: account.deviceId,
                    sentAt: start, story: story, outgoing: true, distributionListId: list))
                let message = try #require(inserted)
                for mask in 0..<32 {
                    let b = (0..<5).map { mask & (1 << $0) != 0 }
                    try MessageStore.updateConversationJSON(db, conversationId: id) {
                        $0["profileSharing"] = b[3]
                        $0["removalStage"] = nil
                    }
                    try ConversationState.setBlocked(db, serviceId: peer, groupId: nil, b[0])
                    try StoryDistributionLists.update(db, listId: list, allowsReplies: b[4], isBlockList: exclude, members: b[2] ? [peer] : [])
                    for age: Int64 in [86_399_999, 86_400_000] {
                        let ok = (try? StoryDistributionLists.authorizeStory(db, account: account, recipient: peer, plans: [(message, list)],
                            replies: b[1], now: Int64(start) + age)) != nil
                        cases.add("story \(bit(b[0])) 0 \(bit(b[1])) \(age) 1 \(bit(exclude)) \(bit(b[2])) \(bit(b[3])) \(bit(b[4]))", bit(ok))
                    }
                }
                try ConversationState.setBlocked(db, serviceId: peer, groupId: nil, false)
                if !exclude { try StoryDistributionLists.delete(db, listId: list) }
                else { try db.execute(sql: "DELETE FROM messages WHERE id = ?", arguments: [message]) }
                let ok = (try? StoryDistributionLists.authorizeStory(db, account: account, recipient: peer, plans: [(message, list)],
                    replies: false, now: Int64(start))) != nil
                cases.add("story 0 \(bit(exclude)) 0 0 \(bit(exclude)) \(bit(exclude)) \(bit(!exclude)) 1 1", bit(ok))
            }
            return cases
        }
        try cases.check()
    }

    @Test func exportPublication() async throws {
        let dir = try TemporaryFile(Data())
        defer { dir.remove() }
        let base = dir.url.deletingLastPathComponent()
        let media = try AttachmentStore(root: base.appendingPathComponent("attachments"))
        let saved = try media.storeLocally(Data([1, 2, 3]))
        let target = base.appendingPathComponent("exports")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let database = try SignalDatabase(url: base.appendingPathComponent("db"), key: SignalCrypto.randomBytes(32))
        let account = LinkAndSyncUnitTests.account()
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let id = try await database.pool.write { db in
            try account.save(db)
            let peer = UUID().uuidString.lowercased()
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "ordinary", sentAt: 100,
                source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
            _ = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "restricted", sentAt: 101,
                source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false, extra: ["isViewOnce": true]))
            var a = MessageAttachment(contentType: "image/png", size: 3)
            a.path = saved.path
            a.localKey = saved.localKey.base64EncodedString()
            a.plaintextHash = saved.plaintextHash
            try MessageAttachments.upsert(db, .init(messageId: id, type: .attachment, order: 0), conversationId: chat,
                                          sentAt: 100, receivedAt: 100, messageType: "incoming", a)
            return id
        }
        var cases = Cases()
        for step in ["cancel", "replace", "erase", "success", "collision"] {
            try await database.pool.write { db in
                try account.save(db)
                try db.execute(sql: "UPDATE messages SET isErased = 0 WHERE id = ?", arguments: [id])
            }
            let progress = Mutex(false)
            let start = AsyncStream<Void>.makeStream()
            let active = Mutex<Task<PlaintextExportResult?, Never>?>(nil)
            let task = Task {
                for await _ in start.stream { break }
                return try? await PlaintextExport.export(database: database, account: account, attachments: media, to: target,
                                                 includeMedia: true, now: now) { _, _ in
                    do {
                        if step == "cancel" { active.withLock { $0?.cancel() } }
                        if step == "replace" || step == "erase" {
                            try database.pool.write { db in
                                if step == "replace" { try LinkAndSyncUnitTests.account().save(db) }
                                else { try db.execute(sql: "UPDATE messages SET isErased = 1 WHERE id = ?", arguments: [id]) }
                            }
                        }
                        progress.withLock { $0 = true }
                    } catch { Issue.record("Export fixture failed \(error)") }
                }
            }
            active.withLock { $0 = task }
            start.continuation.yield(())
            start.continuation.finish()
            let result = await task.value
            #expect(progress.withLock { $0 })
            cases.add("export \(bit(step == "collision")) \(bit(step != "replace")) \(bit(step == "cancel")) \(bit(step != "erase"))",
                      bit(result != nil))
            let files = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
            if ["success", "collision"].contains(step) {
                try #require(files.count == 1)
                let text = try String(contentsOf: files[0].appendingPathComponent("main.jsonl"), encoding: .utf8)
                #expect(text.contains("ordinary") && !text.contains("restricted"))
            } else { #expect(files.isEmpty) }
        }
        try cases.check()
    }

    @Test func persistentLimits() async throws {
        var cases = Cases()
        for jobs in [0,4095,4096] {
            for bytes in [0,2147483647,2147483648] {
                for cost in [1,2,Int.max] {
                    cases.add("queue \(jobs) \(bytes) \(cost)", bit(AttachmentDownloads.fitsAutomaticQueue(jobs: jobs, bytes: bytes, adding: cost)))
                }
            }
        }
        for n in [0,67108863,67108864] {
            for count in [1,2,Int.max] {
                cases.add("frames \(n) \(count)", bit((try? LinkAndSync.countRecords(n, adding: count)) != nil))
            }
        }
        let dir = try TemporaryFile(Data())
        defer { dir.remove() }
        let url = dir.url.deletingLastPathComponent().appendingPathComponent("db")
        let key = SignalCrypto.randomBytes(32)
        let store = try SignalDatabase(url: url, key: key)
        let a = MessageAttachment(contentType: "image/jpeg", size: 1024)
        try await store.pool.write { db in
            let peer = UUID().uuidString.lowercased()
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            let message = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "", sentAt: 1,
                source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
            try AttachmentDownloads.add(db, .init(messageId: message, attachmentType: .attachment, signature: "fixture",
                                                   receivedAt: 1, sentAt: 1, attachment: a))
            try db.execute(sql: "UPDATE attachment_downloads SET active = 1, ciphertextSize = 2147483648")
        }
        try store.pool.close()
        let reopened = try SignalDatabase(url: url, key: key)
        try await reopened.pool.write { db in
            #expect(try !AttachmentDownloads.hasAutomaticCapacity(db, for: a))
            try db.execute(sql: "DELETE FROM attachment_downloads")
            #expect(try AttachmentDownloads.hasAutomaticCapacity(db, for: a))
        }
        try cases.check()
    }
}
