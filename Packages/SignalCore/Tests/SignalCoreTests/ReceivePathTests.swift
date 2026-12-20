// What the receive path lets in, held to Signal-Desktop's MessageReceiver (unsealEnvelope,
// validateUnsealedEnvelope, innerDecrypt, decryptEnvelope) and to its decryption-error
// handling (util/handleRetry, jobs/helpers/sendResendRequest).

import Foundation
import GRDB
import LibSignalClient
import SignalProtos
import Testing
@testable import SignalCore

@Suite struct ReceivePathTests {
    /// An envelope as the server would deliver it.
    private func envelope(_ c: LinkedClient, type: Signalservice_Envelope.TypeEnum, from source: String? = nil, device: UInt32 = 1,
                          to destination: String? = nil, content: Data, timestamp: UInt64 = TestClock.next(), serverTimestamp: UInt64? = nil,
                          story: Bool = false) -> Signalservice_Envelope {
        var e = Signalservice_Envelope()
        e.type = type
        if type != .unidentifiedSender {
            e.sourceServiceID = source ?? c.aliceAci
            e.sourceDeviceID = device
        }
        e.destinationServiceID = destination ?? c.account.aci
        e.clientTimestamp = timestamp
        e.serverTimestamp = serverTimestamp ?? timestamp
        e.serverGuid = UUID().uuidString.lowercased()
        e.content = content
        e.story = story
        return e
    }

    /// Runs one envelope through the receiver and returns why it failed, if it did.
    /// Hands `e` to the receiver. Expecting a failure, waits for it (an event, not a fixed time:
    /// under the full QA run a short wait overran) and returns its reason; otherwise returns nil
    /// at once, and the test checks `failures(c, e)` after the event it expects.
    private func deliver(_ c: LinkedClient, _ e: Signalservice_Envelope, failing: Bool = true) async throws -> String? {
        let bytes = try e.serializedData()
        c.receiver.queue.sync { c.receiver.handleIncoming(bytes, serverDeliveryTimestamp: e.serverTimestamp, sendAck: {}) }
        guard failing else { return nil }
        let failed = try? await c.log.waitFor("failure") {
            if case .failed(let guid, _) = $0 { guid == e.serverGuid } else { false }
        }
        if case .failed(_, let reason)? = failed { return reason }
        return nil
    }

    private func failures(_ c: LinkedClient, _ e: Signalservice_Envelope) async -> Int {
        await c.log.events.filter { if case .failed(let guid, _) = $0 { guid == e.serverGuid } else { false } }.count
    }

    /// PlaintextContent's wire form: 0xC0, the Content, the 0x80 padding boundary.
    private func plaintextContent(_ content: Signalservice_Content) throws -> Data {
        Data([0xC0]) + (try content.serializedData()) + Data([0x80])
    }

    private func textContent(_ body: String, timestamp: UInt64) -> Signalservice_Content {
        var data = Signalservice_DataMessage()
        data.body = body
        data.timestamp = timestamp
        var content = Signalservice_Content()
        content.dataMessage = data
        return content
    }

    private func count(_ c: LinkedClient, _ sql: String, _ arguments: StatementArguments = []) async throws -> Int {
        try await c.database.pool.read { db in try Int.fetchOne(db, sql: sql, arguments: arguments) ?? 0 }
    }

    // MARK: unencrypted content

    /// An envelope marked PLAINTEXT_CONTENT carries no proof of who wrote it. Upstream takes
    /// only a retry request from it; a chat message in a contact's name must not get in.
    @Test func unencryptedEnvelopeCannotCarryAMessage() async throws {
        try await LinkedClient.with { c in
            try await c.receiveFromAlice("a real one")
            let t = TestClock.next()
            let forged = envelope(c, type: .plaintextContent, content: try plaintextContent(textContent("forged by the server", timestamp: t)), timestamp: t)
            let reason = try #require(try await deliver(c, forged))
            #expect(reason.contains("unencrypted"))
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE body = 'forged by the server'") == 0)

            // Nor a sync message "from our phone" (which could rewrite verification, blocks, keys…).
            var sent = Signalservice_SyncMessage.Sent()
            sent.timestamp = t + 1
            sent.destinationServiceID = c.aliceAci
            sent.message = textContent("words put in our mouth", timestamp: t + 1).dataMessage
            var sync = Signalservice_SyncMessage()
            sync.sent = sent
            var content = Signalservice_Content()
            content.syncMessage = sync
            let fromPhone = envelope(c, type: .plaintextContent, from: c.account.aci, device: 1, content: try plaintextContent(content), timestamp: t + 1)
            #expect(try #require(try await deliver(c, fromPhone)).contains("unencrypted"))
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE body = 'words put in our mouth'") == 0)
        }
    }

