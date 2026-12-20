// Group send endorsements end to end against a zkgroup server we run ourselves (libsignal's
// issuing side): the mock server does not check group-send tokens, so this is where a token
// built for the wrong set of people would show.

import Foundation
import GRDB
import LibSignalClient
import Testing
@testable import SignalCore

@Suite struct GroupSendTokenTests {
    @Test func tokensVerifyForExactlyTheRecipientsTheyWereBuiltFor() async throws {
        try await LinkedClient.with { c in
            let server = try ServerSecretParams.generate()
            let keys = try GroupKeys.generate()
            let ours = c.account.aci
            let members = [ours] + (0..<6).map { _ in UUID().uuidString.lowercased() }
            let cipher = ClientZkGroupCipher(groupSecretParams: try keys.secret())
            // Endorsements expire on a day boundary; two days out is inside the window we accept.
            let day: TimeInterval = 86_400
            let expiration = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / day).rounded(.down) * day + 2 * day)
            let keyPair = GroupSendDerivedKeyPair.forExpiration(expiration, params: server)
            let response = GroupSendEndorsementsResponse.issue(
                groupMembers: try members.map { try cipher.encrypt(try Aci.parseFrom(serviceIdString: $0)) }, keyPair: keyPair)

            let conversation = try await c.database.pool.write { db in
                let stored = try GroupStore.conversation(db, keys: keys)
                var group = GroupV2State()
                group.revision = 7
                group.membersV2 = members.map { GroupMember(aci: $0, role: GroupRole.default, joinedAtVersion: 1) }
                try GroupStore.save(db, conversationId: stored.conversationId, state: group, ourAci: ours)
                return stored.conversationId
            }
            try await GroupSendEndorsements.save(response.serialize(), keys: keys, members: members, account: c.account, database: c.database,
                                                 serverPublicParams: try server.getPublicParams().serialize(), revision: 7)
            let state = try #require(try await c.database.pool.read { db in try GroupSendEndorsements.State.load(db, groupId: keys.groupIdBase64) })
            let now = Int64(expiration.timeIntervalSince1970 - day)

            func verifies(_ token: Data, for recipients: Set<String>) -> Bool {
                (try? GroupSendFullToken(contents: token).verify(userIds: recipients.sorted().map { try Aci.parseFrom(serviceIdString: $0) },
                                                                 now: Date(timeIntervalSince1970: TimeInterval(now)), keyPair: keyPair)) != nil
            }
            let others = Set(members.dropFirst())
            let sets: [Set<String>] = [
                [members[1]],                       // one person: their own endorsement
                others,                             // everyone but us: the combined endorsement
                Set(members),                       // everyone, us included
                Set(members[1...2]),                // a few: individual endorsements combined
                others.subtracting([members[3]]),   // most: the combined one minus the rest
                Set(members).subtracting([members[4], members[5]]),
            ]
            for recipients in sets {
                let token = try state.token(for: recipients, ourAci: ours, keys: keys, now: now)
                #expect(verifies(token, for: recipients), "\(recipients.count) recipients")
                // The same token says nothing about anybody else.
                #expect(!verifies(token, for: recipients.union([UUID().uuidString.lowercased()])))
                if recipients.count > 1 { #expect(!verifies(token, for: Set(recipients.dropFirst()))) }
            }
            // Someone who is not a member has no endorsement to build on.
            #expect(throws: GroupSendEndorsementError.self) { try state.token(for: [members[1], UUID().uuidString.lowercased()], ourAci: ours, keys: keys, now: now) }
            // Too close to expiry (upstream: less than two hours left) no token is built.
            #expect(throws: GroupSendEndorsementError.self) {
                try state.token(for: others, ourAci: ours, keys: keys, now: Int64(expiration.timeIntervalSince1970) - 3600)
            }
            // A response issued by another server is not accepted in the first place.
            let stranger = try ServerSecretParams.generate()
            await #expect(throws: (any Error).self) {
                try await GroupSendEndorsements.save(response.serialize(), keys: keys, members: members, account: c.account, database: c.database,
                                                     serverPublicParams: try stranger.getPublicParams().serialize(), revision: 7)
            }
            let account = c.account
            if SystemOracle.available {
                var cases = [String](), outcomes = [String]()
                for remaining: Int64 in [7200, 7201, 172799, 172800] {
                    for target in [1, 3] {
                        let peer = target == 1 ? members[1] : UUID().uuidString.lowercased()
                        let time = Int64(expiration.timeIntervalSince1970) - remaining
                        let allowed = try await c.database.pool.read { db in
                            (try? state.authorize(db, for: [peer], group: keys.groupId, account: account, now: time)) != nil
                        }
                        cases.append("token 7 \(remaining) \(target)")
                        outcomes.append(allowed ? "1" : "0")
                    }
                }
                #expect(try SystemOracle.replay(cases, mode: "continuity") == outcomes)
            }
            try await c.database.pool.write { db in
                try state.authorize(db, for: others, group: keys.groupId, account: account, now: now)
                var live = try #require(try GroupStore.load(db, conversationId: conversation)?.state)
                let before = live
                live.revision += 1
                try GroupStore.save(db, conversationId: conversation, state: live, ourAci: ours)
                #expect(throws: GroupsServiceError.self) {
                    try GroupStore.save(db, conversationId: conversation, state: before, ourAci: ours)
                }
                #expect(try GroupStore.load(db, conversationId: conversation)?.state?.revision == 8)
                #expect(try GroupSendEndorsements.State.load(db, groupId: keys.groupIdBase64) == nil)
                #expect(throws: GroupSendEndorsementError.self) {
                    try state.authorize(db, for: others, group: keys.groupId, account: account, now: now)
                }
            }
            await #expect(throws: GroupSendEndorsementError.self) {
                try await GroupSendEndorsements.save(response.serialize(), keys: keys, members: members, account: account, database: c.database,
                                                     serverPublicParams: try server.getPublicParams().serialize(), revision: 7)
            }
        }
    }
}
