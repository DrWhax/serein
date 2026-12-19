// Profiles v2 against the mock server: contacts and our own profile through libsignal, what a
// write must carry over, the one-time write of an old profile, and the etag rules.

import Foundation
import GRDB
import LibSignalClient
import Testing
@testable import SignalCore

@Suite(.serialized) struct ProfilesV2Tests {
    struct State: Decodable { var version: String?; var hasV2: Bool; var avatar: String?; var paymentAddress: String? }

    static func state(_ c: LinkedClient, _ name: String) async throws -> State {
        try JSONDecoder().decode(State.self, from: try await c.server.call("profileState", ["name": name]))
    }

    static func enable(_ c: LinkedClient, migration: Bool = false) async throws {
        _ = try await c.server.call("setRemoteConfig", ["values": ["desktop.profilesV2.prod": "8.39.0", "desktop.profilesV2.migration.prod": migration ? "8.39.0" : nil]])
        try await RemoteConfig.refresh(socket: c.socket, db: c.database.pool)
    }

    @Test func contactProfile() async throws {
        try await LinkedClient.with { c in
            try await c.receiveFromAlice("my profile key", withProfileKey: true)
            let overREST = try await c.profiles.fetch(c.aliceAci)
            try await Self.enable(c)
            let profile = try await c.profiles.fetch(c.aliceAci)
            #expect(profile.givenName == "Alice" && profile.familyName == nil && profile.sealedSender == .enabled)
            #expect(profile.identityKey == overREST.identityKey)
            #expect(Set(profile.capabilities.keys) == ["attachmentBackfill", "replyPrivately", "usernameChangeSyncMessage", "adminRemoveAndDelete"])
            let json = try await c.conversationJSON(serviceId: c.aliceAci)
            #expect(json["profileName"] as? String == "Alice" && json["sealedSender"] as? Int == SealedSenderMode.enabled.rawValue)

            // Her key no longer fits: the identity key still comes, her name stays.
            let aci = c.aliceAci
            try await c.database.pool.write { db in
                let id = try MessageStore.privateConversation(db, serviceId: aci)
                try MessageStore.updateConversationJSON(db, conversationId: id) { $0["profileKey"] = SignalCrypto.randomBytes(32).base64EncodedString() }
            }
            let stale = try await c.profiles.fetch(c.aliceAci)
            #expect(stale.givenName == nil && stale.identityKey == overREST.identityKey && stale.sealedSender == .disabled)
            #expect(try await c.conversationJSON(serviceId: c.aliceAci)["profileName"] as? String == "Alice")
        }
    }

    @Test func ownProfileIsWrittenAgainOnce() async throws {
        try await LinkedClient.with { c in
            let writer = ProfileWriter(account: c.account, database: c.database, socket: c.socket, profiles: c.profiles)
            try await Self.enable(c)
            #expect(try await writer.migrateToV2() == false)        // not asked for yet
            #expect(try await Self.state(c, "phone").hasV2 == false)
            let before = try await Self.state(c, "phone")
            try await Self.enable(c, migration: true)
            #expect(try await writer.migrateToV2())
            let after = try await Self.state(c, "phone")
            #expect(after.hasV2 && after.version == before.version && after.avatar == before.avatar)
            #expect(after.paymentAddress == before.paymentAddress)
            #expect(try await writer.migrateToV2())                 // nothing left to do
            let me = try await c.profiles.fetch(c.account.aci)
            #expect(me.givenName == "Phone" && me.identityKey == c.account.aciIdentity.identityKey)
        }
    }