    @Test func unencryptedRetryRequestIsAccepted() async throws {
        try await LinkedClient.with { c in
            let (_, t) = try await c.messenger.sendText("resend me", to: c.aliceAci)
            _ = try await c.waitForMessage(to: "alice")
            try await c.jobs.waitUntilIdle()
            let request = try DecryptionErrorMessage(originalMessageBytes: Data([0]), type: .senderKey, timestamp: t, originalSenderDeviceId: c.account.deviceId)
            let e = envelope(c, type: .plaintextContent, content: PlaintextContent(request).serialize())
            _ = try await deliver(c, e, failing: false)
            _ = try await c.log.waitFor("retry request") { if case .decryptionErrorReported(_, _, t, _) = $0 { true } else { false } }
            #expect(await failures(c, e) == 0)
            let again = try await c.waitForMessage(to: "alice")
            #expect(again.body == "resend me" && again.timestamp == t)
        }
    }

    // MARK: envelope rules

    @Test func envelopeAddressingRules() async throws {
        try await LinkedClient.with { c in
            let pni = try #require(c.account.pniServiceId)
            // Our PNI takes nothing but the pre-key message that opens a session.
            for type in [Signalservice_Envelope.TypeEnum.doubleRatchet, .plaintextContent, .unidentifiedSender] {
                let reason = try #require(try await deliver(c, envelope(c, type: type, to: pni, content: Data([1, 2, 3]))))
                #expect(reason.contains("on PNI"), "\(type): \(reason)")
            }
            // An unsealed envelope never comes *from* a PNI.
            let fromPni = envelope(c, type: .prekeyMessage, from: "PNI:" + UUID().uuidString.lowercased(), content: Data([1, 2, 3]))
            #expect(try #require(try await deliver(c, fromPni)).contains("source is a PNI"))
            // Sealed sender needs the server's timestamp: the certificate expiry is checked against it.
            let undated = envelope(c, type: .unidentifiedSender, content: Data([1, 2, 3]), serverTimestamp: 0)
            #expect(try #require(try await deliver(c, undated)).contains("serverTimestamp"))
            // Addressed to somebody else entirely.
            let stray = envelope(c, type: .doubleRatchet, to: UUID().uuidString.lowercased(), content: Data([1, 2, 3]))
            #expect(try #require(try await deliver(c, stray)).contains("destination"))
            // None of these is a decryption failure worth a retry request.
            #expect(try await count(c, "SELECT count(*) FROM jobs WHERE data LIKE '%ResendRequest%'") == 0)
        }
    }

    /// `story=true` gets an envelope past the sealed-sender access key, so upstream only takes
    /// stories, group story replies and deletes from it.
    @Test func storyFlagOnlyCarriesStories() async throws {
        try await LinkedClient.with { c in
            func dispatch(_ content: Signalservice_Content, story: Bool, timestamp: UInt64) async throws -> [ReceiveEvent] {
                let d = MessageReceiver.Decrypted(sender: c.aliceAci, senderDevice: 1, content: content, sealed: true, groupId: nil)
                let e = envelope(c, type: .unidentifiedSender, content: Data(), timestamp: timestamp, story: story)
                return try await c.database.pool.write { db in try c.receiver.dispatch(d, envelope: e, db) }
            }
            let t = TestClock.next()
            await #expect(throws: ReceiveError.self) { try await dispatch(textContent("not a story", timestamp: t), story: true, timestamp: t) }
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE body = 'not a story'") == 0)
            var receipt = Signalservice_ReceiptMessage()
            receipt.type = .read
            receipt.timestamp = [t]
            var receiptContent = Signalservice_Content()
            receiptContent.receiptMessage = receipt
            await #expect(throws: ReceiveError.self) { try await dispatch(receiptContent, story: true, timestamp: t) }

            // The same message without the flag is an ordinary message.
            _ = try await dispatch(textContent("not a story", timestamp: t), story: false, timestamp: t)
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE body = 'not a story'") == 1)
            // A delete-for-everyone may ride on the flag.
            var delete = Signalservice_DataMessage()
            delete.timestamp = t + 1
            delete.delete.targetSentTimestamp = t
            var deleteContent = Signalservice_Content()
            deleteContent.dataMessage = delete
            _ = try await dispatch(deleteContent, story: true, timestamp: t + 1)
        }
    }

