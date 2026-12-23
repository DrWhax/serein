import CodecCore
import Foundation
import GRDB
import LibSignalClient
@testable import MessageParsing
import SignalProtos
import Testing
@testable import SignalCore

@Suite(.serialized, .enabled(if: SystemOracle.available, "build the System oracle"))
struct ProductionTests {
    private enum Stop: Error { case rollback }

    private func oracle(_ mode: String, _ count: Int) throws -> [String] {
        try SystemOracle.replay((0..<count).map { "\(mode) \($0)" }, mode: "production")
    }

    @Test func profileTransport() throws {
        let expected = try oracle("profile", 256)
        let (store, url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        let access = Data(repeating: 3, count: 16), key = Data(repeating: 4, count: 32)
        var me = LinkAndSyncUnitTests.account()
        me.profileKey = key
        let peer = UUID().uuidString.lowercased()
        try store.pool.write { db in
            try me.save(db)
            for n in expected.indices {
                try db.inSavepoint {
                    let recipient = n & 1 == 0 ? me.aci : peer
                    let auth = ProfileService.fetchAccessKey(owner: me.aci, recipient: recipient, accessKey: access, retryAuthenticated: n & 2 != 0)
                    if let auth { #expect(auth == access) }
                    let target = try SocketManager.ProfileTarget(recipient, key)
                    let id = try Aci.parseFrom(serviceIdString: recipient)
                    #expect(target.aci == id)
                    #expect(target.key.serialize() == key)
                    let version = try target.version(ifExpected: n & 4 != 0)
                    if let version {
                        let wanted = try ProfileKey(contents: key).getProfileKeyVersion(userId: id)
                        #expect(version.serialize() == wanted.serialize())
                    }
                    // Key disclosure is authorized separately from the fetch route.
                    let chat = try MessageStore.privateConversation(db, serviceId: recipient)
                    try ConversationState.setBlocked(db, serviceId: recipient, groupId: nil, n & 64 != 0)
                    try MessageStore.updateConversationJSON(db, conversationId: chat) { json in
                        json["profileSharing"] = n & 32 != 0
                        if n & 128 != 0 { json["removalStage"] = 1 }
                    }
                    var owner = me
                    if n & 8 == 0 { owner.deviceId += 1 }
                    let granted: Bool
                    do {
                        try MessageSender.authorizeProfile(db, peer: recipient, account: owner, key: n & 16 != 0 ? key : Data(count: 32))
                        granted = true
                    } catch JobError.permanent { granted = false }
                    try #require("\(auth != nil) \(version != nil) \(granted)" == expected[n], "profile \(n)")
                    return .rollback
                }
            }
        }
    }

    @Test func modificationConflicts() throws {
        let expected = try oracle("group", 16)
        func state(_ value: Int, name: String) -> GroupV2State? {
            guard value > 0 else { return nil }
            var state = GroupV2State()
            state.revision = value - 1
            state.name = name
            return state
        }
        for n in expected.indices {
            let known = state(n % 4, name: "caller")
            let stored = state(n / 4 % 4, name: "stored")
            let base = GroupsService.modificationBase(stored: stored, known: known)
            let actual = "\(base?.revision ?? 9) \(base?.name == "caller")"
            try #require(actual == expected[n], "modification \(n)")
        }
    }

    @Test func modificationRetries() async throws {
        let expected = try oracle("retry", 3125)
        if let path = ProcessInfo.processInfo.environment["SEREIN_GROUP_RETRIES"] {
            let desktop = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
            try #require(desktop == expected)
            print("Desktop modification histories matched 3125 schedules")
        }
        for n in expected.indices {
            var mask = n, trace = "", clock: Int64 = 71
            do {
                let result = try await GroupsService.modifyAttempts(start: 71, now: { clock }, patch: { () -> Int? in
                    let event = mask % 5
                    mask /= 5
                    if event == 4 { trace += "N"; return nil }
                    clock = event == 1 ? 60072 : 60071
                    throw HTTPError.status([409,409,400,403][event], body: Data())
                }, refresh: { trace += "R" }, renew: { trace += "C" }, expired: { trace += "X" })
                #expect(result == nil && trace.last != "X")
            } catch HTTPError.status(let code, _) {
                if code == 409 { #expect(trace.last == "X") }
                else { trace += "F" }
            }
            try #require(trace == expected[n], "modification history \(n)")
        }
        // A successful retry exits immediately, preserving the returned change.
        var calls = 0, refreshes = 0
        let value = try await GroupsService.modifyAttempts(start: 0, now: { 1 }, patch: { () -> Int? in
            calls += 1
            if calls == 1 { throw HTTPError.status(409, body: Data()) }
            return 42
        }, refresh: { refreshes += 1 }, renew: { Issue.record("unexpected renewal") }, expired: { Issue.record("unexpected timeout") })
        #expect(calls == 2 && refreshes == 1 && value == 42)
    }

    @Test func credentialRefreshScope() throws {
        let (store,url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        try store.pool.write { db in
            let peers = (0..<3).map { _ in UUID().uuidString.lowercased() }
            try Items.set(db, "profileKeyCredential", "owner")
            for peer in peers {
                let id = try MessageStore.privateConversation(db, serviceId: peer)
                try MessageStore.updateConversationJSON(db, conversationId: id) {
                    $0["profileKeyCredential"] = "cached"
                    $0["profileKeyCredentialExpiration"] = 123
                }
            }
            try GroupsService.invalidateCredentials(db, peers: [peers[1],peers[1]], owner: peers[0])
            #expect(try Items.get(db, "profileKeyCredential", as: String.self) == "owner")
            for peer in peers {
                let id = try MessageStore.privateConversation(db, serviceId: peer)
                let json = try #require(try StorageLocal.conversation(db, id: id)?.json)
                #expect((json["profileKeyCredential"] == nil) == (peer == peers[1]))
                #expect((json["profileKeyCredentialExpiration"] == nil) == (peer == peers[1]))
            }
            try GroupsService.invalidateCredentials(db, peers: [peers[0]], owner: peers[0])
            #expect(try Items.get(db, "profileKeyCredential", as: String.self) == nil)
        }
    }

    @Test func responseTransactions() throws {
        let expected = try oracle("request", 384)
        let file = try TemporaryFile(Data())
        defer { file.remove() }
        let url = file.url.deletingLastPathComponent().appendingPathComponent("db.sqlite")
        let key = SignalCrypto.randomBytes(32), account = LinkAndSyncUnitTests.account()
        let store = try SignalDatabase(url: url, key: key)
        let cases = try store.pool.write { db in
            try account.save(db)
            return try expected.indices.map { n -> (String,String,String) in
                let peer = UUID().uuidString.lowercased()
                let chat = try MessageStore.privateConversation(db, serviceId: peer)
                try ConversationState.setBlocked(db, serviceId: peer, groupId: nil, n & 1 != 0)
                try MessageStore.updateConversationJSON(db, conversationId: chat) { json in
                    json["profileSharing"] = n & 2 != 0
                    json["isReportingSpam"] = n & 4 != 0
                    if n & 8 != 0 { json["removalStage"] = 1 }
                }
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "pending", sentAt: 1,
                    source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false))
                return (peer,chat,id)
            }
        }
        for commit in [false,true] {
            do {
                try store.pool.write { db in
                    for n in cases.indices where (n & 32 != 0) == commit {
                        try db.inSavepoint {
                            let action = try #require(MessageRequestResponse(rawValue: n / 64 + 1))
                            try ConversationState.applyResponse(db, conversationId: cases[n].1, action, ourAci: account.aci)
                            return n & 16 == 0 ? .rollback : .commit
                        }
                    }
                    if !commit { throw Stop.rollback }
                }
            } catch Stop.rollback { #expect(!commit) }
        }
        try store.pool.close()
        let reopened = try SignalDatabase(url: url, key: key)
        defer { try? reopened.pool.close() }
        try reopened.pool.read { db in
            for (n, (peer,chat,id)) in cases.enumerated() {
                let json = try #require(try StorageLocal.conversation(db, id: chat)?.json)
                let blocked = try BlockedList.contains(db, contact: peer)
                let deleted = try String.fetchOne(db, sql: "SELECT id FROM messages WHERE id=?", arguments: [id]) == nil
                let flags = [blocked, json["profileSharing"] as? Bool == true, deleted,
                             json["isReportingSpam"] as? Bool == true, json["removalStage"] != nil]
                let actual = flags.map(String.init).joined(separator: " ") + " \(json["messageRequestResponseType"] as? Int ?? 0)"
                try #require(actual == expected[n], "request \(n)")
            }
        }
    }

    @Test func streamTermination() throws {
        let expected = try oracle("stream", 8)
        var info = BackupProto_BackupInfo()
        info.version = 1
        let header: Data = try info.serializedBytes()
        for n in expected.indices {
            var bytes = n & 4 != 0 ? PlaintextExport.varint(UInt64(header.count)) + header : Data()
            if n & 2 != 0 { bytes.append(0x80) } // unfinished record length
            var gzip = Data(Gzip.compress(Array(bytes)))
            if n & 1 == 0 { gzip.removeLast() }
            for width in [1, 3, gzip.count] {
                var stream = BackupRecordStream(GzipStream(allowsZeroPadding: true))
                let ok: Bool
                do {
                    for i in stride(from: 0, to: gzip.count, by: width) {
                        _ = try stream.data(Data(gzip[i..<min(i + width, gzip.count)]))
                    }
                    _ = try stream.end()
                    ok = true
                } catch is MessageParserError { ok = false }
                try #require(String(ok) == expected[n], "stream \(n), width \(width)")
                if ok {
                    #expect(throws: MessageParserError.self) { try stream.end() }
                    #expect(throws: MessageParserError.self) { try stream.data(Data()) }
                }
            }
        }
    }

    @Test func restoreRetry() async throws {
        let expected = try oracle("resume", 8)
        let me = LinkAndSyncUnitTests.account(), key = Data(repeating: 4, count: 32)
        let fixture = BackupFixture(ourAci: me.aci, aliceAci: UUID().uuidString.lowercased())
        let archive = try fixture.archive(ephemeralKey: key)
        let checkpoint = ["key":"first", "cdn":"2", "size":String(archive.count)]
        for n in expected.indices {
            let file = try TemporaryFile(archive)
            defer { file.remove() }
            let url = file.url.deletingLastPathComponent().appendingPathComponent("db.sqlite")
            let secret = SignalCrypto.randomBytes(32)
            let first = try SignalDatabase(url: url, key: secret)
            try await first.pool.write { db in
                try me.save(db)
                try Items.set(db, LinkAndSync.ephemeralKeyItem, key.base64EncodedString())
                try Items.set(db, LinkAndSync.archiveItem, checkpoint)
            }
            // Interrupt the first attempt, then try again on a new connection.
            do {
                _ = try await LinkAndSync.importArchive(file: file.url, ephemeralKey: key, account: me,
                    database: first, parser: InProcessMessageParser.withGzip(), checkpoint: checkpoint, isCanceled: { true })
                Issue.record("cancelled import committed")
            } catch LinkAndSyncError.canceled {}
            try first.pool.close()
            let next = try SignalDatabase(url: url, key: secret)
            defer { try? next.pool.close() }
            var actor = me
            if n & 1 != 0 { actor.deviceId += 1 }
            var request = checkpoint
            if n & 2 != 0 { request["key"] = "different" }
            do {
                _ = try await LinkAndSync.importArchive(file: file.url, ephemeralKey: key, account: actor,
                    database: next, parser: InProcessMessageParser.withGzip(), checkpoint: request, isCanceled: { n & 4 != 0 })
                #expect(n == 0)
            } catch is SupersededTransfer { #expect(n & 3 != 0) }
            catch LinkAndSyncError.canceled { #expect(n == 4) }
            let result = try await next.pool.read { db in
                let rows = try #require(try Int.fetchOne(db, sql: "SELECT count(*) FROM messages"))
                let pending = try Items.get(db, LinkAndSync.archiveItem, as: [String:String].self)
                let transfer = try Items.get(db, LinkAndSync.ephemeralKeyItem, as: String.self)
                #expect(rows == (n == 0 ? 6 : 0))
                #expect(pending == (n == 0 ? nil : checkpoint))
                #expect(transfer == (n == 0 ? nil : key.base64EncodedString()))
                return "\(rows > 0 ? 1 : 0) \(pending != nil)"
            }
            #expect(result == expected[n])
        }
    }

    @Test func uploadRetention() throws {
        let expected = try oracle("file", 16)
        for n in expected.indices {
            let file = try TemporaryFile(Data())
            defer { file.remove() }
            let root = file.url.deletingLastPathComponent()
            let files = try AttachmentStore(root: root.appendingPathComponent("files"))
            let payload = Data([1,2,3]), path = try files.write(payload)
            let url = root.appendingPathComponent("store.sqlite"), key = SignalCrypto.randomBytes(32)
            let first = try SignalDatabase(url: url, key: key)
            try first.pool.write { db in
                let me = LinkAndSyncUnitTests.account()
                try me.save(db)
                let chat = try MessageStore.privateConversation(db, serviceId: UUID().uuidString.lowercased())
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "outgoing", body: "file", sentAt: 100,
                    source: me.aci, sourceDevice: me.deviceId, serverGuid: nil, serverTimestamp: nil, unidentified: false))
                let parent = try UploadParent(db, id: id, owner: .init(me))
                let slot = MessageAttachments.Location(messageId: id, type: .attachment, order: 0)
                var attachment = MessageAttachment(contentType: "application/octet-stream", size: payload.count)
                attachment.path = path
                try MessageAttachments.upsert(db, slot, conversationId: chat, sentAt: 100, receivedAt: parent.received,
                                              messageType: "outgoing", attachment)
                let source = try #require(try MessageAttachments.fetch(db, slot))
                let pending = PendingUpload(parent: parent, location: slot, attachment: source)
                var result = source
                result.cdnKey = "uploaded"
                try pending.publish(db, result)
                #expect(try MessageAttachments.fetch(db, slot)?.cdnKey == "uploaded")
                if n & 2 != 0 {
                    try MessageStore.updateConversationJSON(db, conversationId: chat) { $0["avatar"] = ["path":path] }
                }
                if n & 1 != 0 {
                    try db.execute(sql: "DELETE FROM message_attachments WHERE messageId=?", arguments: [id])
                    #expect(throws: JobError.self) { try pending.publish(db, result) }
                }
            }
            do {
                try first.pool.write { db in
                    _ = try files.deletePendingFiles(db) { p in
                        if n & 4 == 0 { throw CocoaError(.fileWriteNoPermission) }
                        try files.delete(p)
                    }
                    if n & 8 == 0 { throw Stop.rollback }
                }
            } catch Stop.rollback {}
            try first.pool.close()
            let next = try SignalDatabase(url: url, key: key)
            defer { try? next.pool.close() }
            func observe(_ db: Database) throws -> String {
                let live = try AttachmentStore.isReferenced(db, path)
                let queued = try Int.fetchOne(db, sql: "SELECT count(*) FROM serein_pendingFileDeletes WHERE path=?", arguments: [path]) == 1
                let present = try FileManager.default.fileExists(atPath: files.url(path).path)
                if present { #expect(try files.read(path) == payload) }
                return "\(live) \(queued) \(present)"
            }
            let before = try next.pool.read(observe)
            try next.pool.write { db in _ = try files.deletePendingFiles(db) }
            let after = try next.pool.read(observe)
            try #require(before + "/" + after == expected[n], "file \(n)")
        }
    }
}
