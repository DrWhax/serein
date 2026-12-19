// Verification/Identity/Identity/RetainedCases.lean. Hold a real caller and reviews
// across a change to the stored account or peer, then run the public transaction.
import Foundation
import GRDB
import Testing
@testable import SignalCore

@Suite(.enabled(if: IdentityOracle.available, "build the oracle: Tools/verify-identity.sh"))
struct RetainedIdentityConformanceTests {
    private enum Link: String, CaseIterable { case active, unlink, same, key, owner }
    private enum Peer: String, CaseIterable { case same, key, missing, otherOwner, otherKey }
    private enum Action: String, CaseIterable { case approve, reverse, duplicate = "repeat", verify, unverify, empty }

    @Test func retainedReviews() async throws {
        var cases: [(Link, Peer, Action)] = []
        for link in Link.allCases {
            for peer in Peer.allCases {
                for action in Action.allCases { cases.append((link, peer, action)) }
            }
        }
        let input = cases.map { "\($0.0.rawValue) \($0.1.rawValue) \($0.2.rawValue)" }
        let output = try IdentityOracle.call(["retained"], input: input.joined(separator: "\n") + "\n")
        let expected = output.split(separator: "\n").map(String.init)
        try #require(expected.count == cases.count && cases.count == 150)
        let rig = try IdentityRig()
        defer { rig.close() }
        for (i, (link, peer, action)) in cases.enumerated() {
            // RetainedCases has no clock-advance event. Measure the observation's
            // recency bit at fixture creation, independent of scheduler delays.
            let started = MessageStore.now()
            try await exercise(rig, link: link, peer: peer, action: action)
            let actual = try rig.observation(at: started)
            try #require(actual == expected[i], "disagree \(input[i]): model \(expected[i]) | Swift \(actual)")
        }
    }

    private func exercise(_ rig: IdentityRig, link: Link, peer: Peer, action: Action) async throws {
        try rig.reset()
        try await rig.db.pool.write { db in
            for p in 0...1 {
                try rig.saveKey(db, p, p)
                try ProtocolStore.setVerified(db, serviceId: rig.peers[p], .unverified)
            }
        }
        let caller = rig.messenger
        let first = try await caller.safetyNumber(with: rig.peers[0]).identity
        // Obtain the second review from an independent account when requested.
        if peer == .otherOwner { rig.current = (1, 0) }
        if peer == .otherKey { rig.current = (0, 1) }
        let second = try await rig.messenger.safetyNumber(with: rig.peers[1]).identity
        rig.current = (0, 0)

        let gate = AsyncTestGate()
        let submitted = Task {
            await gate.hold()
            try Task.checkCancellation()
            do {
                switch action {
                case .approve: try await caller.approveIdentities([first, second])
                case .reverse: try await caller.approveIdentities([second, first])
                case .duplicate: try await caller.approveIdentities([first, second, first])
                case .empty: try await caller.approveIdentities([])
                case .verify, .unverify: try await caller.setVerified(second, action == .verify)
                }
                return "ok"
            } catch IdentityReviewError.identityChanged { return "stale" }
        }
        do {
            try await gate.waitUntilEntered()
            try await rig.db.pool.write { db in
                switch link {
                case .active: break
                case .unlink: try Unlinking.removeAllConfiguration(db)
                case .same, .key:
                    try Unlinking.removeAllConfiguration(db)
                    try Unlinking.prepareRelink(db)
                    var replacement = rig.account(0, link == .same ? 0 : 1)
                    replacement.password = "replacement"
                    replacement.deviceId = 3
                    try replacement.save(db)
                case .owner:
                    // A fixture for a different current account, not a DeviceLinker request.
                    try rig.account(1, 0).save(db)
                }
                if peer == .key { try rig.saveKey(db, 1, 2) }
                if peer == .missing {
                    try db.execute(sql: "DELETE FROM identityKeys WHERE id = ?", arguments: [rig.peers[1]])
                }
            }
            await gate.release()
            rig.last = try await submitted.value
        } catch {
            submitted.cancel()
            await gate.release()
            _ = await submitted.result
            throw error
        }
    }
}