    @Test func nothingFromABlockedSenderIsProcessed() async throws {
        try await LinkedClient.with { c in
            let (_, sentAt) = try await c.messenger.sendText("to alice", to: c.aliceAci)
            _ = try await c.waitForMessage(to: "alice")
            try await c.jobs.waitUntilIdle()
            try await c.database.pool.write { db in try BlockedList.serviceIds.save(db, [(id: c.aliceAci, blockedAt: MessageStore.now())]) }

            func dispatch(_ content: Signalservice_Content) async throws -> [ReceiveEvent] {
                let d = MessageReceiver.Decrypted(sender: c.aliceAci, senderDevice: 1, content: content, sealed: true, groupId: nil)
                let e = envelope(c, type: .unidentifiedSender, content: Data())
                return try await c.database.pool.write { db in try c.receiver.dispatch(d, envelope: e, db) }
            }
            var receipt = Signalservice_ReceiptMessage()
            receipt.type = .read
            receipt.timestamp = [sentAt]
            var content = Signalservice_Content()
            content.receiptMessage = receipt
            #expect(try await dispatch(content).isEmpty)
            #expect(try await c.sendStatus(sentAt, conversationWith: c.aliceAci) == "Sent")   // not "Read"
            var call = Signalservice_Content()
            call.callMessage = Signalservice_CallMessage()
            #expect(try await dispatch(call).isEmpty)
            var typing = Signalservice_Content()
            typing.typingMessage.action = .started
            #expect(try await dispatch(typing).isEmpty)
        }
    }

    // MARK: decryption errors

    /// A message we cannot decrypt is not silently lost: the sender is asked for it again
    /// (unencrypted, as the session may be the problem) and the chat shows a delivery issue.
    @Test func undecryptableMessageAsksTheSenderToResend() async throws {
        try await LinkedClient.with { c in
            try await c.receiveFromAlice("first")
            // Our side of the session is gone (a restored backup, a lost write…).
            try await c.database.pool.write { db in try db.execute(sql: "DELETE FROM sessions WHERE serviceId = ?", arguments: [c.aliceAci]) }
            let t = TestClock.next()
            try await c.server.call("sendText", ["from": "alice", "text": "you cannot read this", "timestamp": t])

            let request = try await c.server.json("waitForDecryptionError", ["account": "alice"])
            #expect((request["timestamp"] as? Int).map(UInt64.init) == t)
            #expect(request["senderDevice"] as? Int == 1)   // alice's device, whose message failed
            #expect(request["source"] as? String == c.account.aci)
            try await c.jobs.waitUntilIdle()
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE body = 'you cannot read this'") == 0)
            // An unsealed message has no content hint: upstream shows the delivery issue at once.
            try await c.eventually("delivery issue") { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM messages WHERE type = 'delivery-issue' AND sourceServiceId = ?", arguments: [c.aliceAci]) == 1
            }
        }
    }

    @Test func retryRequestsAreLimitedAndSkippedWhereUpstreamSkipsThem() async throws {
        try await LinkedClient.with { c in
            @Sendable func failure(_ error: Error, sender: String? = nil, toPni: Bool = false) -> MessageReceiver.DecryptionFailure {
                .init(sender: sender ?? c.aliceAci, senderDevice: 1, ciphertext: Data([0]), type: .senderKey, contentHint: nil, groupId: nil,
                      toPni: toPni, underlying: error)
            }
            func requests(after body: @Sendable (Database) throws -> Void) async throws -> Int {
                try await c.database.pool.write { db in
                    try db.execute(sql: "DELETE FROM jobs")
                    try body(db)
                    return try Int.fetchOne(db, sql: "SELECT count(*) FROM jobs WHERE data LIKE '%ResendRequest%'") ?? 0
                }
            }
            let e = envelope(c, type: .doubleRatchet, content: Data([0]))
            let broken = SignalError.invalidMessage("bad mac")
            // Upstream RETRY_LIMIT: five requests for one message, then no more.
            let limited = try await requests { db in for _ in 0..<8 { try c.receiver.requestResend(db, failure(broken), envelope: e) } }
            #expect(limited == 5)

            let other = envelope(c, type: .doubleRatchet, content: Data([0]))
            let duplicate = try await requests { db in try c.receiver.requestResend(db, failure(SignalError.duplicatedMessage("again")), envelope: other) }
            let onPni = try await requests { db in try c.receiver.requestResend(db, failure(broken, toPni: true), envelope: other) }
            let fromPni = try await requests { db in
                try c.receiver.requestResend(db, failure(broken, sender: "PNI:" + UUID().uuidString.lowercased()), envelope: other)
            }
            let blocked = try await requests { db in
                try BlockedList.serviceIds.save(db, [(id: c.aliceAci, blockedAt: nil)])
                try c.receiver.requestResend(db, failure(broken), envelope: other)
            }
            #expect(duplicate == 0 && onPni == 0 && fromPni == 0 && blocked == 0)
        }
    }

