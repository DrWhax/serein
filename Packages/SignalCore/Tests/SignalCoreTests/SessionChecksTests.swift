import Foundation
import GRDB
import LibSignalClient
@testable import MediaXPCInterface
@testable import MessageParsing
import SignalProtos
import SwiftProtobuf
import Synchronization
import Testing
import XPC
@testable import SignalCore

@Suite(.enabled(if: SystemOracle.available, "build the System oracle"))
struct SessionChecksTests {
    private func replay(_ lines: [String]) throws -> [String] {
        try SystemOracle.replay(lines, mode: "sessions")
    }

    // Return a correctly typed response whose ownership fields can be varied
    // independently without touching the bytes in the content tree.
    private final class Handler: XPCMessageHandler {
        struct Record: Codable {
            var kind: MessageParseKind
            var requestID: String
            var sourceID: String
            let trees: [ProtoTree]
        }
        let mask: Int
        let maxRequestBytes = MessageParserLimits.maxRequestBytes
        let seen = Mutex([MessageParseRequest]())
        init(_ n: Int) { mask = n }
        func reply(to message: XPCMessage) async throws -> XPCMessage {
            let request = try Wire.decode(MessageParseRequest.self, message.requirePayload(), maxBytes: maxRequestBytes)
            seen.withLock { $0.append(request) }
            let answer = Record(kind: mask & 4 == 0 ? request.kind : .contactDetails,
                requestID: mask & 2 == 0 ? request.requestID : UUID().uuidString,
                sourceID: mask & 1 == 0 ? request.sourceID : UUID().uuidString, trees: [ProtoTree()])
            return XPCMessage(payload: try Wire.encode(answer))
        }
    }

    @Test func parserOwnership() async throws {
        let expected = try replay((0..<16).map { "reply \($0)" })
        for n in 0..<16 {
            let handler = Handler(n)
            let listener = XPCServer.anonymous(requirement: nil, handler)
            defer { listener.cancel() }
            let parser = MessageParserTests.parser(listener)
            let gate = AsyncTestGate()
            let worker = Task.detached {
                await gate.hold()
                return try parser.content(Data(), source: "private-source")
            }
            if n & 8 != 0 { worker.cancel() }
            await gate.release()
            let accepted: Bool
            do {
                _ = try await worker.value
                accepted = true
            } catch is CancellationError {
                #expect(n & 8 != 0)
                accepted = false
            } catch MessageParserError.unavailable {
                #expect(n & 7 != 0)
                accepted = false
            }
            #expect(String(accepted) == expected[n])
            #expect(handler.seen.withLock { $0.count } == (n & 8 == 0 ? 1 : 0))
        }
        let handler = Handler(0)
        let listener = XPCServer.anonymous(requirement: nil, handler)
        defer { listener.cancel() }
        let parser = MessageParserTests.parser(listener)
        for label in ["alpha","alpha","beta","alpha"] {
            _ = try await MessageParserTests.blocking { try parser.content(Data(), source: label) }
        }
        let seen = handler.seen.withLock { $0 }
        try #require(seen.count == 4)
        #expect(Set(seen.map(\.requestID)).count == 4)
        #expect(Set(seen.map(\.sourceID)).count == 3)
        #expect(seen[0].sourceID == seen[1].sourceID)
        #expect(seen.allSatisfy { UUID(uuidString: $0.sourceID) != nil })
    }

    @Test func serviceIdentity() throws {
        let expected = try replay((0..<6).map { "peer \($0)" })
        for service in XPCPeer.allCases {
            for n in 0..<6 {
                let name = n % 2 == 0 ? service.signingIdentifier : "other"
                var info: [String:Any] = [XPCPeer.infoKey:[service.rawValue:name]]
                if n / 2 != 0 { info[XPCPeer.sameTeamKey] = n / 2 == 1 }
                let accepted = XPCPeer.requirement(service, info: info) != nil
                #expect(String(accepted) == expected[n])
            }
        }
    }

