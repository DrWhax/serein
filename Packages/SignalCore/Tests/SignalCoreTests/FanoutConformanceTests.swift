// Verification/Send/Send/FanoutCases.lean. Hold authorization closures while another
// send reserves, distributes or rotates. Compare the decisions on the final DB state.
// No key leaves the local test database and no transport connection is started.
import Foundation
import GRDB
import LibSignalClient
import SignalProtos
import Testing
@testable import SignalCore

@Suite(.serialized, .enabled(if: SendOracle.available, "build the oracle: Tools/verify-send.sh"))
struct FanoutConformanceTests {
    private typealias Rig = GroupReservationTests.Rig
    private enum History: String, CaseIterable { case steady, reserved, delivered, stale, rotated, fresh }
    private enum Kind: String, CaseIterable { case message, retract, update }
    private enum Source: String, CaseIterable { case live, erased, gone }
    private typealias Check = @Sendable () throws -> Void
    private struct Held {
        let kind: Kind
        let source: Source
        let matches: Bool
        let update: Bool
        let multi: Check
        let individual: Check
        let distribution: Check
    }

    private func bit(_ b: Bool) -> String { b ? "1" : "0" }

    private func decision(_ check: () throws -> Void) throws -> String {
        do { try check(); return "1" }
        catch JobError.permanent { return "0" }
        catch SendError.notAMember { return "0" }
        catch SendError.untrustedIdentities { return "0" }
    }

    private func hold(_ r: Rig, _ info: SenderKeyInfo, _ targets: [String], _ key: Data) throws -> [Held] {
        let generation = try #require(info.generation)
        let otherKey = IdentityKeyPair.generate().identityKey.serialize()
        let sender = r.group.sender
        let peer = r.members[2]
        var requests: [Held] = []
        for source in Source.allCases {
            let id = try r.db.pool.write { db in
                let id = try MessageStore.insert(db, .init(conversationId: r.conversation, type: "outgoing",
                    body: "source", sentAt: TestClock.next(), source: r.group.account.aci, sourceDevice: 2,
                    serverGuid: nil, serverTimestamp: nil, unidentified: false))
                if source == .erased { try MessageStore.updateJSON(db, messageId: id) { $0["isErased"] = true } }
                if source == .gone { try db.execute(sql: "DELETE FROM messages WHERE id = ?", arguments: [id]) }
                return id
            }
            for kind in Kind.allCases {
                var data = Signalservice_DataMessage()
                data.timestamp = 100
                data.groupV2.masterKey = r.keys.masterKey
                data.groupV2.revision = 2
                data.groupV2.groupChange = Data([1, 2, 3])
                switch kind {
                case .message: data.body = "group message"
                case .retract: data.delete.targetSentTimestamp = 99
                case .update: break
                }
                var content = Signalservice_Content()
                content.dataMessage = data
                let payload = OutgoingPayload(content: content, timestamp: 100)
                let multi = sender.authorization(to: nil, groupId: r.keys.groupId, messageIds: [id],
                    retracting: payload.onlyRetracts, recipients: targets,
                    senderKey: .init(conversationId: r.conversation, generation: generation))
                for matches in [true, false] {
                    let captured = matches ? key : otherKey
                    let single = sender.authorization(to: peer, groupId: r.keys.groupId, messageIds: [id],
                        retracting: payload.onlyRetracts, groupUpdate: payload.isGroupUpdateOnly, encryptedIdentity: captured)
                    let distribution = sender.authorization(to: peer, groupId: r.keys.groupId, messageIds: [],
                        encryptedIdentity: captured)
                    requests.append(.init(kind: kind, source: source, matches: matches, update: payload.isGroupUpdateOnly,
                        multi: multi, individual: single, distribution: distribution))
                }
            }
        }
        return requests
    }