    /// A resendable message (the sender keeps it and will send it again): nothing is shown
    /// while we wait; a delivery issue appears only if it has not come within the hour.
    @Test func resendableMessageWaitsBeforeShowingADeliveryIssue() async throws {
        try await LinkedClient.with { c in
            try await c.receiveFromAlice("first")
            let e = envelope(c, type: .unidentifiedSender, content: Data([0]))
            try await c.database.pool.write { db in
                let failure = MessageReceiver.DecryptionFailure(sender: c.aliceAci, senderDevice: 1, ciphertext: Data([0]), type: .senderKey,
                                                                contentHint: .resendable, groupId: nil, toPni: false,
                                                                underlying: SignalError.invalidMessage("no sender key"))
                try c.receiver.requestResend(db, failure, envelope: e)
            }
            c.jobs.poke()
            let request = try await c.server.json("waitForDecryptionError", ["account": "alice"])
            #expect((request["timestamp"] as? Int).map(UInt64.init) == e.clientTimestamp)
            try await c.jobs.waitUntilIdle()

            let waiting = try await c.database.pool.read { db in try RetryPlaceholders.items(db) }
            #expect(waiting.count == 1 && waiting.first?.sentAt == e.clientTimestamp && waiting.first?.senderAci == c.aliceAci)
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE type = 'delivery-issue'") == 0)

            let maintenance = Maintenance(database: c.database, store: nil, keyTransparency: nil)
            try await maintenance.runOnce(now: MessageStore.now() + RetryPlaceholders.lifespan / 2)
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE type = 'delivery-issue'") == 0)   // still within the hour
            try await maintenance.runOnce(now: MessageStore.now() + RetryPlaceholders.lifespan + 1000)
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE type = 'delivery-issue' AND sourceServiceId = ?", [c.aliceAci]) == 1)
            #expect(try await c.database.pool.read { db in try RetryPlaceholders.items(db) }.isEmpty)
        }
    }

    /// The resent message arrives: it takes the place where it first failed, unless the chat
    /// has been opened in the meantime (then it simply comes last, where the reader is).
    @Test func resentMessageTakesItsOriginalPlace() async throws {
        try await LinkedClient.with { c in
            try await c.receiveFromAlice("first")
            let conversationId = try await c.database.pool.write { db in try MessageStore.privateConversation(db, serviceId: c.aliceAci) }
            func arrive(_ body: String, opened: Bool) async throws -> Int64? {
                let t = TestClock.next()
                try await c.database.pool.write { db in
                    try RetryPlaceholders.add(db, .init(conversationId: conversationId, sentAt: t, receivedAt: 1_000, receivedAtCounter: 5,
                                                        senderAci: c.aliceAci, wasOpened: nil))
                }
                if opened { try await c.messenger.conversationOpened(conversationId) }
                let d = MessageReceiver.Decrypted(sender: c.aliceAci, senderDevice: 1, content: textContent(body, timestamp: t), sealed: true, groupId: nil)
                let e = envelope(c, type: .unidentifiedSender, content: Data(), timestamp: t)
                _ = try await c.database.pool.write { db in try c.receiver.dispatch(d, envelope: e, db) }
                return try await c.database.pool.read { db in try Int64.fetchOne(db, sql: "SELECT received_at FROM messages WHERE body = ?", arguments: [body]) }
            }
            #expect(try await arrive("resent, unread chat", opened: false) == 5)
            let later = try #require(try await arrive("resent, chat was opened", opened: true))
            #expect(later > 5)
            #expect(try await c.database.pool.read { db in try RetryPlaceholders.items(db) }.isEmpty)   // either way we stop waiting
        }
    }

    /// When the sender cannot be asked, the session with that device is reset instead: once
    /// an hour at most, and the chat says so each time.
    @Test func automaticSessionResetIsRateLimited() async throws {
        try await LinkedClient.with { c in
            try await c.receiveFromAlice("first")
            func live() async throws -> Int {
                try await c.database.pool.read { db in try c.messenger.sender.activeDevices(db, serviceId: c.aliceAci).count }
            }
            #expect(try await live() == 1)
            try await c.messenger.automaticSessionReset(sender: c.aliceAci, device: 1)
            // Archived, and the NullMessage that follows opened a new one.
            #expect(try await c.server.json("pendingMessages", ["account": "alice"])["count"] as? Int == 0)
            #expect(try await live() == 1)
            let first = try await c.database.pool.read { db in try Data.fetchOne(db, sql: "SELECT record FROM sessions WHERE serviceId = ?", arguments: [c.aliceAci]) }
            try await c.messenger.automaticSessionReset(sender: c.aliceAci, device: 1)
            let second = try await c.database.pool.read { db in try Data.fetchOne(db, sql: "SELECT record FROM sessions WHERE serviceId = ?", arguments: [c.aliceAci]) }
            #expect(first == second)   // no second reset within the hour
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE type = 'chat-session-refreshed'") == 2)
        }
    }

