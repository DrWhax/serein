// Profiles v2 (Signal-Desktop 8.39, ts/services/profiles.preload.ts doGetProfileV2): libsignal
// fetches and decrypts the whole profile. Used while the server's flag is on, for an account
// whose profile key we have; everything else stays on REST (ProfileService.fetch).
//
// A v2 profile comes with an etag. It is kept with a hash of what the last fetch stored here,
// so a profile that has not changed is not sent again, and one whose local copy was changed by
// something else (storage service, a refused access key) is fetched in full.

import Foundation
import GRDB
import LibSignalClient

extension ProfileService {
    static func fetchAccessKey(owner: String, recipient: String, accessKey: Data, retryAuthenticated: Bool) -> Data? {
        owner == recipient || retryAuthenticated ? nil : accessKey
    }

    /// What a v2 fetch came to.
    enum V2Result {
        case profile(Profile)
        /// The connection cannot carry the request: the same profile over REST.
        case useREST
        /// The key does not work (any more), or the profile cannot be read: without the key,
        /// which still refreshes the identity key.
        case withoutKey
    }

    /// `isProfilesV2Enabled`
    static func isV2Enabled(_ db: Database) throws -> Bool {
        try RemoteConfig.isFeatureEnabled(db, prodKey: "desktop.profilesV2.prod", version: SignalClient.desktopVersion)
    }

    /// `isProfilesV2MigrationEnabled`
    static func isV2MigrationEnabled(_ db: Database) throws -> Bool {
        try isV2Enabled(db) && RemoteConfig.isFeatureEnabled(db, prodKey: "desktop.profilesV2.migration.prod", version: SignalClient.desktopVersion)
    }

    func fetchV2(_ serviceId: String, profileKey: Data, accessKey: Data, keyVersion: String) async throws -> V2Result {
        let isMe = serviceId == account.aci
        let prefixes = avatarPrefixes
        let before = try await database.pool.read { db in try Self.localState(db, serviceId: serviceId, keyVersion: keyVersion, avatarPrefixes: prefixes) }

        let fetched: FetchedProfile?
        do {
            do {
                let access = Self.fetchAccessKey(owner: account.aci, recipient: serviceId, accessKey: accessKey, retryAuthenticated: false)
                fetched = try await socket.profile(aci: serviceId, profileKey: profileKey, accessKey: access,
                                                   etag: before.etag, avatarPrefixes: prefixes)
            } catch SignalError.requestUnauthorized where !isMe {
                // They do not take our access key: ask as ourselves, as over REST.
                let access = Self.fetchAccessKey(owner: account.aci, recipient: serviceId, accessKey: accessKey, retryAuthenticated: true)
                fetched = try await socket.profile(aci: serviceId, profileKey: profileKey, accessKey: access, etag: before.etag, avatarPrefixes: prefixes)
            }
        } catch where SocketManager.needsHTTP2(error) {
            return .useREST
        } catch SignalError.profileNotFound {
            // No such account, or no such version of the profile (an old key).
            if isMe { throw ProfileError.notFound(serviceId) }
            guard try await socket.accountExists(aci: serviceId) else { throw ProfileError.notFound(serviceId) }
            return .withoutKey
        } catch SignalError.profileCantBeDecoded(let message) {
            if isMe { throw ProfileError.invalidResponse(message) }
            return .withoutKey
        }

        guard let fetched else {
            guard var profile = before.profile else { throw ProfileError.invalidResponse("unchanged") }
            if let c = await capabilitiesV2(serviceId, sealedSender: profile.sealedSender, accessKey: accessKey) { profile.capabilities = c }
            let result = profile
            try await database.pool.write { db in
                try self.checkProfileResult(db, serviceId: serviceId, key: profileKey)
                try Self.storeUnchanged(db, result)
            }
            // A download that failed or was put off.
            if let url = result.avatarPath { try? await fetchAvatar(serviceId: serviceId, url: url, profileKey: profileKey) }
            return .profile(result)
        }

        var profile = Self.profile(from: fetched, serviceId: serviceId, accessKey: accessKey, storedFamilyName: before.profile?.familyName)
        profile.capabilities = await capabilitiesV2(serviceId, sealedSender: profile.sealedSender, accessKey: accessKey) ?? before.capabilities
        let result = profile, etag = fetched.etag
        try await database.pool.write { db in
            try self.checkProfileResult(db, serviceId: serviceId, key: profileKey)
            try self.store(db, result)
            try Self.storeEtag(db, serviceId: serviceId, etag: etag, keyVersion: keyVersion, avatarPrefixes: prefixes)
        }
        if let url = result.avatarPath { try? await fetchAvatar(serviceId: serviceId, url: url, profileKey: profileKey) }
        return .profile(result)
    }