    @Test func channelReplacement() async throws {
        let handler = Handler(0)
        let listener = XPCServer.anonymous(requirement: nil, handler)
        defer { listener.cancel() }
        let channel = XPCChannel(.endpoint(listener.endpoint), peer: nil, timeout: .seconds(10))
        let first = try channel.current()
        channel.reset()
        let next = try channel.current()
        #expect(first.id != next.id)
        channel.drop(first.id)
        #expect(try channel.current().id == next.id)
        for winner in 0..<4 {
            let outcome = Outcome<Int>()
            let calls = Mutex(0)
            for offset in 0..<4 {
                let code = (winner + offset) % 4
                let result: Result<Int, Error> = code == 0 ? .success(17) : .failure(CancellationError())
                let won = outcome.finish(result) { calls.withLock { $0 += 1 } }
                #expect(won == (offset == 0))
            }
            let answer: Int? = try? await withCheckedThrowingContinuation { k in _ = outcome.wait(k) }
            #expect(answer == (winner == 0 ? 17 : nil))
            #expect(calls.withLock { $0 } == 1)
        }
    }

    private struct Clocks: Decodable {
        let zones: [String]
        let profiles: [[Int64]]
    }

    @Test func scheduleHistory() throws {
        let oracle = URL(fileURLWithPath: SystemOracle.path)
        let path = oracle.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("desktop-profiles.json")
        let clocks = try JSONDecoder().decode(Clocks.self, from: Data(contentsOf: path))
        try #require(clocks.profiles.count == 960 && clocks.zones.count == 5)
        let lines = clocks.profiles.map { "notify " + $0[1...9].map(String.init).joined(separator: " ") }
        let expected = try replay(lines)
        for (index,row) in clocks.profiles.enumerated() {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try #require(TimeZone(identifier: clocks.zones[Int(row[0])]))
            let time = row[1], mask = Int(row[5])
            let p = NotificationProfile(id: "focus", name: "focus", createdAtMs: 0,
                allowAllCalls: mask & 2 != 0, allowAllMentions: mask & 4 != 0, allowedMembers: mask & 8 != 0 ? ["chat"] : [],
                scheduleEnabled: mask & 1 == 0, scheduleStartTime: Int(row[2]), scheduleEndTime: Int(row[3]),
                scheduleDaysEnabled: [Int(row[4]):true])
            for (instant,k) in [(time-86_400_000,6),(time,8)] {
                try #require(NotificationProfiles.midnight(instant,calendar) == row[k])
                try #require(NotificationProfiles.dayOfWeek(instant,calendar) == Int(row[k+1]))
            }
            let active = NotificationProfiles.anyEnabledBySchedule([p], time: time, calendar)
            let enable = NotificationProfiles.nextScheduledEnable(p, time: time, calendar)
            let disable = NotificationProfiles.nextScheduledDisable(p, time: time, calendar)
            try #require((enable ?? -1) == row[12] && (disable ?? -1) == row[13], "next event \(index)")
            let visible = NotificationProfiles.shouldNotify(isCall: mask & 16 != 0, isMentionOrReply: mask & 32 != 0,
                                                             conversationId: "chat", activeProfile: active)
            let current = "\(active == nil ? 0 : 1) \(visible ? 1 : 0)"
            try #require(current == expected[index], "Lean clock case \(index)")
            try #require(current == "\(row[10]) \(row[11])", "Desktop clock case \(index)")
        }
    }