    // MARK: groups

    private func groupContent(_ body: String, masterKey: Data, revision: UInt32 = 0, timestamp: UInt64) -> Signalservice_Content {
        var content = textContent(body, timestamp: timestamp)
        content.dataMessage.groupV2.masterKey = masterKey
        content.dataMessage.groupV2.revision = revision
        return content
    }

    /// Upstream handleDataMessage: "Received message destined for group, which we or the sender
    /// are not a part of. Dropping." (also for stories, which need no access key), terminated
    /// groups, and announcement-only groups unless the sender is an admin.
    @Test func whoMayPostIntoAGroup() {
        let us = GroupActionTests.us, alice = GroupActionTests.alice, bob = GroupActionTests.bob, stranger = UUID().uuidString.lowercased()
        var s = GroupV2State()
        s.membersV2 = [GroupMember(aci: us, role: GroupRole.default, joinedAtVersion: 0), GroupMember(aci: alice, role: GroupRole.administrator, joinedAtVersion: 0),
                       GroupMember(aci: bob, role: GroupRole.default, joinedAtVersion: 0)]
        s.pendingMembersV2 = [GroupPendingMember(serviceId: stranger, addedByUserId: alice, timestamp: 1, role: GroupRole.default)]
        #expect(MessageReceiver.mayPost(alice, in: s, ourAci: us) && MessageReceiver.mayPost(bob, in: s, ourAci: us))
        #expect(!MessageReceiver.mayPost(stranger, in: s, ourAci: us))              // invited, not a member
        var announcements = s
        announcements.announcementsOnly = true
        #expect(MessageReceiver.mayPost(alice, in: announcements, ourAci: us) && !MessageReceiver.mayPost(bob, in: announcements, ourAci: us))
        var terminated = s
        terminated.terminated = true
        #expect(!MessageReceiver.mayPost(alice, in: terminated, ourAci: us))
        var removed = s
        removed.membersV2.removeAll { $0.aci == us }
        #expect(!MessageReceiver.mayPost(alice, in: removed, ourAci: us))
    }

    /// A group we have no state for is refreshed before its message is judged (the receive
    /// transaction rolls back and the envelope waits). Judged without state, because the
    /// refresh found nothing, the message is dropped. No conversation is created for it, by
    /// an edit either.
    @Test func unknownGroupIsRefreshedBeforeItsMessage() async throws {
        try await LinkedClient.with { c in
            let masterKey = try GroupKeys.generate().masterKey
            let t = TestClock.next()
            let d = MessageReceiver.Decrypted(sender: c.aliceAci, senderDevice: 1, content: groupContent("unknown group", masterKey: masterKey, timestamp: t),
                                              sealed: true, groupId: nil)
            let e = envelope(c, type: .unidentifiedSender, content: Data(), timestamp: t)
            await #expect(throws: GroupRefreshNeeded.self) { try await c.database.pool.write { db in try c.receiver.dispatch(d, envelope: e, db) } }
            #expect(try await c.database.pool.write { db in try c.receiver.dispatch(d, envelope: e, db, groupRefreshed: true) }.isEmpty)
            var editing = Signalservice_Content()
            editing.editMessage.targetSentTimestamp = t
            editing.editMessage.dataMessage = groupContent("edited", masterKey: masterKey, timestamp: t + 1).dataMessage
            let edit = editing
            let editEvents = try await c.database.pool.write { db in
                try c.receiver.dispatch(.init(sender: c.aliceAci, senderDevice: 1, content: edit, sealed: true, groupId: nil),
                                        envelope: envelope(c, type: .unidentifiedSender, content: Data(), timestamp: t + 1), db)
            }
            #expect(editEvents.isEmpty)
            #expect(try await count(c, "SELECT count(*) FROM conversations WHERE type = 'group'") == 0)
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE body IN ('unknown group', 'edited')") == 0)
        }
    }

