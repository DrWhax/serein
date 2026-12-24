import Foundation
import GRDB
import SignalProtos
import Testing
@testable import SignalCore

@Suite(.serialized, .enabled(if: SystemOracle.available, "build the System oracle"))
struct ProfileSubmissionTests {
    @Test func authorizationCallers() throws {
        let rows = try SystemOracle.replay((0..<32).map { "caller \($0)" }, mode: "sessionPolicy")
        for n in rows.indices {
            let review = PolicyAdapter.reviewIdentity(activeAccount: n&1 != 0, activeKey: n&2 != 0,
                reviewAccount: n&4 != 0, reviewKey: n&8 != 0, peerKey: n&16 != 0)
            let submit = PolicyAdapter.submitIdentity(sameKey: n&1 != 0, needsApproval: n&2 != 0, blocked: n&4 != 0)
            let action = PolicyAdapter.profileAction(permitted: n&1 != 0, replay: n&2 != 0, required: n&4 != 0)
            let tag = switch action { case .include: 0; case .redact: 1; case .refuse: 2 }
            let labels = "\(review == .allow ? 0 : 1) \(submit == .allow ? 0 : 1) \(tag)"
            try #require(labels == rows[n])
            // Bind the two Swift discriminators and all three profile return
            // values to the register layout used in the linked entry proofs.
            let packed = [withUnsafeBytes(of: review) { Int(unsafe $0[0]) },
                          withUnsafeBytes(of: submit) { Int(unsafe $0[0]) },
                          withUnsafeBytes(of: action) { Int(unsafe $0[0]) }]
            #expect(packed.map(String.init).joined(separator: " ") == rows[n])
        }
    }

    private func share(_ c: LinkedClient, _ value: Bool, rollback: Bool = false) async throws {
        let peer = c.aliceAci
        try await c.database.pool.write { db in
            try db.inSavepoint {
                let chat = try MessageStore.privateConversation(db, serviceId: peer)
                try MessageStore.updateConversationJSON(db, conversationId: chat) { $0["profileSharing"] = value }
                return rollback ? .rollback : .commit
            }
        }
    }

    @Test func profileRevocationSchedules() async throws {
        let rows = try SystemOracle.replay((0..<64).map { "profile \($0)" }, mode: "sessionPolicy")
        try await LinkedClient.with { c in
            let sender = c.messenger.sender, peer = c.aliceAci
            let key = try #require(c.account.profileKey)
            for n in rows.indices {
                try await share(c, n&1 != 0)
                let stamp = TestClock.next()
                var message = Signalservice_DataMessage()
                message.timestamp = stamp
                message.profileKey = key
                if n&16 != 0 { message.flags = ConversationState.profileKeyUpdateFlag }
                else { message.body = "ordinary" }
                var content = Signalservice_Content()
                content.dataMessage = message
                let raw = try content.serializedData()
                let candidate: OutgoingPayload
                if n&8 != 0 {
                    candidate = try await c.database.pool.write { db in
                        try SendLog.record(db,timestamp:stamp,contentHint:0,proto:raw,urgent:true,
                                           recipient:peer,devices:[1],messageIds:[])
                        let stored = try #require(try SendLog.find(db,recipient:peer,deviceId:1,timestamp:stamp))
                        return try stored.payload(for:peer,device:1)
                    }
                } else {
                    candidate = OutgoingPayload(content:content,timestamp:stamp)
                }
                func prepare() async throws -> (Int,OutgoingPayload?) {
                    do {
                        let held = try await sender.preparingProfile(candidate, to: peer)
                        let wire = try Signalservice_Content(serializedBytes: held.content.serializedData())
                        if wire.dataMessage.hasProfileKey {
                            try #require(wire.dataMessage.profileKey == key)
                            return (0,held)
                        }
                        try #require(wire.dataMessage.body == "ordinary" && wire.dataMessage.timestamp == stamp)
                        return (1,held)
                    } catch JobError.permanent("profile permission changed") {
                        return (2,nil)
                    }
                }
                let (made,held) = try await prepare()
                try await share(c, n&2 != 0, rollback: n&32 != 0)
                var submitted = made
                if let held {
                    let check = sender.authorization(to: peer, groupId: Data(), messageIds: [],
                        resend: held.resendAuthorization, resendTargets: [1], profileKey: held.attachedProfileKey)
                    do { try check() }
                    catch JobError.permanent("profile permission changed") { submitted = 2 }
                }
                try await share(c,n&4 != 0)
                let (retry,_) = try await prepare()
                try #require("\(made) \(submitted) \(retry)" == rows[n], "profile schedule \(n)")
            }
        }
    }

    @Test func queuedProfileWithdrawal() async throws {
        try await LinkedClient.with { c in
            try await c.receiveFromAlice("session")
            await c.jobs.stopAndWait()
            let peer = c.aliceAci
            let key = try #require(c.account.profileKey)
            let queued = try await c.messenger.sendText("from queue", to: peer, timestamp: TestClock.next())
            let job = try await c.database.pool.read { db in
                let raw = try #require(try String.fetchOne(db,sql: """
                    SELECT data FROM jobs WHERE queueType=? AND json_extract(data,'$.messageId')=?
                    """,arguments:[ConversationJob.queueType,queued.messageId]))
                return try JSONDecoder().decode(ConversationJob.self,from:Data(raw.utf8))
            }
            let plan = try #require(job.delivery)
            let gate = AsyncTestGate()
            let sender = MessageSender(account:c.account,database:c.database,socket:c.socket,trustRoots:c.server.ready.trustRoots,
                                       beforeSubmission:{ await gate.hold() })
            var content = Signalservice_Content()
            content.dataMessage.timestamp = queued.timestamp
            content.dataMessage.body = "from queue"
            content.dataMessage.profileKey = key
            var payload = OutgoingPayload(content:content,timestamp:queued.timestamp)
            payload.delivery = .queued(plan, editFiles:nil)
            let held = payload
            let prepared = try await sender.preparingProfile(held,to:peer)
            try #require(prepared.attachedProfileKey == key)
            let task = Task { try await sender.send(held,to:peer,sealed:false,messageIds:[queued.messageId]) }
            do {
                try await gate.waitUntilEntered()
                try await share(c,false)
                await gate.release()
                do { _ = try await task.value; Issue.record("a revoked profile reached submission") }
                catch JobError.permanent("profile permission changed") {}
            } catch {
                await gate.release()
                task.cancel()
                _ = await task.result
                throw error
            }
            let pending = try await c.server.json("pendingMessages", ["account":"alice"])
            #expect(pending["count"] as? Int == 0)
            try await c.database.pool.read { db throws -> Void in
                #expect(try SendLog.find(db,recipient:peer,deviceId:1,timestamp:queued.timestamp) == nil)
                #expect(try plan.targets(db,owner:.init(c.account),chat:plan.parent.chat,groupId:Data()) == [peer])
            }
            // Replay the durable job. The actual wire copy and send log must agree.
            try await c.messenger.sendNormalMessage(job)
            let received = try await c.waitForMessage(to:"alice")
            try #require(received.timestamp == queued.timestamp && received.body == "from queue")
            #expect(received.profileKey == nil)
            try await c.database.pool.read { db in
                let record = try #require(try SendLog.find(db,recipient:peer,deviceId:1,timestamp:queued.timestamp))
                let plain = try Signalservice_Content(serializedBytes: record.proto)
                #expect(!plain.dataMessage.hasProfileKey && plain.dataMessage.body == received.body)
                #expect(try plan.targets(db,owner:.init(c.account),chat:plan.parent.chat,groupId:Data()).isEmpty)
            }
        }
    }
}