    @Test func passwordRestart() async throws {
        let traces = (1...6).flatMap { first in (1...6).map { [0, first, $0] } }
        let expected = try replay(traces.map { "password " + $0.map(String.init).joined(separator: " ") })
        let file = try TemporaryFile(Data())
        defer { file.remove() }
        let key = SignalCrypto.randomBytes(32)
        for (index,events) in traces.enumerated() {
            let url = file.url.deletingLastPathComponent().appendingPathComponent("rotation-\(index).sqlite")
            var next = ""
            var results = [String]()
            for event in events {
                let db = try SignalDatabase(url: url, key: key)
                defer { try? db.pool.close() }
                let passwords = DevicePasswords(database: db)
                if event == 0 {
                    try await db.pool.write { db in try Items.set(db, "password", "first") }
                    next = try await passwords.begin()
                } else {
                    let used = event % 2 == 1 ? "first" : next
                    switch event {
                    case 1,2: try await passwords.accepted(used, now: 123)
                    case 3,4: _ = try await passwords.refused(used)
                    default: try await passwords.cancel(used)
                    }
                }
                let stored = try await PasswordRotationTests.stored(db)
                func tag(_ s: String?) -> String {
                    guard let s else { return "2" }
                    return s == "first" ? "0" : s == next ? "1" : "?"
                }
                results.append(tag(stored.password) + tag(stored.fallback) + tag(stored.refused))
            }
            #expect(results.joined(separator: ",") == expected[index])
        }
    }