    /// bob has the group's master key but is not a member: his message, story and typing stay
    /// out, the members' get in.
    @Test func nonMembersCannotPostIntoAGroup() async throws {
        try await LinkedClient.with { c in
            let bob = try await c.server.json("addAccount", ["name": "bob"])
            let bobAci = try #require(bob["aci"] as? String).lowercased()
            let g = try await c.server.json("createGroup", ["title": "Mock club"])
            let groupId = try #require(g["id"] as? String), masterKey = try #require(Data(base64Encoded: g["masterKey"] as! String))
            _ = try await c.server.json("sendGroupText", ["groupId": groupId, "text": "hi group", "timestamp": TestClock.next()])
            _ = try await c.log.waitFor("group update") { if case .other("groupUpdated", _) = $0 { true } else { false } }
            try await c.server.call("sendGroupText", ["from": "bob", "groupId": groupId, "text": "from outside", "timestamp": TestClock.next()])
            try await c.server.call("sendStory", ["from": "bob", "text": "outside story", "timestamp": TestClock.next(), "groupId": groupId])
            _ = try await c.receiveFromAlice("after")   // processed in order: bob's were judged before it
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE body = 'hi group'") == 1)
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE body = 'from outside'") == 0)
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE type = 'story'") == 0)

            let groupIdBytes = try GroupKeys(masterKey: masterKey).groupId
            func typing(from sender: String) async throws -> [ReceiveEvent] {
                var content = Signalservice_Content()
                content.typingMessage.action = .started
                content.typingMessage.timestamp = TestClock.next()
                content.typingMessage.groupID = groupIdBytes
                let d = MessageReceiver.Decrypted(sender: sender, senderDevice: 1, content: content, sealed: true, groupId: nil)
                return try await c.database.pool.write { db in try c.receiver.dispatch(d, envelope: envelope(c, type: .unidentifiedSender, content: Data()), db) }
            }
            #expect(try await typing(from: bobAci).isEmpty)
            #expect(try await typing(from: c.aliceAci).contains { if case .typing = $0 { true } else { false } })
        }
    }

    /// A group alice and bob are in, we are not: the refresh hears so from the group server and
    /// neither her message nor her story to it gets in. A message that waited for a refresh keeps
    /// its place: the one sent after it is processed after it.
    @Test func aGroupWeAreNotInStaysOut() async throws {
        try await LinkedClient.with { c in
            _ = try await c.server.json("addAccount", ["name": "bob"])
            let g = try await c.server.json("createGroup", ["title": "Not ours", "members": ["alice", "bob"]])
            let groupId = try #require(g["id"] as? String), masterKey = try #require(Data(base64Encoded: g["masterKey"] as! String))
            try await c.server.call("sendGroupText", ["groupId": groupId, "text": "not for us", "timestamp": TestClock.next()])
            try await c.server.call("sendStory", ["text": "not ours either", "timestamp": TestClock.next(), "groupId": groupId])
            _ = try await c.receiveFromAlice("after")
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE body IN ('not for us', 'not ours either') OR type = 'story'") == 0)
            let stored = try await c.database.pool.read { db in try GroupStore.find(db, groupId: GroupKeys(masterKey: masterKey).groupId) }
            if let stored {
                #expect(stored.state == nil)
                let left = try await c.database.pool.read { db in
                    try Bool.fetchOne(db, sql: "SELECT json ->> '$.left' FROM conversations WHERE id = ?", arguments: [stored.conversationId])
                }
                #expect(left == true)
            }

            // Ours: the first message waits for the group's first fetch, the next 1:1 text after it.
            let ours = try await c.server.json("createGroup", ["title": "Ours"])
            let oursId = try #require(ours["id"] as? String)
            let first = TestClock.next()
            try await c.server.call("sendGroupText", ["groupId": oursId, "text": "first in group", "timestamp": first])
            let (_, second) = try await c.receiveFromAlice("second, 1:1")
            let order = try await c.database.pool.read { db in
                try Int64.fetchAll(db, sql: "SELECT sent_at FROM messages WHERE type = 'incoming' AND sent_at IN (?, ?) ORDER BY received_at",
                                   arguments: [Int64(first), Int64(second)])
            }
            #expect(order == [Int64(first), Int64(second)])
        }
    }

    // MARK: upstream's limits and story rules

    private func dispatch(_ c: LinkedClient, _ content: Signalservice_Content, from sender: String? = nil, timestamp: UInt64) async throws -> [ReceiveEvent] {
        let d = MessageReceiver.Decrypted(sender: sender ?? c.aliceAci, senderDevice: 1, content: content, sealed: true, groupId: nil)
        let e = envelope(c, type: .unidentifiedSender, content: Data(), timestamp: timestamp)
        return try await c.database.pool.write { db in try c.receiver.dispatch(d, envelope: e, db) }
    }

