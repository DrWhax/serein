// Receive rules Signal-Desktop added in 8.39: content types, blurhashes, mentions, shared
// contacts, profile keys in group changes, sender-key distribution failures.

import Foundation
import GRDB
import LibSignalClient
import SignalProtos
import Testing
@testable import SignalCore

@Suite struct Upstream839RuleTests {
    /// ts/util/getContentTypeOrOctetStream.std.ts
    @Test func contentTypes() {
        for good in ["image/jpeg", "image/svg+xml", "application/vnd.ms-excel", "a/b", "video/x-matroska", "x/" + String(repeating: "a", count: 127)] {
            #expect(MessageAttachment.contentTypeOrOctetStream(good) == good)
        }
        for bad in ["", "image", "image/", "/png", "image/png; charset=utf-8", "image/png\n", "image//png", "image/p/ng", "../../x", ".a/b", "image/\u{202E}gnp",
                    "x/" + String(repeating: "a", count: 128)] {
            #expect(MessageAttachment.contentTypeOrOctetStream(bad) == "application/octet-stream", "\(bad)")
        }
        #expect(MessageAttachment.contentTypeOrOctetStream(nil) == "application/octet-stream")
        var p = Signalservice_AttachmentPointer()
        p.contentType = "text/html; x=<script>"
        #expect(MessageAttachment(pointer: p).contentType == "application/octet-stream")
    }

    /// blurhash's isBlurhashValid: the length the first character announces.
    @Test func blurHashes() {
        #expect(MessageAttachment.validBlurHash("LEHV6nWB2yk8pyo0adR*.7kCMdnj") == "LEHV6nWB2yk8pyo0adR*.7kCMdnj")
        #expect(MessageAttachment.validBlurHash("00TSUA") == "00TSUA")      // 1×1 components
        for bad in ["", "0", "00TSU", "LEHV6nWB2yk8pyo0adR*.7kCMdn", "LEHV6nWB2yk8pyo0adR*.7kCMdnjj", "\u{1F600}0TSUA"] {
            #expect(MessageAttachment.validBlurHash(bad) == nil, "\(bad)")
        }
    }

    /// `replaceUnicodeV2`
    @Test func fileNamesLoseDirectionControls() {
        #expect(MessageAttachment.safeFileName("photo\u{202E}gpj.exe") == "photo\u{FFFD}gpj.exe")
        #expect(MessageAttachment.safeFileName("\u{200F}a\u{2067}b\u{061C}c") == "\u{FFFD}a\u{FFFD}b\u{FFFD}c")
        #expect(MessageAttachment.safeFileName("שלום مرحبا 👩‍🚀.pdf") == "שלום مرحبا 👩‍🚀.pdf")
        var p = Signalservice_AttachmentPointer()
        p.fileName = "a\u{202E}b"
        #expect(MessageAttachment(pointer: p).fileName == "a\u{FFFD}b")
    }

    /// `areAllInGroup`: our profile key goes with a group update only to members and invitees.
    @Test func groupUpdateProfileKeyAudience() {
        var state = GroupV2State()
        state.membersV2 = [GroupMember(aci: "a", role: GroupRole.default, joinedAtVersion: 0), GroupMember(aci: "b", role: GroupRole.default, joinedAtVersion: 0)]
        #expect(GroupsService.areAllInGroup(["a", "b"], state))
        #expect(GroupsService.areAllInGroup([], state))
        #expect(!GroupsService.areAllInGroup(["a", "removed"], state))
    }

    @Test func mentionsNeedAnACI() {
        let uuid = "6b8ae5a6-2a3e-4b2c-8b44-2b3f1d0c9a11"
        func json(_ set: (inout Signalservice_BodyRange) -> Void) -> [[String: Any]] {
            var r = Signalservice_BodyRange()
            r.length = 1
            set(&r)
            return MessageReceiver.bodyRangesJSON([r])
        }
        #expect(json { $0.mentionAci = uuid }.first?["mentionAci"] as? String == uuid)
        #expect(json { $0.mentionAci = "PNI:" + uuid }.isEmpty)
        #expect(json { $0.mentionAci = "not a uuid" }.isEmpty)
        #expect(json { $0.mentionAciBinary = Data([1]) + Data(repeating: 7, count: 16) }.isEmpty)     // a PNI's binary form
    }