    @Test func relinkInterrupt() async throws {
        for committed in [false,true] {
            let me = LinkAndSyncUnitTests.account()
            let dir = try TemporaryFile(Data())
            defer { dir.remove() }
            let url = dir.url.deletingLastPathComponent().appendingPathComponent("relink.sqlite")
            let key = SignalCrypto.randomBytes(32)
            let initial = try SignalDatabase(url: url, key: key)
            try await initial.pool.write { db in
                try me.save(db)
                _ = try JobQueue.insert(db, queueType: "session", payload: 7)
            }
            let worker = JobQueue(database: initial, owner: me)
            await worker.register("session") { _ in }
            let original = try await worker.nextJob()
            let held = try #require(original.0)
            try initial.pool.close()
            await #expect(processExitsWith: .exitCode(committed ? 88 : 87)) {
                [url = url as URL, key = key as Data, committed = committed as Bool] in
                let store = try SignalDatabase(url: url, key: key)
                try store.pool.write { db in
                    guard var replacement = try Account.load(db) else { throw JobError.permanent("missing account") }
                    try Unlinking.prepareRelink(db)
                    if !committed { _exit(87) }
                    replacement.aciIdentity = .generate()
                    replacement.deviceId += 1
                    try replacement.save(db)
                }
                withExtendedLifetime(store) { _exit(88) }
            }
            let restored = try SignalDatabase(url: url, key: key)
            defer { try? restored.pool.close() }
            let stale = JobQueue(database: restored, owner: me)
            await stale.register("session") { _ in }
            let count = try await stale.pendingCount()
            #expect(count == (committed ? 0 : 1))
            if committed {
                // Recreate even the old row tuple under the new registration.
                try await restored.pool.write { db in
                    try db.execute(sql: "INSERT INTO jobs(id,queueType,timestamp,data) VALUES(?,?,?,?)",
                        arguments: [held.id,held.queueType,held.timestamp,String(decoding: held.data, as: UTF8.self)])
                }
            }
            let selected = try await stale.nextJob()
            #expect((selected.0 == nil) == committed)
            #expect(await stale.finish(held) == !committed)
            #expect(try await stale.pendingCount() == (committed ? 1 : 0))
        }
    }

    @Test func inviteLifecycle() throws {
        let expected = try replay((0..<32).map { "join \($0)" })
        let (keys, seed, _) = try GroupActionTests.setup()
        let us = GroupActionTests.bob
        let first = Data(repeating: 7, count: 16)
        let next = Data(repeating: 8, count: 16)
        let held = GroupLink(masterKey: keys.masterKey, inviteLinkPassword: first)
        let invite = try GroupLink(url: held.url)
        for n in 0..<32 {
            let access = n % 4
            var s = seed
            if n & 4 != 0 { s.membersV2.append(.init(aci: us, role: 1, joinedAtVersion: 0)) }
            if n & 8 == 0 { s.pendingAdminApprovalV2 = [] }
            let role = access == GroupAccess.member ? GroupAccess.unsatisfiable : access
            let builder = try GroupActionBuilder(keys: keys, state: s, ourAci: GroupActionTests.us, serverPublicParams: Data())
            let fresh = builder.newGroupLink(password: first, access: role)
            s = try GroupActionTests().roundTrip(fresh, keys, s)
            if n & 16 != 0 {
                let rotate = try GroupActionBuilder(keys: keys, state: s, ourAci: GroupActionTests.us, serverPublicParams: Data())
                s = try GroupActionTests().roundTrip(rotate.inviteLinkPassword(next), keys, s)
            }
            let offered = s.accessControl.addFromInviteLink
            let valid = s.groupInviteLinkPassword == invite.inviteLinkPassword.base64EncodedString()
            let result: String
            if !valid || (offered != GroupAccess.administrator && offered != GroupAccess.any) {
                result = "deny"
            } else {
                let pending = offered == GroupAccess.administrator
                if GroupsService.alreadyJoining(s, ourAci: us, approval: pending) { result = "existing" }
                else { result = pending ? "request" : "add" }
            }
            try #require(result == expected[n], "link \(n)")
        }
    }

    @Test func publishUpload() throws {
        let answers = try replay((0..<512).map { "publish \($0)" })
        let (store,url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        let me = LinkAndSyncUnitTests.account()
        try store.pool.write { db in
            try me.save(db)
            let chat = try MessageStore.privateConversation(db, serviceId: UUID().uuidString.lowercased())
            let id = try MessageStore.insert(db, .init(conversationId: chat, type: "outgoing", body: "hello", sentAt: 100,
                source: me.aci, sourceDevice: me.deviceId, serverGuid: nil, serverTimestamp: nil, unidentified: false))
            let parent = try UploadParent(db, id: id, owner: .init(me))
            let slot = MessageAttachments.Location(messageId: id, type: .attachment, order: 0)
            var source = MessageAttachment(contentType: "application/octet-stream", size: 13)
            source.path = "current"
            try MessageAttachments.upsert(db, slot, conversationId: chat, sentAt: 100, receivedAt: parent.received,
                                          messageType: "outgoing", source)
            let stored = try #require(try MessageAttachments.fetch(db,slot))
            let pending = PendingUpload(parent: parent, location: slot, attachment: stored)
            for n in 0..<512 {
                try db.inSavepoint {
                    if n & 1 != 0 { try db.execute(sql:"DELETE FROM message_attachments") }
                    if n & 2 != 0 {
                        var other = me
                        other.deviceId += 1
                        try other.save(db)
                    }
                    if n & 4 != 0 { try db.execute(sql:"UPDATE messages SET conversationId='other'") }
                    if n & 8 != 0 { try db.execute(sql:"UPDATE messages SET sent_at=101") }
                    if n & 16 != 0 { try db.execute(sql:"UPDATE messages SET received_at=received_at+1") }
                    if n & 32 != 0 { try db.execute(sql:"UPDATE message_attachments SET orderInMessage=1") }
                    if n & 64 != 0 { try db.execute(sql:"UPDATE message_attachments SET path='replaced'") }
                    if n & 128 != 0 { try db.execute(sql:"UPDATE messages SET isErased=1") }
                    var result = stored
                    result.cdnKey = "published"
                    if n & 256 != 0 { result.path = "wrong-source" }
                    let ok: Bool
                    do { try pending.publish(db, result); ok = true }
                    catch JobError.permanent { ok = false }
                    let saved = try MessageAttachments.fetch(db,slot)
                    #expect((saved?.cdnKey == "published") == ok)
                    try #require(String(ok) == answers[n], "publication \(n)")
                    return .rollback
                }
            }
        }
    }

    @Test func uploadSubmission() throws {
        let answers = try replay((0..<256).map { "grant \($0)" })
        let (store,url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        let me = LinkAndSyncUnitTests.account(), peer = UUID().uuidString.lowercased()
        let socket = SocketManager(net: Net(env: .staging, userAgent: "SignalSafe-Tests", buildVariant: .production))
        let sender = MessageSender(account: me, database: store, socket: socket, trustRoots: [])
        let (id, grant) = try store.pool.write { db in
            try me.save(db)
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            let id = try MessageStore.insert(db, .init(conversationId: chat, type: "outgoing", body: "", sentAt: 100,
                source: me.aci, sourceDevice: me.deviceId, serverGuid: nil, serverTimestamp: nil, unidentified: false))
            var data = Signalservice_DataMessage()
            data.timestamp = 100
            for i in 0...1 {
                var a = MessageAttachment(contentType: "image/png", size: 37)
                a.cdnKey = "upload-\(i)"
                let loc = MessageAttachments.Location(messageId: id, type: .attachment, order: i)
                try MessageAttachments.upsert(db, loc, conversationId: chat, sentAt: 100, receivedAt: 100, messageType: "outgoing", a)
                data.attachments.append(a.pointer())
            }
            return (id,try #require(UploadGrant(data: data, messageId: id, chat: chat, peers: [peer], group: Data())))
        }
        for n in 0..<256 {
            let authorize = sender.authorization(to: n & 32 == 0 ? peer : "other", groupId: n & 16 == 0 ? Data() : Data([1]),
                messageIds: n & 1 == 0 ? [id] : ["wrong"], media: grant)
            try store.pool.write { db in
                var active = me
                if n & 2 != 0 { active.deviceId += 1 }
                try active.save(db)
                try db.execute(sql:"UPDATE messages SET conversationId=?,sent_at=?,isErased=?",
                    arguments:[n & 4 == 0 ? grant.chat : "other", n & 8 == 0 ? 100 : 101, n & 128 != 0])
                try db.execute(sql:"UPDATE message_attachments SET transitCdnKey = 'upload-' || abs(orderInMessage - ?)",
                    arguments: [n & 64 == 0 ? 0 : 1])
            }
            let accepted: Bool
            do { try SocketManager.authorizeSubmission(authorize); accepted = true }
            catch JobError.permanent { accepted = false }
            try #require(String(accepted) == answers[n], "submit \(n)")
        }
    }

    @Test func linkedResultEncoding() throws {
        let answers = try SystemOracle.replay((0..<38).map(String.init), mode: "resultABI")
        try #require(answers.count == 38)
        let requests: [Transitions.Request] = [.accept,.delete,.block,.blockAndDelete,.spam,.blockAndSpam]
        for (index, request) in requests.enumerated() {
            let response = Transitions.response(request)
            try #require(MemoryLayout.size(ofValue: response) == 4)
            let tag = withUnsafeBytes(of: request) { unsafe $0[0] }
            let word = withUnsafeBytes(of: response) { unsafe $0.loadUnaligned(as: UInt32.self) }
            #expect("\(tag) \(UInt32(littleEndian: word))" == answers[index])
        }
        for i in 0..<32 {
            let decision = Transitions.identity(first: i&1 != 0, known: i&2 != 0, supplied: i&4 != 0,
                                                same: i&8 != 0, aci: i&16 != 0)
            try #require(MemoryLayout.size(ofValue: decision) == 1)
            let tag = withUnsafeBytes(of: decision) { unsafe $0[0] }
            #expect(String(tag) == answers[6+i])
        }
    }

    @Test func adapterRegisters() {
        // Check the Swift storage tags used by the independent linked-entry proofs.
        // Only read the discriminator of a nil Optional, never its payload.
        #expect(MemoryLayout<Signalservice_OptionalBool>.size == 9)
        #expect(MemoryLayout<NotificationSetting>.size == 1)
        #expect(MemoryLayout<Int64?>.size == 9)
        let flags: [Signalservice_OptionalBool] = [.unset,.enabled,.disabled]
        for (index, flag) in flags.enumerated() {
            withUnsafeBytes(of: flag) { raw in
                let tag = unsafe raw[8], value = unsafe raw[0]
                #expect(tag == 1 && value == UInt8(index))
            }
        }
        for n in [Int.min,-1,0,1,2,71,Int.max] {
            let f = Signalservice_OptionalBool.UNRECOGNIZED(n)
            withUnsafeBytes(of: f) { raw in
                let tag = unsafe raw[8]
                let value = unsafe raw.loadUnaligned(as: Int.self)
                #expect(tag == 0 && value == n)
            }
            #expect(StorageLocal.fromOptionalBool(f) == nil)
        }
        for (index,setting) in [NotificationSetting.off,.count,.name,.message].enumerated() {
            let tag = withUnsafeBytes(of: setting) { unsafe $0[0] }
            #expect(tag == UInt8(index))
        }
        for v: Int64? in [nil,0,1,-1,.min,.max] {
            let tag = withUnsafeBytes(of: v) { unsafe $0[8] }
            #expect(tag == (v == nil ? 1 : 0))
        }
    }

    @Test func groupUploadAudience() async throws {
        let (store,url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        let rig = try await GroupReservationTests.Rig(database: store)
        let account = rig.group.account
        let (id, media) = try await store.pool.write { db in
            try account.save(db)
            let id = try MessageStore.insert(db, .init(conversationId: rig.conversation, type: "outgoing",
                body: "", sentAt: 101, source: account.aci, sourceDevice: account.deviceId,
                serverGuid: nil, serverTimestamp: nil, unidentified: false))
            var message = Signalservice_DataMessage()
            message.timestamp = 101
            var a = MessageAttachment(contentType: "image/png", size: 42)
            a.cdnKey = "media"
            let slot = MessageAttachments.Location(messageId: id, type: .preview, order: 0)
            try MessageAttachments.upsert(db, slot, conversationId: rig.conversation, sentAt: 101,
                                          receivedAt: 101, messageType: "outgoing", a)
            var preview = Signalservice_Preview()
            preview.image = a.pointer()
            message.preview = [preview]
            let held = try #require(UploadGrant(data: message, messageId: id, chat: rig.conversation,
                                                peers: Array(rig.members.prefix(2)), group: rig.keys.groupId))
            return (id,held)
        }
        func grant(_ peers: [String]) -> @Sendable () throws -> Void {
            rig.group.sender.authorization(to: nil, groupId: rig.keys.groupId, messageIds: [id],
                                            recipients: peers, media: media)
        }
        let held = grant([rig.members[0]])
        try held()
        try grant(Array(rig.members.prefix(2)))()
        #expect(throws: JobError.self) { try grant(rig.members)() }
        try await store.pool.write { db in
            var state = GroupV2State()
            state.membersV2 = [GroupMember(aci: account.aci, role: 1, joinedAtVersion: 0)]
            try GroupStore.save(db, conversationId: rig.conversation, state: state, ourAci: account.aci)
        }
        #expect(throws: SendError.notAMember(rig.members[0])) { try held() }
    }

    @Test func arrayExtraction() throws {
        let values: [Int64] = [.min,-1,0,1,2,3,.max-1,.max]
        var cases = [String](), output = [String]()
        for limit in values {
            for rows in [[],[Int64(0)],[1,2],[2,1],[.max,0],[.max,1],[1,-1],[1,2,3]] {
                for last in values {
                    let costs = rows + [last]
                    cases.append("cost " + ([limit] + costs).map(String.init).joined(separator: " "))
                    output.append(String(ResourceAccounting.fits(costs, limit: limit)))
                }
            }
        }
        #expect(try replay(cases) == output)
    }
}