    /// processDataMessage and #handleDataMessage: a body past 2 KiB and unknown flags drop the
    /// message, as does one with nothing to show; a legacy end-session is kept without its
    /// body, and one needing a newer app is kept even when empty; past 32 attachments, the
    /// first preview and the first quoted attachment are ignored.
    @Test func messagesAreHeldToUpstreamLimits() async throws {
        try await LinkedClient.with { c in
            func text(_ body: String, _ change: (inout Signalservice_DataMessage) -> Void = { _ in }) async throws -> UInt64 {
                let t = TestClock.next()
                var content = textContent(body, timestamp: t)
                change(&content.dataMessage)
                _ = try await dispatch(c, content, timestamp: t)
                return t
            }
            let long = String(repeating: "é", count: 1025), edge = String(repeating: "b", count: 2048)
            _ = try await text(long)
            _ = try await text(edge)
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE body = ?", [long]) == 0)
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE body = ?", [edge]) == 1)
            let endSession = try await text("end session") { $0.flags = 1 }
            _ = try await text("unknown flag") { $0.flags = 8 }
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE body IN ('end session', 'unknown flag')") == 0)
            let newer = try await text("") { $0.requiredProtocolVersion = 99 }
            let alice = try await c.database.pool.write { try MessageStore.privateConversation($0, serviceId: c.aliceAci) }
            let timeline = try await c.database.pool.read { try ConversationQueries.messages($0, conversationId: alice, limit: 100) }
            let kinds = [endSession, newer].map { t in timeline.first { $0.sentAt == Int64(t) }?.notice }
            #expect(kinds == [.resetSession, .unsupported(canProcessNow: false)])
            // Their notifications say so (getNotificationDataForMessage), not an empty body.
            let keys = try await c.database.pool.read { db in
                try [endSession, newer].map { t in
                    try MessageStore.find(db, author: c.aliceAci, sentAt: t).flatMap { try NotificationPolicy.pending(db, messageId: $0, ourAci: c.account.aci) }?
                        .noticeTextKey
                }
            }
            #expect(keys == ["icu:sessionEnded", "icu:message--getDescription--unsupported-message"])
            let quoteOnly = try await text("") { $0.quote.id = 1; $0.quote.authorAci = c.aliceAci; $0.quote.text = "quoted" }
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE sent_at = ?", [Int64(quoteOnly)]) == 0)

            func pointer(_ i: Int) -> Signalservice_AttachmentPointer {
                var a = Signalservice_AttachmentPointer()
                a.cdnKey = "key\(i)"
                a.cdnNumber = 2
                a.key = Data(repeating: 1, count: 64)
                a.digest = Data(repeating: 2, count: 32)
                a.size = 10
                a.contentType = "image/jpeg"
                return a
            }
            // 40 photos: the first 32 are kept (ATTACHMENT_MAX).
            _ = try await text("many") { $0.attachments = (0..<40).map(pointer) }
            #expect(try await count(c, "SELECT count(*) FROM message_attachments WHERE messageId = (SELECT id FROM messages WHERE body = 'many')") == 32)
            _ = try await text("https://signal.org/a https://signal.org/b") { m in
                for url in ["https://signal.org/a", "https://signal.org/b"] {
                    var p = Signalservice_Preview()
                    p.url = url
                    p.title = "title"
                    m.preview.append(p)
                }
                m.quote.id = 1
                m.quote.authorAci = c.aliceAci
                m.quote.text = "quoted"
                m.quote.attachments = (0..<3).map { _ in
                    var q = Signalservice_DataMessage.Quote.QuotedAttachment()
                    q.contentType = "image/png"
                    return q
                }
            }
            let previews = try await count(c, "SELECT json_array_length(json -> '$.preview') FROM messages WHERE body = 'https://signal.org/a https://signal.org/b'")
            let quoted = try await count(c, "SELECT json_array_length(json -> '$.quote.attachments') FROM messages WHERE body = 'https://signal.org/a https://signal.org/b'")
            #expect(previews == 1)
            #expect(quoted == 1)
        }
    }