    /// `updateFromFetchedProfileV2`: an empty given name was never set or not valid, and keeps
    /// the one we have; so does a v1 family name over the v2 limit, which libsignal blanks.
    static func profile(from fetched: FetchedProfile, serviceId: String, accessKey: Data, storedFamilyName: String?) -> Profile {
        let p = fetched.profile
        func text(_ s: String) -> String? { s.isEmpty ? nil : s }
        var out = Profile(serviceId: serviceId, identityKey: fetched.identityKey, sealedSender: .disabled, capabilities: [:])
        out.givenName = text(p.givenName)
        out.familyName = text(p.familyName)
        if out.familyName == nil, fetched.v2DataHash == nil, let storedFamilyName,
           storedFamilyName.utf8.count > ProfileFieldWithMaxLength.familyName.maxLength {
            out.familyName = storedFamilyName
        }
        out.about = text(p.about)
        out.aboutEmoji = text(p.aboutEmoji)
        out.avatarPath = p.avatar.flatMap(text)
        out.visibleBadgeIds = p.badgeIds
        if fetched.unrestrictedUnidentifiedAccess {
            out.sealedSender = .unrestricted
        } else if let verifier = fetched.unidentifiedAccessKeyFingerprint,
                  SignalCrypto.constantTimeEqual(accessKeyVerifier(accessKey), verifier) {
            out.sealedSender = .enabled
        }
        return out
    }

    /// Capabilities have their own calls. nil when they cannot be had: what we know stays.
    func capabilitiesV2(_ serviceId: String, sealedSender: SealedSenderMode, accessKey: Data) async -> [String: Bool]? {
        let set: Set<DeviceCapability>?
        if serviceId == account.aci {
            set = try? await socket.ownCapabilities()
        } else {
            switch sealedSender {
            case .unrestricted: set = try? await socket.capabilities(aci: serviceId, accessKey: nil)
            case .enabled: set = try? await socket.capabilities(aci: serviceId, accessKey: accessKey)
            default: set = nil
            }
        }
        // `toCapabilities`
        return set.map {
            ["attachmentBackfill": $0.contains(.attachmentBackfill), "replyPrivately": $0.contains(.replyPrivately),
             "usernameChangeSyncMessage": $0.contains(.usernameChangeSyncMessage), "adminRemoveAndDelete": $0.contains(.adminRemoveAndDelete)]
        }
    }

    // MARK: etags

    struct LocalState {
        var profile: Profile?
        var capabilities: [String: Bool]
        /// The etag to send, if what we have is still what the fetch it came with stored.
        var etag: Data?
    }