    private func exercise(_ r: Rig, history: History) async throws -> [(String, String)] {
        let identity = IdentityKeyPair.generate().identityKey
        try await r.db.pool.write { db in
            _ = try r.group.account.aciStore().saveIdentity(db, identity, for: ProtocolAddress(name: r.members[2], deviceId: 1))
        }
        let original: Set = [r.device(0), r.device(1)]
        let rotated: Set = [r.device(1), r.device(2)]
        let initial = try await r.prepare(original)
        try await r.delivered(initial, original)
        let held: SenderKeyInfo
        if history == .fresh {
            held = try await r.prepare(rotated)
            try await r.delivered(held, rotated)
            #expect(held.generation != initial.generation)
        } else { held = initial }
        let targets = history == .fresh ? Array(r.members.suffix(2)) : Array(r.members.prefix(2))
        let requests = try hold(r, held, targets, identity.serialize())

        switch history {
        case .steady, .fresh: break
        case .reserved, .delivered:
            let next = try await r.prepare(original.union([r.device(2)]))
            #expect(next.generation == held.generation)
            if history == .delivered { try await r.delivered(next, [r.device(2)]) }
        case .stale:
            try await r.db.pool.write { db in
                var current = try #require(try GroupSender.storedInfo(db, r.conversation))
                current.needsReset = true
                try GroupSender.saveInfo(db, r.conversation, current)
            }
        case .rotated:
            let next = try await r.prepare(rotated)
            try await r.delivered(next, rotated)
            #expect(next.generation != held.generation)
        }
        return try compareFinalReads(r, history, held, requests)
    }

    private func compareFinalReads(_ r: Rig, _ history: History, _ held: SenderKeyInfo,
                                   _ requests: [Held]) throws -> [(String, String)] {
        let generation = try #require(held.generation)
        let me = r.group.account.aci
        func bits(_ accounts: [String]) -> String { r.members.map { bit(accounts.contains($0)) }.joined() }
        var rows: [(String, String)] = []
        for mask in 0..<8 {
            let members = r.members.enumerated().compactMap { mask & (1 << $0.offset) != 0 ? $0.element : nil }
            for blocked in [false, true] {
                for groupBlocked in [false, true] {
                    try r.db.pool.write { db in
                        var state = GroupV2State()
                        state.membersV2 = (members + [me]).map { GroupMember(aci: $0, role: 1, joinedAtVersion: 0) }
                        try GroupStore.save(db, conversationId: r.conversation, state: state, ourAci: me)
                        try BlockedList.serviceIds.save(db, blocked ? [(r.members[2], nil)] : [])
                        try BlockedList.groups.save(db, groupBlocked ? [(r.keys.groupId.base64EncodedString(), nil)] : [])
                    }
                    let info = try r.db.pool.read { db in try #require(try GroupSender.storedInfo(db, r.conversation)) }
                    let encryption = try decision {
                        try r.db.pool.read { db in
                            try GroupSender.authorizeSenderKey(db, conversationId: r.conversation,
                                generation: generation, groupId: r.keys.groupId)
                        }
                    }
                    let recorded = bits(info.memberDevices.map(\.serviceId))
                    let delivered = bits((info.deliveredDevices ?? []).map(\.serviceId))
                    for request in requests {
                        let input = [history.rawValue, request.kind.rawValue, String(mask), bit(blocked),
                                     bit(groupBlocked), request.source.rawValue, bit(request.matches)]
                        let plan = GroupSendPlan.make(recipients: r.members + [r.members[2], me],
                            members: Set(members), ourAci: me, update: request.update)
                        let (inside, outside) = try r.db.pool.read { db in
                            try (GroupSender.sendableRecipients(db, plan.members), GroupSender.sendableRecipients(db, plan.outside))
                        }
                        let checks = try [bit(info.generation == generation), encryption, decision(request.multi),
                                          decision(request.individual), decision(request.distribution)].joined()
                        let output = [checks, bits(inside), bits(outside), recorded, delivered]
                        rows.append((input.joined(separator: " "), output.joined(separator: " ")))
                    }
                }
            }
        }
        return rows
    }

    @Test func groupFanout() async throws {
        var cases: [(String, String)] = []
        for history in History.allCases {
            let rows = try await QueueRig.withDatabase { db in
                try await exercise(Rig(database: db), history: history)
            }
            cases += rows
        }
        let model = try SendOracle.decide(cases.map(\.0), mode: "fanout")
        try #require(cases.count == 3456 && model.count == cases.count)
        let mismatches = cases.indices.filter { cases[$0].1 != model[$0] }
        for i in mismatches.prefix(3) {
            Issue.record("disagree \(cases[i].0): model \(model[i]) | Swift \(cases[i].1)")
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) out of \(cases.count) cases disagree")
    }
}
