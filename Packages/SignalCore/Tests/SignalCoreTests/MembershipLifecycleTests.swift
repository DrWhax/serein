import Foundation
import GRDB
import Testing
@testable import SignalCore

@Suite(.enabled(if: SystemOracle.available, "build the oracle: Tools/verify-system.sh"))
struct MembershipLifecycleTests {
    private let us = "me", peer = "other", phone = "PNI:other"

    private func apply(_ mask: Int, _ v: Int, to old: GroupV2State) -> GroupV2State {
        func flag(_ n: Int) -> Bool { mask & (1 << n) != 0 }
        let role = flag(0) ? GroupRole.administrator : GroupRole.default
        var d = DecryptedGroupActions(version: v)
        if flag(1) { d.addMembers = [.init(aci: peer, role: role, profileKey: nil, joinFromInviteLink: false)] }
        if flag(2) { d.deleteMembers = [peer] }
        if flag(3) { d.modifyMemberRoles = [(peer,role)] }
        if flag(4) { d.addMembersPendingProfileKey.append(.init(serviceId: peer, addedByUserId: us, timestamp: 1, role: role)) }
        if flag(5) { d.deleteMembersPendingProfileKey.append(peer) }
        if flag(6) { d.promoteMembersPendingProfileKey = [.init(aci: peer, pni: nil, profileKey: Data())] }
        if flag(7) { d.addMembersPendingProfileKey.append(.init(serviceId: phone, addedByUserId: us, timestamp: 1, role: role)) }
        if flag(8) { d.deleteMembersPendingProfileKey.append(phone) }
        if flag(9) { d.promoteMembersPendingPniAciProfileKey = [.init(aci: peer, pni: phone, profileKey: Data())] }
        if flag(10) { d.addMembersPendingAdminApproval = [.init(aci: peer, timestamp: 1, profileKey: nil)] }
        if flag(11) { d.deleteMembersPendingAdminApproval = [peer] }
        if flag(12) { d.promoteMembersPendingAdminApproval = [(peer,role)] }
        d.terminate = flag(13)
        if flag(14) { d.addMembersBanned = [.init(serviceId: peer, timestamp: 1)] }
        if flag(15) { d.deleteMembersBanned = [peer] }
        if flag(16) { d.modifyAnnouncementsOnly = flag(17) }
        return GroupChangeApply.apply(d, to: old, ourAci: us).state
    }

    private func initial() -> GroupV2State {
        var s = GroupV2State()
        s.membersV2 = [.init(aci: us, role: 1, joinedAtVersion: 0)]
        return s
    }

    private func observe(_ s: GroupV2State, gap: Bool) -> String {
        func invite(_ id: String) -> Int { s.pendingMembersV2.first { $0.serviceId == id }?.role ?? 0 }
        let fields = [s.revision, s.member(peer)?.role ?? 0, invite(peer), s.isPendingApproval(peer) ? 1 : 0,
                      s.isBanned(peer) ? 1 : 0, s.terminated ? 1 : 0, s.announcementsOnly ? 1 : 0,
                      invite(phone), MessageReceiver.mayPost(peer, in: s, ourAci: us) ? 1 : 0, gap ? 1 : 0]
        return fields.map(String.init).joined(separator: ",")
    }

    @Test func lifecycleReconciliation() throws {
        let directed = [16,64,9,8,4,1024,4097,16388,32768,128,512,196608,8192]
        var traces = [directed.map { $0*5 }]
        var rng: UInt64 = 20261221
        func pick(_ bound: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int(rng >> 32) % bound
        }
        for _ in 0..<256 {
            traces.append((0..<48).map { _ in
                // Single actions and compound deltas with all combinations of flags.
                let mask = pick(2) == 0 ? (1 << (1+pick(16))) | pick(2) : pick(1 << 19)
                return mask*5 + (pick(3) == 0 ? pick(5) : 0)
            })
        }
        let expected = try SystemOracle.replay(traces.map { $0.map(String.init).joined(separator: " ") }, mode: "membership")
        let (store, url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        for (k,events) in traces.enumerated() {
            let rows = expected[k].split(separator: ";")
            try #require(rows.count == events.count)
            var s = initial()
            let persist = k % 32 == 0
            let chat = try store.pool.write { db in try GroupStore.conversation(db, keys: GroupKeys.generate()).conversationId }
            for (n,number) in events.enumerated() {
                let mode = number % 5, mask = number / 5
                let v = switch mode {
                case 1: s.revision
                case 2: s.revision + 2
                case 3: mask & (1 << 18) != 0 ? s.revision : max(0, s.revision - 1)
                default: s.revision + 1
                }
                var gap = false
                if mode >= 3 {
                    if v >= s.revision { s = apply(mask, v, to: initial()) }
                } else if v > s.revision {
                    if GroupChangeApply.follows(s.revision, v) { s = apply(mask, v, to: s) }
                    else { gap = true }
                }
                if persist {
                    let next = s
                    try store.pool.write { db in try GroupStore.save(db, conversationId: chat, state: next, ourAci: us) }
                    s = try store.pool.read { db in try #require(try GroupStore.load(db, conversationId: chat)?.state) }
                }
                try #require(observe(s, gap: gap) == String(rows[n]), "group trace \(k), step \(n), mask \(mask)")
            }
        }
    }
}
