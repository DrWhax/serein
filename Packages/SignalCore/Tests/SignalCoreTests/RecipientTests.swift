import Foundation
import GRDB
import LibSignalClient
import SignalProtos
import Testing
@testable import SignalCore

@Suite(.enabled(if: SystemOracle.available, "build the oracle: Tools/verify-system.sh"))
struct RecipientTests {
    @Test func reviewedCommit() async throws {
        let rig = try IdentityRig()
        defer { rig.close() }
        try rig.reset()
        let messenger = rig.messenger
        let peer = rig.peers[0]
        try await rig.db.pool.write { try rig.saveKey($0,0,0) }
        let held = try await messenger.safetyNumberReview(with: peer)
        #expect(!held.verified)
        #expect(held.number.identity.key == rig.peerKeys[0].identityKey.serialize())
        try await messenger.setVerified(held.number.identity,true)
        let live = try await messenger.safetyNumberReview(with: peer)
        #expect(live.number == held.number && live.verified)
        try await rig.db.pool.write { try rig.saveKey($0,0,1) }
        await #expect(throws: IdentityReviewError.identityChanged) {
            try await messenger.setVerified(held.number.identity,true)
        }
        let current = try await messenger.safetyNumberReview(with: peer)
        #expect(!current.verified && current.number.identity != held.number.identity)
        let jobs = try rig.syncJobs()
        try #require(jobs.count == 1)
        let sync = try await messenger.verifiedSyncMessage(jobs[0].1)
        #expect(sync.verified.identityKey == held.number.identity.key)
        #expect(sync.verified.destinationAciBinary == StorageLocal.uuidBytes(peer))
    }

    @Test func encryptionContinuity() throws {
        let rig = try IdentityRig()
        defer { rig.close() }
        try rig.reset()
        let peer = rig.peers[0]
        let key = rig.peerKeys[0].identityKey
        let address = try ProtocolAddress(name: peer, deviceId: 1)
        let capture = OutboundIdentities()
        let sender = rig.messenger.sender
        let captured = try rig.db.pool.write { db in
            try rig.saveKey(db,0,0)
            let context = DatabaseStoreContext(db, outbound: capture)
            try #require(try sender.store.isTrustedIdentity(key, for: address, direction: .sending, context: context))
            let fromTrust = try capture.checked(db, peer: peer)
            let lookup = OutboundIdentities()
            _ = try sender.store.identity(for: address, context: DatabaseStoreContext(db,outbound: lookup))
            #expect(try lookup.checked(db, peer: peer) == fromTrust)
            #expect(throws: SendError.untrustedIdentities([peer])) {
                try capture.record(peer,rig.peerKeys[1].identityKey.serialize())
            }
            return fromTrust
        }
        let held = sender.authorization(to: peer, groupId: Data(), messageIds: [], encryptedIdentity: captured)
        try held()
        try rig.db.pool.write { try rig.saveKey($0,0,1) }
        #expect(throws: SendError.untrustedIdentities([peer])) { try held() }
        #expect(throws: SendError.untrustedIdentities([peer])) {
            try rig.db.pool.read { try capture.checked($0, peer: peer) }
        }
    }

    @Test func generationRetirement() async throws {
        let (store,url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        let r = try await GroupReservationTests.Rig(database: store)
        let devices = Set([r.device(0),r.device(1),r.device(2)])
        let first = try await r.prepare(devices)
        let gen = try #require(first.generation)
        let a = IdentityKeyPair.generate().identityKey.serialize()
        let b = IdentityKeyPair.generate().identityKey.serialize()
        let targets = Array(r.members.prefix(2))
        let held = r.group.sender.authorization(to: nil, groupId: r.keys.groupId, messageIds: [], recipients: targets,
            senderKey: .init(conversationId: r.conversation,generation: gen,
                             identities: Dictionary(uniqueKeysWithValues: targets.map { ($0,a) })))
        let oracle = try SystemOracle.replay((0..<64).map { "3 \($0)" }, mode: "recipients")
        for n in 0..<64 {
            try await store.pool.write { db in
                var state = GroupV2State()
                let members = (n & 4 == 0 ? r.members : targets) + [r.group.account.aci]
                state.membersV2 = members.map { GroupMember(aci: $0,role: 1,joinedAtVersion: 0) }
                try GroupStore.save(db, conversationId: r.conversation,state: state,ourAci: r.group.account.aci)
                try ProtocolStore.setIdentity(db, serviceId: targets[0],key: a,verified: n & 16 == 0 ? .verified : .unverified)
                try ProtocolStore.setIdentity(db, serviceId: targets[1],key: n & 8 == 0 ? a : b,verified: .verified)
                try BlockedList.serviceIds.set(db,targets[1],blocked: n & 32 != 0,at: Int64(n+1))
                var updated = first
                if n & 1 != 0 { updated.generation = UUID().uuidString.lowercased() }
                updated.needsReset = n & 2 != 0
                try GroupSender.saveInfo(db,r.conversation,updated)
            }
            let allowed: Bool
            do { try held(); allowed = true }
            catch SendError.notAMember { allowed = false }
            catch SendError.untrustedIdentities { allowed = false }
            #expect(String(allowed) == oracle[n], "generation mask \(n)")
        }
        // After a departure and rejoin the list and identities match again.
        // Only the generation distinguishes the held request from a new one.
        try await store.pool.write { db in
            var retired = first
            retired.needsReset = true
            try GroupSender.saveInfo(db, r.conversation, retired)
            for peer in targets {
                try ProtocolStore.setIdentity(db, serviceId: peer, key: a, verified: .verified)
            }
            try BlockedList.serviceIds.set(db, targets[1], blocked: false, at: 65)
        }
        let rotated = try await r.prepare([r.device(0), r.device(1)])
        #expect(rotated.distributionId == first.distributionId)
        #expect(rotated.generation != first.generation)
        try await store.pool.write { db in
            var state = GroupV2State()
            state.membersV2 = (r.members + [r.group.account.aci]).map {
                GroupMember(aci: $0, role: 1, joinedAtVersion: 0)
            }
            try GroupStore.save(db, conversationId: r.conversation, state: state, ourAci: r.group.account.aci)
        }
        let rejoined = try await r.prepare(devices)
        try r.authorize(rejoined, recipients: targets)
        #expect(throws: SendError.notAMember("sender key changed")) { try held() }
        await #expect(throws: SendError.notAMember("sender key changed")) {
            try await r.delivered(first, devices)
        }
    }

    @Test func rosterHistories() throws {
        let peers = ["a","b","c"]
        var seed: UInt64 = 20261222
        func pick(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 32) % n
        }
        let choices = [0,2,3,4,8,9,16,17,32,64,128,132,6]
        let traces = (0..<96).map { _ in
            (0..<32).map { _ -> Int in
                var m = pick(8) << 24
                for p in 0..<3 { m |= choices[pick(choices.count)] << (8*p) }
                return 5*m + pick(5)
            }
        }
        let expected = try SystemOracle.replay(traces.map { "0 " + $0.map(String.init).joined(separator:" ") },mode:"recipients")
        func empty() -> GroupV2State {
            var s = GroupV2State()
            s.membersV2 = [.init(aci:"me",role:1,joinedAtVersion:0)]
            return s
        }
        for (i,trace) in traces.enumerated() {
            let steps = expected[i].split(separator:";")
            try #require(steps.count == trace.count)
            var s = empty()
            for (j,code) in trace.enumerated() {
                let m = code/5, mode = code%5
                let v = switch mode {
                case 1,3: s.revision
                case 2: s.revision + 2
                case 4: max(0,s.revision - 1)
                default: s.revision + 1
                }
                var delta = DecryptedGroupActions(version:v)
                for (p,id) in peers.enumerated() {
                    let mask = m >> (p*8)
                    let role = mask & 1 != 0 ? GroupRole.administrator : GroupRole.default
                    if mask & 2 != 0 { delta.addMembers.append(.init(aci:id,role:role,profileKey:nil,joinFromInviteLink:false)) }
                    if mask & 4 != 0 { delta.deleteMembers.append(id) }
                    if mask & 8 != 0 { delta.modifyMemberRoles.append((id,role)) }
                    if mask & 16 != 0 { delta.addMembersPendingProfileKey.append(.init(serviceId:id,addedByUserId:"me",timestamp:1,role:role)) }
                    if mask & 32 != 0 { delta.deleteMembersPendingProfileKey.append(id) }
                    if mask & 64 != 0 { delta.promoteMembersPendingProfileKey.append(.init(aci:id,pni:nil,profileKey:Data())) }
                    if mask & 128 != 0 { delta.addMembersBanned.append(.init(serviceId:id,timestamp:1)) }
                }
                delta.terminate = m & (1<<24) != 0
                if m & (1<<25) != 0 { delta.modifyAnnouncementsOnly = m & (1<<26) != 0 }
                var gap = false
                if mode >= 3 {
                    if v >= s.revision { s = GroupChangeApply.apply(delta,to:empty(),ourAci:"me").state }
                } else if v > s.revision {
                    if GroupChangeApply.follows(s.revision,v) { s = GroupChangeApply.apply(delta,to:s,ourAci:"me").state }
                    else { gap = true }
                }
                let actual = peers.map { id -> String in
                    let role = s.member(id)?.role ?? 0
                    let invite = s.pendingMembersV2.first { $0.serviceId == id }?.role ?? 0
                    let fields = [s.revision,role,invite,0,s.isBanned(id) ? 1 : 0,s.terminated ? 1 : 0,
                                  s.announcementsOnly ? 1 : 0,0,MessageReceiver.mayPost(id,in:s,ourAci:"me") ? 1 : 0,gap ? 1 : 0]
                    return fields.map(String.init).joined(separator:",")
                }.joined(separator:"/")
                try #require(actual == String(steps[j]), "roster \(i), step \(j)")
            }
        }
    }

    @Test func audienceHistories() throws {
        let (store,url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at:url) }
        let peer = UUID().uuidString.lowercased()
        let ages: [Int64] = [86_399_999,86_400_000]
        let traces = (0..<1024).flatMap { mask in ages.map { (mask,$0) } }
        let expected = try SystemOracle.replay(traces.map { "1 \($0.0) \($0.1)" },mode:"recipients")
        try store.pool.write { db in
            var me = LinkAndSyncUnitTests.account()
            me.profileKey = Data(repeating: 7,count:32)
            try me.save(db)
            let chat = try MessageStore.privateConversation(db,serviceId:peer)
            let ours = try MessageStore.privateConversation(db,serviceId:me.aci)
            let mine = try StoryDistributionLists.create(db,id:StoryStore.myStoryId,name:"mine",members:[])
            let other = try StoryDistributionLists.create(db,name:"also shared",members:[])
            let start: UInt64 = 1_700_000_000_000
            var content = Signalservice_Content()
            content.storyMessage.textAttachment.text = "fixture"
            func post(_ list: String) throws -> String {
                try #require(try StoryStore.insert(db,.init(conversationId:ours,source:me.aci,sourceDevice:me.deviceId,
                    sentAt:start,story:content.storyMessage,outgoing:true,distributionListId:list)))
            }
            let first = try post(mine), second = try post(other)
            let proto: Data = try content.serializedBytes()
            try SendLog.record(db,timestamp:start,contentHint:0,proto:proto,urgent:false,recipient:peer,
                               devices:[1],messageIds:[first,second],now:Int64(start),story:true)
            for (index,(n,age)) in traces.enumerated() {
                func bit(_ k: Int) -> Bool { n & (1<<k) != 0 }
                if age == ages[0] {
                    try MessageStore.updateConversationJSON(db,conversationId:chat) { $0["profileSharing"] = bit(0) }
                    try StoryDistributionLists.update(db,listId:mine,allowsReplies:bit(2),isBlockList:true,members:bit(1) ? [peer] : [])
                    try StoryDistributionLists.update(db,listId:other,allowsReplies:bit(5),members:bit(4) ? [peer] : [])
                    try db.execute(sql:"UPDATE messages SET isErased=? WHERE id=?",arguments:[bit(3),first])
                    try db.execute(sql:"UPDATE storyDistributions SET deletedAtTimestamp=? WHERE id=?",
                                   arguments:[bit(6) ? Int64(start) : nil,other])
                    try ConversationState.setBlocked(db,serviceId:peer,groupId:nil,bit(9))
                }
                let plans = bit(7) ? [(first,mine),(second,other)] : [(first,mine)]
                let now = Int64(start)+age
                let fresh: Bool
                do {
                    try StoryDistributionLists.authorizeStory(db,account:me,recipient:peer,plans:plans,replies:bit(8),now:now)
                    fresh = true
                } catch JobError.permanent { fresh = false }
                let retry: Bool
                if case .resend = try SendLog.answer(db,requester:peer,deviceId:1,timestamp:start,answered:0,
                                                      ourAci:me.aci,now:now) { retry = fresh }
                else { retry = false }
                try #require("\(fresh) \(retry)" == expected[index], "audience mask \(n), age \(age)")
            }
        }
    }

    @Test func overlappingManifests() async throws {
        let expected = try SystemOracle.replay((0..<16).map { "2 \($0)" },mode:"recipients")
        try await LinkedClient.with { c in
            try await c.database.pool.write { db in
                let key = try StorageService.storageKey(db)
                for n in 0..<16 {
                    try db.inSavepoint {
                        let base: UInt64? = n & 1 == 0 ? nil : 0
                        if n & 2 != 0 {
                            var changed = c.account
                            changed.deviceId += 1
                            try changed.save(db)
                        }
                        let version = n & 4 == 0 ? base : 1
                        if let version { try Items.set(db,"manifestVersion",version) }
                        else { try Items.remove(db,"manifestVersion") }
                        let held = n & 8 == 0 ? key : Data(count:32)
                        func ack() throws -> Bool {
                            do { try c.storage.checkManifestBase(db,key:held,version:base) }
                            catch StorageServiceError.conflict { return false }
                            try Items.set(db,"manifestVersion",(base ?? 0)+1)
                            return true
                        }
                        let first = try ack()
                        let second = try ack()
                        let observed = try Items.get(db,"manifestVersion",as:UInt64.self)
                        try #require(observed == (first ? 1 : version))
                        try #require("\(first) \(second)" == expected[n],"manifest mask \(n)")
                        return .rollback
                    }
                }
            }
        }
    }
}