    /// #decryptAndProcess and findStoryMessage: no stories or story replies while stories are
    /// off; 1:1 ones only from someone we share our profile with; a reply belongs to one of our
    /// stories only if its sender was sent that story.
    @Test func storiesAndRepliesFollowUpstreamRules() async throws {
        try await LinkedClient.with { c in
            func sharing(_ on: Bool) async throws {
                try await c.database.pool.write { db in
                    let id = try MessageStore.privateConversation(db, serviceId: c.aliceAci)
                    try db.execute(sql: "UPDATE conversations SET json = json_set(json, '$.profileSharing', json(?)) WHERE id = ?",
                                   arguments: [on ? "true" : "false", id])
                }
            }
            func story(_ text: String) async throws {
                let t = TestClock.next()
                var content = Signalservice_Content()
                content.storyMessage.textAttachment.text = text
                _ = try await dispatch(c, content, timestamp: t)
            }
            func reply(_ body: String, to sentAt: UInt64) async throws {
                let t = TestClock.next()
                var content = textContent(body, timestamp: t)
                content.dataMessage.storyContext.authorAci = c.account.aci
                content.dataMessage.storyContext.sentTimestamp = sentAt
                _ = try await dispatch(c, content, timestamp: t)
            }
            /// nil: no such message; .some(nil): a message that is not a story reply.
            func storyIdOf(_ body: String) async throws -> String?? {
                try await c.database.pool.read { db -> String?? in
                    guard try Int.fetchOne(db, sql: "SELECT count(*) FROM messages WHERE body = ?", arguments: [body]) ?? 0 > 0 else { return nil }
                    return .some(try String.fetchOne(db, sql: "SELECT storyId FROM messages WHERE body = ?", arguments: [body]))
                }
            }
            // Our story, sent to bob alone.
            let bob = UUID().uuidString.lowercased()
            let ourStoryAt = TestClock.next()
            let ourStory = try await c.database.pool.write { db -> String in
                let ours = try MessageStore.privateConversation(db, serviceId: c.account.aci)
                var s = Signalservice_StoryMessage()
                s.textAttachment.text = "our story"
                s.allowsReplies = true
                let bobConversation = try MessageStore.privateConversation(db, serviceId: bob)
                return try #require(try StoryStore.insert(db, .init(conversationId: ours, source: c.account.aci, sourceDevice: 1, sentAt: ourStoryAt,
                                                                     serverTimestamp: nil, serverGuid: nil, story: s, outgoing: true,
                                                                     sendState: [bobConversation: ["status": "Sent"]])))
            }

            try await sharing(false)
            try await story("from a stranger")
            try await reply("reply from a stranger", to: ourStoryAt)
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE type = 'story' AND sourceServiceId = ?", [c.aliceAci]) == 0)
            #expect(try await storyIdOf("reply from a stranger") == nil)

            try await sharing(true)
            try await reply("not sent our story", to: ourStoryAt)
            #expect(try await storyIdOf("not sent our story") == .some(nil))   // a plain message, not a story reply
            try await c.database.pool.write { db in
                let alice = try MessageStore.privateConversation(db, serviceId: c.aliceAci)
                try db.execute(sql: "UPDATE messages SET json = json_set(json, '$.sendStateByConversationId.' || ?, json('{\"status\":\"Sent\"}')) WHERE id = ?",
                               arguments: [alice, ourStory])
            }
            try await reply("sent our story", to: ourStoryAt)
            #expect(try await storyIdOf("sent our story") == .some(ourStory))
            try await story("from a friend")
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE type = 'story' AND sourceServiceId = ?", [c.aliceAci]) == 1)

            try await c.database.pool.write { db in try Items.set(db, "hasStoriesDisabled", true) }
            try await story("stories are off")
            try await reply("reply while stories are off", to: ourStoryAt)
            #expect(try await count(c, "SELECT count(*) FROM messages WHERE type = 'story' AND sourceServiceId = ?", [c.aliceAci]) == 1)
            #expect(try await storyIdOf("reply while stories are off") == nil)
        }
    }

    /// A blocked group is dropped before its group is fetched (upstream isGroupBlocked comes
    /// first): its messages neither wait for a refresh nor bring the group in.
    @Test func aBlockedGroupIsNotFetchedForItsMessages() async throws {
        try await LinkedClient.with { c in
            let masterKey = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            let t = TestClock.next()
            await #expect(throws: GroupRefreshNeeded.self) { try await dispatch(c, groupContent("unknown group", masterKey: masterKey, timestamp: t), timestamp: t) }
            try await c.database.pool.write { db in
                try BlockedList.groups.save(db, [(id: try GroupKeys(masterKey: masterKey).groupId.base64EncodedString(), blockedAt: MessageStore.now())])
            }
            #expect(try await dispatch(c, groupContent("blocked group", masterKey: masterKey, timestamp: t), timestamp: t).isEmpty)
            #expect(try await count(c, "SELECT count(*) FROM conversations WHERE type = 'group'") == 0)
        }
    }
}
