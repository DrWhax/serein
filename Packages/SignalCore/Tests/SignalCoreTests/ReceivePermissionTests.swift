// Permission changes as the app makes them (a block here, a Blocked sync from the phone), and what
// the receiver lets in afterwards. The whole decision is checked by ReceiveConformanceTests.

import Foundation
import GRDB
import LibSignalClient
import MessageParsing
import SignalProtos
import Testing
@testable import SignalCore

@Suite struct ReceivePermissionTests {
    struct Rig {
        let db: SignalDatabase
        let receiver: MessageReceiver
        let account: Account
        let alice = UUID().uuidString.lowercased()
        let number = "+14155550123"
        let chat: String

        init() throws {
            (db, _) = try LinkedClient.temporaryDatabase()
            let account = Account(aci: UUID().uuidString.lowercased(), pni: nil, number: "+14155550100", deviceId: 2, password: "pw", deviceName: "test",
                                  aciIdentity: .generate(), pniIdentity: nil, aciRegistrationId: 1, pniRegistrationId: nil, profileKey: nil, masterKey: nil,
                                  accountEntropyPool: nil, readReceipts: false)
            self.account = account
            receiver = MessageReceiver(account: account, database: db, trustRoots: [], parser: InProcessMessageParser())
            let alice = alice, number = number
            chat = try db.pool.write { db in
                try account.save(db)
                let id = try MessageStore.privateConversation(db, serviceId: alice)
                try db.execute(sql: "UPDATE conversations SET e164 = ? WHERE id = ?", arguments: [number, id])
                return id
            }
        }

        @discardableResult
        func receive(_ content: Signalservice_Content, from: String? = nil, story: Bool = false) throws -> [ReceiveEvent] {
            var e = Signalservice_Envelope()
            if case .dataMessage(let m)? = content.content { e.clientTimestamp = m.timestamp }
            e.serverTimestamp = 1
            e.story = story
            let d = MessageReceiver.Decrypted(sender: from ?? alice, senderDevice: 1, content: content, sealed: true, groupId: nil)
            return try db.pool.write { [receiver, e] in try receiver.dispatch(d, envelope: e, $0) }
        }

        /// Whether a message from Alice gets in.
        func hears(_ timestamp: UInt64) throws -> Bool {
            var c = Signalservice_Content()
            c.dataMessage.timestamp = timestamp
            c.dataMessage.body = "hello"
            return try receive(c).contains { if case .message = $0 { true } else { false } }
        }

        func blockedSync(acis: [String] = [], numbers: [String] = []) throws {
            var c = Signalservice_Content()
            c.syncMessage.blocked.acis = acis
            c.syncMessage.blocked.numbers = numbers
            try receive(c, from: account.aci)
        }
    }

    @Test func blockingStopsMessagesAndUnblockingLetsThemIn() throws {
        let rig = try Rig()
        #expect(try rig.hears(1))
        let set = { (blocked: Bool) in
            try rig.db.pool.write { try ConversationState.setBlocked($0, serviceId: rig.alice, groupId: nil, blocked) }
        }
        try set(true)
        #expect(try rig.db.pool.read { try BlockedList.numbers.blockedAt($0, rig.number).blocked && BlockedList.serviceIds.blockedAt($0, rig.alice).blocked })
        #expect(try !rig.hears(2))
        // Neither list keeps them blocked afterwards.
        try set(false)
        #expect(try rig.hears(3))
    }

    @Test func aBlockByNumberAloneCounts() throws {
        let rig = try Rig()
        try rig.db.pool.write { _ = try BlockedList.numbers.set($0, rig.number, blocked: true) }
        #expect(try !rig.hears(1))
        #expect(try rig.db.pool.read { try BlockedList.contains($0, conversationId: rig.chat) })
    }

    @Test func thePhonesBlockedListWorksByNumberToo() throws {
        let rig = try Rig()
        func response() throws -> Int? {
            try rig.db.pool.read { db in
                try Int.fetchOne(db, sql: "SELECT json ->> '$.messageRequestResponseType' FROM conversations WHERE id = ?", arguments: [rig.chat])
            }
        }
        try rig.blockedSync(numbers: [rig.number])
        #expect(try !rig.hears(1))
        // The chat says so too, not only the list.
        #expect(try response() == MessageRequestResponse.block.rawValue)
        // The same block, now by id as well, changes nothing; neither does dropping one of the two.
        try rig.blockedSync(acis: [rig.alice], numbers: [rig.number])
        #expect(try !rig.hears(2))
        try rig.blockedSync(acis: [rig.alice])
        #expect(try !rig.hears(3))
        try rig.blockedSync()
        #expect(try rig.hears(4))
        #expect(try response() == MessageRequestResponse.accept.rawValue)
    }

    /// Upstream: "groupV2 context without masterKey". Taken for a group message by the story
    /// checks and for a 1:1 message after them, it got in without our access key.
    @Test func aGroupContextWithoutItsKeyIsRefused() throws {
        let rig = try Rig()
        for key in [nil, Data(), Data([1, 2, 3])] {
            var context = Signalservice_GroupContextV2()
            context.revision = 1
            if let key { context.masterKey = key }
            var reply = Signalservice_Content()
            reply.dataMessage.timestamp = 5
            reply.dataMessage.body = "hello"
            reply.dataMessage.groupV2 = context
            reply.dataMessage.storyContext.sentTimestamp = 1
            reply.dataMessage.storyContext.authorAci = rig.alice
            var edit = Signalservice_Content()
            edit.editMessage.dataMessage = reply.dataMessage
            var story = Signalservice_Content()
            story.storyMessage.textAttachment = LinkedClient.text("story")
            story.storyMessage.group = context
            var sent = Signalservice_Content()
            sent.syncMessage.sent.destinationServiceID = rig.alice
            sent.syncMessage.sent.timestamp = 5
            sent.syncMessage.sent.message = reply.dataMessage
            for (content, from) in [(reply, nil), (edit, nil), (story, nil), (sent, rig.account.aci)] {
                #expect(throws: ReceiveError.self) { try rig.receive(content, from: from, story: from == nil) }
            }
        }
        #expect(try rig.db.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM messages") } == 0)
    }

    @Test func onlyAPrivateReplyToOurGroupMessageMayNameAGroup() {
        let us = UUID().uuidString.lowercased(), other = UUID().uuidString.lowercased()
        var quote = Signalservice_DataMessage.Quote()
        quote.authorAci = other
        #expect(MessageReceiver.mayQuote(quote, author: us, inGroup: true) && MessageReceiver.mayQuote(quote, author: us, inGroup: false))
        quote.groupID = Data(repeating: 1, count: 32)
        #expect(!MessageReceiver.mayQuote(quote, author: us, inGroup: false) && !MessageReceiver.mayQuote(quote, author: nil, inGroup: false))
        quote.authorAci = us
        #expect(MessageReceiver.mayQuote(quote, author: us, inGroup: false) && !MessageReceiver.mayQuote(quote, author: us, inGroup: true))
    }
}