    @Test func sharedContactEntriesAreLimited() {
        var c = Signalservice_DataMessage.Contact()
        c.number = (0..<150).map { i in var p = Signalservice_DataMessage.Contact.Phone(); p.value = "\(i)"; return p }
        c.email = (0..<150).map { i in var e = Signalservice_DataMessage.Contact.Email(); e.value = "\(i)"; return e }
        c.address = (0..<150).map { i in var a = Signalservice_DataMessage.Contact.PostalAddress(); a.city = "\(i)"; return a }
        let json = SharedContacts.json(c)
        for field in ["number", "email", "address"] { #expect((json[field] as? [[String: Any]])?.count == 100, "\(field)") }
        #expect((json["number"] as? [[String: Any]])?.last?["value"] as? String == "99")
    }

    /// `canAcceptProfileKey`: an adder cannot replace a key we know; the member itself can.
    @Test func addedMembersKeepTheirKnownProfileKey() {
        let us = "11111111-1111-4111-8111-111111111111", alice = "22222222-2222-4222-8222-222222222222", bob = "33333333-3333-4333-8333-333333333333"
        let key = Data(repeating: 7, count: 32)
        var old = GroupV2State()
        old.revision = 3
        old.membersV2 = [GroupMember(aci: us, role: GroupRole.default, joinedAtVersion: 0)]
        var add = DecryptedGroupActions(version: 4), request = DecryptedGroupActions(version: 4)
        add.addMembers = [.init(aci: bob, role: GroupRole.default, profileKey: key, joinFromInviteLink: false)]
        request.addMembersPendingAdminApproval = [.init(aci: bob, timestamp: 1, profileKey: key)]
        for base in [add, request] {
            func keys(source: String, known: Bool) -> [String: Data] {
                var d = base
                d.sourceServiceId = source
                return GroupChangeApply.apply(d, to: old, ourAci: us, hasProfileKey: { _ in known }).profileKeys
            }
            #expect(keys(source: alice, known: false) == [bob: key])
            #expect(keys(source: alice, known: true).isEmpty)
            #expect(keys(source: bob, known: true) == [bob: key])
        }
    }
}

@Suite(.serialized) struct Upstream839FlowTests {
    /// A preview matched only the cut-off link of a trimmed body: gone once the whole text is here.
    @Test func previewsAreCheckedAgainAgainstTheWholeBody() async throws {
        try await LinkedClient.with { c in
            let alice = c.aliceAci
            for (whole, kept) in [("see https://signal.org/donate-not", false), ("see https://signal.org/do and more", true)] {
                let ts = TestClock.next()
                let left = try await c.database.pool.write { db -> Int in
                    let chat = try MessageStore.privateConversation(db, serviceId: alice)
                    let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "see https://signal.org/do", sentAt: ts,
                                                               source: alice, sourceDevice: 1, serverGuid: nil, serverTimestamp: ts, unidentified: true, extra: [:]))
                    var p = Signalservice_Preview()
                    p.url = "https://signal.org/do"
                    p.title = "Signal"
                    p.image.contentType = "image/jpeg"
                    #expect(try MessageStore.storePreviews(db, messageId: id, conversationId: chat, sentAt: Int64(ts), messageType: "incoming",
                                                           body: "see https://signal.org/do", [p]) == 1)
                    try MessageStore.applyLongBody(db, messageId: id, Data(whole.utf8))
                    let json = try MessageStore.jsonObject(String.fetchOne(db, sql: "SELECT json FROM messages WHERE id = ?", arguments: [id]) ?? "{}")
                    let images = try Int.fetchOne(db, sql: "SELECT count(*) FROM message_attachments WHERE messageId = ? AND attachmentType = 'preview'",
                                                  arguments: [id]) ?? -1
                    #expect((json["preview"] != nil) == (images == 1))
                    return images
                }
                #expect(left == (kept ? 1 : 0), "\(whole)")
            }
        }
    }

    /// A sender-key distribution that does not parse is skipped; the message with it still goes
    /// through the checks and arrives (upstream #decryptAndProcess).
    @Test func badSenderKeyDistributionDoesNotDropTheMessage() async throws {
        try await LinkedClient.with { c in
            let ts = TestClock.next(), alice = c.aliceAci
            @Sendable func decrypted(_ text: String, story: Bool) -> (MessageReceiver.Decrypted, Signalservice_Envelope) {
                var m = Signalservice_DataMessage()
                m.body = text
                m.timestamp = ts
                var content = Signalservice_Content()
                content.dataMessage = m
                content.senderKeyDistributionMessage = Data([1, 2, 3])
                var e = Signalservice_Envelope()
                e.clientTimestamp = ts
                e.serverTimestamp = ts
                e.story = story
                return (.init(sender: alice, senderDevice: 1, content: content, sealed: true, groupId: nil, wasEncrypted: true), e)
            }
            let receiver = c.receiver
            let events = try await c.database.pool.write { db -> [ReceiveEvent] in
                let (d, e) = decrypted("kept", story: false)
                return try receiver.dispatch(d, envelope: e, db)
            }
            #expect(!events.contains { if case .senderKeyDistribution = $0 { true } else { false } })
            let kept = try await c.database.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM messages WHERE body = 'kept'") }
            #expect(kept == 1)
            // The story checks still apply to it.
            await #expect(throws: (any Error).self) {
                try await c.database.pool.write { db in
                    let (d, e) = decrypted("not a story", story: true)
                    _ = try receiver.dispatch(d, envelope: e, db)
                }
            }
        }
    }

    /// The waiting votes and end of a poll count in the order they came, whatever their timestamps.
    @Test func waitingPollVotesKeepTheOrderTheyCame() throws {
        let (db, _) = try LinkedClient.temporaryDatabase()
        let us = "11111111-2222-4111-8111-111111111111", alice = "22222222-2222-4222-8222-222222222222"
        try db.pool.write { db in
            let chat = try MessageStore.privateConversation(db, serviceId: alice)
            func modifier(_ kind: PendingModifier.Kind, at timestamp: UInt64, _ payload: Data = Data()) -> PendingModifier {
                PendingModifier(kind: kind, targetAuthor: alice, targetSentAt: 1000,
                                context: ModifierContext(sender: alice, timestamp: timestamp, serverTimestamp: timestamp, conversationId: chat, source: .someoneElse),
                                payload: payload, storedAt: MessageStore.now())
            }
            func vote(_ count: UInt32) throws -> Data {
                var v = Signalservice_DataMessage.PollVote()
                v.targetSentTimestamp = 1000
                v.optionIndexes = [0]
                v.voteCount = count
                return try v.serializedData()
            }
            try MessageModifiers.keep(db, modifier(.pollTerminate, at: 3000))
            try MessageModifiers.keep(db, modifier(.pollVote, at: 2000, try vote(1)))      // came after the end, dated before it
            let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "", sentAt: 1000, source: alice, sourceDevice: 1,
                                                       serverGuid: nil, serverTimestamp: nil, unidentified: false, extra: ["poll": ["question": "?", "options": ["a", "b"], "votes": []]]))
            try MessageModifiers.applyPending(db, author: alice, sentAt: 1000, ourAci: us)
            let poll = try MessageStore.jsonObject(String.fetchOne(db, sql: "SELECT json FROM messages WHERE id = ?", arguments: [id]) ?? "{}")["poll"] as? [String: Any]
            #expect(poll?["terminatedAt"] != nil && (poll?["votes"] as? [Any])?.isEmpty != false)
        }
    }

    @Test func profileAvatarAddress() {
        let url = "https://cdn3.signal.org/profiles/abc"
        #expect(ProfileAvatarURL.stored(url: url, path: "profiles/abc") == url)
        #expect(ProfileAvatarURL.stored(url: url, path: "profiles/new") == "profiles/new")      // an older client changed the path
        #expect(ProfileAvatarURL.stored(url: url, path: "") == nil)
        #expect(ProfileAvatarURL.record(url) == (url, "profiles/abc"))
        #expect(ProfileAvatarURL.record("profiles/abc") == (nil, "profiles/abc") && ProfileAvatarURL.record(nil) == (nil, ""))
    }

    /// `DELETED_ACI` is nobody: not sent to, not blocked.
    @Test func reservedServiceIds() throws {
        let (db, _) = try LinkedClient.temporaryDatabase()
        let deleted = StorageLocal.deletedAci, bob = "33333333-3333-4333-8333-333333333333"
        try db.pool.write { db in
            #expect(try GroupSender.sendableRecipients(db, [deleted, StorageLocal.signalAci, bob]) == [bob])
            let blocked = try BlockedList.serviceIds.set(db, deleted, blocked: true)
            #expect(!blocked)
            try BlockedList.serviceIds.replaceAll(db, [deleted, bob])
            #expect(try BlockedList.serviceIds.entries(db).map(\.id) == [bob])
        }
    }

    @Test func shortTitles() throws {
        let (db, _) = try LinkedClient.temporaryDatabase()
        try db.pool.write { db in
            func short(_ json: [String: Any]) throws -> String? {
                let row = try #require(try Row.fetchOne(db, sql: "SELECT 1 AS one"))
                return ConversationQueries.titleNoDefault(row, json: json, kind: .private, isShort: true)
            }
            let profile = try short(["profileName": "Ada", "profileFamilyName": "Byron"])
            let system = try short(["systemGivenName": "Augusta", "profileName": "Ada"])
            let nickname = try short(["nicknameFamilyName": "Lovelace", "profileName": "Ada"])
            let number = try short(["e164": "+15550100"]), none = try short([:])
            #expect(profile == "Ada" && system == "Augusta" && nickname == "Lovelace")
            #expect(number == "+15550100" && none == nil)
        }
    }

    /// `applyNewAvatar`: no photo of a group we were only invited to, or have not accepted.
    @Test func groupPhotoWaitsForAcceptance() throws {
        let (db, _) = try LinkedClient.temporaryDatabase()
        let us = "11111111-2222-4111-8111-111111111111", alice = "22222222-2222-4222-8222-222222222222"
        let keys = try GroupKeys(masterKey: Data(repeating: 5, count: 32))
        try db.pool.write { db in
            let id = try GroupStore.conversation(db, keys: keys).conversationId
            func url() throws -> String? { try GroupsService.avatarToDownload(db, id, ourAci: us, ourPni: nil) }
            var state = GroupV2State()
            state.avatarUrl = "groups/a"
            state.membersV2 = [GroupMember(aci: alice, role: GroupRole.administrator, joinedAtVersion: 0)]
            state.pendingMembersV2 = [GroupPendingMember(serviceId: us, addedByUserId: alice, timestamp: 1, role: GroupRole.default)]
            try GroupStore.save(db, conversationId: id, state: state, ourAci: us)
            try ConversationState.applyResponse(db, conversationId: id, .accept, ourAci: us)
            let invited = try url()
            state.pendingMembersV2 = []
            state.membersV2.append(GroupMember(aci: us, role: GroupRole.default, joinedAtVersion: 1))
            try GroupStore.save(db, conversationId: id, state: state, ourAci: us)
            let accepted = try url()
            try MessageStore.updateConversationJSON(db, conversationId: id) { $0["messageRequestResponseType"] = nil; $0["profileSharing"] = nil }
            let request = try url()
            try MessageStore.updateConversationJSON(db, conversationId: id) { json in
                json["messageRequestResponseType"] = 1
                json["avatar"] = ["url": "groups/a", "path": "x"]
            }
            let present = try url()
            #expect(invited == nil && accepted == "groups/a" && request == nil && present == nil)
        }
    }
}