    static func localState(_ db: Database, serviceId: String, keyVersion: String, avatarPrefixes: [String]) throws -> LocalState {
        guard let row = try Row.fetchOne(db, sql: "SELECT id, json FROM conversations WHERE serviceId = ? AND type = 'private'", arguments: [serviceId])
        else { return LocalState(profile: nil, capabilities: [:], etag: nil) }
        let id: String = row["id"], json = try MessageStore.jsonObject(row["json"])
        let capabilities = (json["capabilities"] as? [String: Any] ?? [:]).compactMapValues { $0 as? Bool }
        guard let identity = try ProtocolStore.identityRow(db, serviceId: serviceId)?.key.flatMap({ try? IdentityKey(bytes: $0) })
        else { return LocalState(profile: nil, capabilities: capabilities, etag: nil) }
        var p = Profile(serviceId: serviceId, identityKey: identity,
                        sealedSender: (json["sealedSender"] as? Int).flatMap(SealedSenderMode.init(rawValue:)) ?? .unknown, capabilities: capabilities)
        p.givenName = json["profileName"] as? String
        p.familyName = json["profileFamilyName"] as? String
        p.about = json["about"] as? String
        p.aboutEmoji = json["aboutEmoji"] as? String
        p.avatarPath = json["remoteAvatarUrl"] as? String
        let stored = try Row.fetchOne(db, sql: "SELECT etag, etagProfileKeyVersion, etagStateHash FROM profiles WHERE conversationId = ?", arguments: [id])
        var etag: Data?
        if let stored, stored["etagProfileKeyVersion"] as String? == keyVersion,
           stored["etagStateHash"] as Data? == stateHash(json, identity: identity, avatarPrefixes: avatarPrefixes) {
            etag = stored["etag"]
        }
        return LocalState(profile: p, capabilities: capabilities, etag: etag)
    }

    /// `ProfileEtagState`: the fields a v2 fetch writes, the identity key with them, and where
    /// photos may come from.
    static func stateHash(_ json: [String: Any], identity: IdentityKey, avatarPrefixes: [String]) -> Data {
        var fields = ["profileName", "profileFamilyName", "about", "aboutEmoji", "remoteAvatarUrl"].map { json[$0] as? String }
        fields.append((json["sealedSender"] as? Int).map(String.init))
        fields.append(identity.serialize().base64EncodedString())
        fields += avatarPrefixes.map { $0 }
        var bytes = Data()
        for f in fields {
            // Absent and empty differ, and no two lists of fields give the same bytes.
            bytes.append(f == nil ? 0 : 1)
            appendLength(f?.utf8.count ?? 0, into: &bytes)
            bytes.append(contentsOf: Data((f ?? "").utf8))
        }
        return SignalCrypto.sha256(bytes)
    }

    private static func appendLength(_ n: Int, into bytes: inout Data) {
        for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: n >> shift)) }
    }

    /// `setProfileEtag`: a profile without one (v1) clears it.
    static func storeEtag(_ db: Database, serviceId: String, etag: Data?, keyVersion: String, avatarPrefixes: [String]) throws {
        let id = try MessageStore.privateConversation(db, serviceId: serviceId)
        guard let etag, let text = try String.fetchOne(db, sql: "SELECT json FROM conversations WHERE id = ?", arguments: [id]),
              let identity = try ProtocolStore.identityRow(db, serviceId: serviceId)?.key.flatMap({ try? IdentityKey(bytes: $0) })
        else {
            try db.execute(sql: "DELETE FROM profiles WHERE conversationId = ?", arguments: [id])
            return
        }
        let hash = stateHash(try MessageStore.jsonObject(text), identity: identity, avatarPrefixes: avatarPrefixes)
        try db.execute(sql: """
            INSERT INTO profiles (conversationId, etag, etagProfileKeyVersion, etagStateHash) VALUES (?, ?, ?, ?)
            ON CONFLICT(conversationId) DO UPDATE SET etag = excluded.etag, etagProfileKeyVersion = excluded.etagProfileKeyVersion,
              etagStateHash = excluded.etagStateHash
            """, arguments: [id, etag, keyVersion, hash])
    }

    static func storeUnchanged(_ db: Database, _ p: Profile) throws {
        let id = try MessageStore.privateConversation(db, serviceId: p.serviceId)
        let now = MessageStore.now()
        try MessageStore.updateConversationJSON(db, conversationId: id) { json in
            json["capabilities"] = p.capabilities
            json["profileLastFetchedAt"] = now
        }
        try db.execute(sql: "UPDATE conversations SET profileLastFetchedAt = ? WHERE id = ?", arguments: [now, id])
    }
}