    @Test func editsGoOutAsV2() async throws {
        try await LinkedClient.with { c in
            let writer = ProfileWriter(account: c.account, database: c.database, socket: c.socket, profiles: c.profiles)
            try await Self.enable(c)
            try await writer.write(fields: OwnProfileFields(givenName: "Ada", familyName: "Lovelace", about: "Counting", aboutEmoji: "🧮"), sharesNumber: true)
            #expect(try await Self.state(c, "phone").hasV2)
            var me = try await c.profiles.fetch(c.account.aci)
            #expect(me.givenName == "Ada" && me.familyName == "Lovelace" && me.about == "Counting" && me.aboutEmoji == "🧮")
            // A write without fields carries them over, and replaces the v2 data it read.
            try await writer.write(sharesNumber: false)
            me = try await c.profiles.fetch(c.account.aci)
            #expect(me.givenName == "Ada" && me.familyName == "Lovelace" && me.about == "Counting")
            let raw = try #require(try await c.socket.profile(aci: c.account.aci, profileKey: try await writer.profileKey, accessKey: nil,
                                                              avatarPrefixes: c.profiles.avatarPrefixes))
            #expect(raw.profile.phoneNumberSharing == false && raw.v2DataHash != nil)
            // Back on REST, the same profile.
            _ = try await c.server.call("setRemoteConfig", ["values": ["desktop.profilesV2.prod": nil] as [String: String?]])
            try await RemoteConfig.refresh(socket: c.socket, db: c.database.pool)
            #expect(try await c.profiles.fetch(c.account.aci).givenName == "Ada")
        }
    }

    static let identity = IdentityKeyPair.generate().identityKey
    static func fetched(_ given: String, _ family: String = "", avatar: String? = nil, v2: Bool = true) -> FetchedProfile {
        FetchedProfile(profile: .init(givenName: given, familyName: family, about: "about", aboutEmoji: "", avatar: avatar, phoneNumberSharing: nil,
                                      paymentAddress: Data([1, 2]), badgeIds: ["BOOST"]),
                       v2DataHash: v2 ? Data([9]) : nil, identityKey: identity, unrestrictedUnidentifiedAccess: false)
    }

    @Test func whatAWriteCarriesOver() throws {
        let long = String(repeating: "é", count: 100)     // 200 bytes
        let local = ProfileWriter.LocalProfile(fields: OwnProfileFields(givenName: "Local", familyName: long), avatar: "profiles/abc")
        func build(_ current: FetchedProfile?, _ fields: OwnProfileFields? = nil, payments: Bool = true) throws -> LibSignalClient.Profile {
            try ProfileWriter.profileV2(current: current, local: local, fields: fields, sharesNumber: false, badgeIds: ["BOOST"], withPayments: payments,
                                        avatarURL: { "https://cdn.signal.org/" + $0 })
        }
        var p = try build(Self.fetched("Ada", "L", avatar: "https://cdn3.signal.org/profiles/x"))
        #expect(p.givenName == "Ada" && p.familyName == "L" && p.about == "about" && p.avatar == "https://cdn3.signal.org/profiles/x")
        #expect(p.paymentAddress == Data([1, 2]) && p.badgeIds == ["BOOST"] && p.phoneNumberSharing == false)
        #expect(try build(Self.fetched("Ada"), payments: false).paymentAddress == nil)
        // v2 data without a photo: there is none. v1 without one: the account record's.
        #expect(try build(Self.fetched("Ada")).avatar == nil)
        p = try build(Self.fetched("Ada", v2: false))
        #expect(p.avatar == "https://cdn.signal.org/profiles/abc")
        // The long v1 family name was blanked on the way: ours, cut to whole characters.
        #expect(p.familyName == String(repeating: "é", count: 64))
        #expect(try build(Self.fetched("Ada")).familyName == "")        // v2: really empty
        #expect(try build(nil).givenName == "Local")
        #expect(try build(Self.fetched("Ada", "L"), OwnProfileFields(givenName: "Grace")).familyName == "")
        #expect(throws: ProfileWriteError.noName) { try build(Self.fetched("Ada"), OwnProfileFields(givenName: " ")) }
        #expect(ProfileWriter.truncated("👩‍👩‍👧‍👦👩‍👩‍👧‍👦", .aboutEmoji) == "👩‍👩‍👧‍👦")
    }

    @Test func etagsCountOnlyForWhatTheyCameWith() async throws {
        let (database, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        let aci = "9d0652a3-dcc3-4d11-975f-74d61598733f", prefixes = ["https://cdn.signal.org/"]
        try await database.pool.write { db in
            let id = try MessageStore.privateConversation(db, serviceId: aci)
            try ProtocolStore.save(db, .init(id: aci, publicKey: Self.identity.serialize().base64EncodedString(), firstUse: true, timestamp: 0, verified: 0,
                                             nonblockingApproval: true))
            func set(_ key: String, _ value: Any?) throws { try MessageStore.updateConversationJSON(db, conversationId: id) { $0[key] = value } }
            func etag(_ version: String = "v", _ p: [String] = prefixes) throws -> Data? {
                try ProfileService.localState(db, serviceId: aci, keyVersion: version, avatarPrefixes: p).etag
            }
            try set("profileName", "Ada")
            #expect(try etag() == nil)
            try ProfileService.storeEtag(db, serviceId: aci, etag: Data([7]), keyVersion: "v", avatarPrefixes: prefixes)
            let (same, otherKey, otherCDN) = (try etag(), try etag("w"), try etag("v", []))
            #expect(same == Data([7]) && otherKey == nil && otherCDN == nil)
            // Anything else writing one of the fields needs the whole profile to put it right.
            for (key, other) in [("profileName", "Eve"), ("about", "x"), ("remoteAvatarUrl", "y")] {
                let old = key == "profileName" ? "Ada" : nil
                try set(key, other)
                let changed = try etag()
                #expect(changed == nil, "\(key)")
                try set(key, old)
            }
            try set("sealedSender", 2)
            let refused = try etag()
            #expect(refused == nil)
            try set("sealedSender", nil)
            let back = try etag()
            #expect(back == Data([7]))
            // A v1 profile has none.
            try ProfileService.storeEtag(db, serviceId: aci, etag: nil, keyVersion: "v", avatarPrefixes: prefixes)
            let cleared = try etag()
            #expect(cleared == nil)
        }
    }

    @Test func photosComeFromSignalsCDNsOnly() throws {
        let (database, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        let identity = IdentityKeyPair.generate()
        let account = Account(aci: "9d0652a3-dcc3-4d11-975f-74d61598733f", pni: nil, number: "", deviceId: 2, password: "", deviceName: "", aciIdentity: identity,
                              pniIdentity: nil, aciRegistrationId: 1, pniRegistrationId: nil, profileKey: nil, masterKey: nil, accountEntropyPool: nil,
                              readReceipts: false)
        let service = ProfileService(account: account, database: database, socket: SocketManager(net: SignalEnvironment.staging.net(userAgent: "t")),
                                     cdnURLs: SignalEnvironment.production.endpoints.cdnURLs)
        #expect(service.avatarURL("profiles/a")?.absoluteString == "https://cdn.signal.org/profiles/a")
        #expect(service.avatarURL("https://cdn3.signal.org/profiles/a")?.absoluteString == "https://cdn3.signal.org/profiles/a")
        for bad in ["https://cdn.signal.org.example.com/profiles/a", "https://example.com/profiles/a", "http://cdn.signal.org/profiles/a",
                    "https://cdn.signal.org@example.com/a"] {
            #expect(service.avatarURL(bad) == nil, "\(bad)")
        }
    }
}
