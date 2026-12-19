// Verification/Send/Send/Submission.lean. Hold the production authorization closure
// while changing the database, then compare its last read with the Lean oracle.
import Foundation
import GRDB
import LibSignalClient
import SignalProtos
import Testing
@testable import SignalCore

@Suite(.enabled(if: SendOracle.available, "build the oracle: Tools/verify-send.sh"))
struct SubmissionConformanceTests {
    private enum Log: String, CaseIterable { case fresh, retry, receipt, reused }
    private enum Trust: String, CaseIterable { case same, replaced, unverified, missing }

    @Test func heldSubmissions() throws {
        let (database, url) = try LinkedClient.temporaryDatabase()
        defer {
            try? database.pool.close()
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        let me = UUID().uuidString.lowercased(), peer = UUID().uuidString.lowercased()
        let account = Account(aci: me, pni: nil, number: "+14155550100", deviceId: 2, password: "pw", deviceName: "rig",
            aciIdentity: .generate(), pniIdentity: nil, aciRegistrationId: 1, pniRegistrationId: nil, profileKey: nil,
            masterKey: nil, accountEntropyPool: nil, readReceipts: false)
        let socket = SocketManager(net: Net(env: .staging, userAgent: "SignalSafe-Tests", buildVariant: .production))
        let sender = MessageSender(account: account, database: database, socket: socket, trustRoots: [])
        let keys = try GroupKeys(masterKey: Data(repeating: 71, count: 32))
        let original = IdentityKeyPair.generate().identityKey, replacement = IdentityKeyPair.generate().identityKey
        let address = try ProtocolAddress(name: peer, deviceId: 1)
        let (direct, group) = try database.pool.write { db in
            try (MessageStore.privateConversation(db, serviceId: peer), GroupStore.conversation(db, keys: keys).conversationId)
        }

        func setTrust(_ db: Database, _ trust: Trust) throws {
            try db.execute(sql: "DELETE FROM identityKeys")
            guard trust != .missing else { return }
            let store = account.aciStore()
            let context = DatabaseStoreContext(db)
            _ = try store.saveIdentity(original, for: address, context: context)
            if trust == .replaced {
                _ = try store.saveIdentity(replacement, for: address, context: context)
                try ProtocolStore.setApproval(db, serviceId: peer, true)
            } else if trust == .unverified {
                try ProtocolStore.setVerified(db, serviceId: peer, .unverified)
            }
        }

        func setMembership(_ db: Database, _ member: Bool) throws {
            var state = GroupV2State()
            state.membersV2 = (member ? [me, peer] : [me]).map { GroupMember(aci: $0, role: 1, joinedAtVersion: 0) }
            try GroupStore.save(db, conversationId: group, state: state, ourAci: me)
        }

        func prepare(_ grouped: Bool, _ retract: Bool, _ mode: Log) throws -> (String, @Sendable () throws -> Void) {
            let time = TestClock.next(), gid = grouped ? keys.groupId : Data()
            var data = Signalservice_DataMessage()
            data.timestamp = time
            if grouped { data.groupV2.masterKey = keys.masterKey; data.groupV2.revision = 1 }
            if retract { data.delete.targetSentTimestamp = time - 1 } else { data.body = "message" }
            var content = Signalservice_Content()
            content.dataMessage = data
            let bytes = try content.serializedData()
            let (id, payload) = try database.pool.write { db -> (String, OutgoingPayload) in
                try BlockedList.serviceIds.save(db, [])
                try BlockedList.groups.save(db, [])
                try setMembership(db, true)
                try setTrust(db, .same)
                let id = try MessageStore.insert(db, .init(conversationId: grouped ? group : direct, type: "outgoing",
                    body: "source", sentAt: time - 1, source: me, sourceDevice: 2, serverGuid: nil,
                    serverTimestamp: nil, unidentified: false))
                if mode == .fresh {
                    var payload = OutgoingPayload(content: content, timestamp: time)
                    payload.groupId = gid
                    return (id, payload)
                }
                try SendLog.record(db, timestamp: time, contentHint: 0, proto: bytes, urgent: false,
                    recipient: peer, devices: [1], messageIds: [id], groupId: gid)
                let logged = try #require(try SendLog.find(db, recipient: peer, deviceId: 1, timestamp: time))
                return (id, try logged.payload(for: peer, device: 1))
            }
            let check = sender.authorization(to: peer, groupId: payload.groupId, messageIds: [id],
                retracting: payload.onlyRetracts, encryptedIdentity: original.serialize(), resend: payload.resendAuthorization)
            try check()
            if mode == .receipt || mode == .reused {
                try database.pool.write { db in
                    try SendLog.deleteRecipient(db, recipient: peer, deviceId: 1, timestamp: time)
                    if mode == .reused {
                        // Only urgency changes. The row ID, proto bytes and group are identical.
                        let newID = try SendLog.record(db, timestamp: time, contentHint: 0, proto: bytes, urgent: true,
                            recipient: peer, devices: [1], messageIds: [id], groupId: gid)
                        #expect(newID == payload.resendAuthorization?.payload.id)
                    }
                }
            }
            return (id, check)
        }

        func bit(_ b: Bool) -> String { b ? "1" : "0" }
        var cases: [String] = [], results: [String] = []
        for route in 0..<4 {
            let grouped = route & 1 != 0, retract = route & 2 != 0
            for mode in Log.allCases {
                let (id, check) = try prepare(grouped, retract, mode)
                for trust in Trust.allCases {
                    try database.pool.write { try setTrust($0, trust) }
                    for mask in 0..<16 {
                        let blocked = mask & 1 != 0, groupBlocked = mask & 2 != 0
                        let member = mask & 4 != 0, erased = mask & 8 != 0
                        try database.pool.write { db in
                            try setMembership(db, member)
                            try BlockedList.serviceIds.save(db, blocked ? [(peer, nil)] : [])
                            try BlockedList.groups.save(db, groupBlocked ? [(keys.groupId.base64EncodedString(), nil)] : [])
                            try MessageStore.updateJSON(db, messageId: id) { $0["isErased"] = erased }
                        }
                        let (sameKey, trusted) = try database.pool.read { db in
                            let context = DatabaseStoreContext(db)
                            let store: any IdentityKeyStore = account.aciStore()
                            let stored = try store.identity(for: address, context: context)
                            let trusted = try store.isTrustedIdentity(original, for: address, direction: .sending, context: context)
                            return (stored == original, trusted)
                        }
                        cases.append([bit(grouped), bit(retract), mode.rawValue, bit(blocked), bit(groupBlocked),
                                      bit(member), bit(erased), trust.rawValue].joined(separator: " "))
                        let allowed: Bool
                        do { try check(); allowed = true }
                        catch JobError.permanent { allowed = false }
                        catch SendError.notAMember { allowed = false }
                        catch SendError.untrustedIdentities { allowed = false }
                        results.append([allowed, sameKey, trusted].map(bit).joined(separator: " "))
                    }
                }
            }
        }
        let model = try SendOracle.decide(cases, mode: "submission")
        try #require(cases.count == 1024 && model.count == cases.count && results.count == cases.count)
        let mismatches = cases.indices.filter { model[$0] != results[$0] }
        for i in mismatches.prefix(3) {
            Issue.record("disagree for \(cases[i]): model \(model[i]), Swift \(results[i])")
        }
        #expect(mismatches.isEmpty)
    }
}
