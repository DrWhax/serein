// Profile fetch and decryption (port of Desktop ts/services/profiles.preload.ts
// doGetProfile + ts/Crypto.node.ts decryptProfile/decryptProfileName):
//
//   GET v1/profile/<aci>/<profileKeyVersion>   (versioned, when we know the profile key)
//   GET v1/profile/<serviceId>                 (otherwise: identity key and capabilities only)
//
// Sent unauthenticated with the Unidentified-Access-Key when we have one (falls back to
// the authenticated socket on 401). With profiles v2 on, a fetch with a profile key goes
// through libsignal instead (ProfilesV2.swift). Encrypted fields are AES-256-GCM under the profile key;
// names are `given ‖ 0x00 ‖ family` zero-padded. The access-key verifier tells whether
// sealed sender works for this contact.

import Foundation
import GRDB
import LibSignalClient
import Synchronization

public struct Profile: Sendable, Equatable {
    public var serviceId: String
    public var givenName: String?
    public var familyName: String?
    public var about: String?
    public var aboutEmoji: String?
    public var avatarPath: String?
    public var identityKey: IdentityKey
    public var sealedSender: SealedSenderMode
    public var capabilities: [String: Bool]
    /// What re-writing our own profile must carry over unchanged (`writeProfile` re-sends every
    /// field): the payment address as the server holds it (encrypted, passed through), and
    /// the badges we show.
    public var paymentAddress: String? = nil
    public var visibleBadgeIds: [String] = []
}

public enum ProfileError: Error, Equatable {
    case notFound(String)
    case invalidResponse(String)
}

public final class ProfileService: Sendable {
    let account: Account
    let database: SignalDatabase
    let socket: SocketManager
    /// Where profile avatars go (the local store, encrypted at rest).
    struct Avatars: Sendable {
        var http: HTTPClient
        var store: AttachmentStore
    }
    let avatars: Avatars?
    /// Where they come from: a v1 profile names a path on CDN0, a v2 profile a whole URL, which
    /// must be on one of these.
    let cdnURLs: [Int: URL]
    /// `getAvatarCdnUrlPrefixes`
    var avatarPrefixes: [String] {
        [0, 2, 3].compactMap { cdnURLs[$0]?.absoluteString }.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
    }
    /// When each chat last had its members' profiles refetched on open (`throttledGetProfiles`).
    let openRefreshes = Mutex<[String: ContinuousClock.Instant]>([:])
    /// Avatars larger than this are not downloaded (upstream caps uploads at 5 MiB).
    static let maxAvatarBytes = 10 << 20

    public init(account: Account, database: SignalDatabase, socket: SocketManager, cdnURLs: [Int: URL], http: HTTPClient? = nil,
                store: AttachmentStore? = nil) {
        self.account = account
        self.database = database
        self.socket = socket
        self.cdnURLs = cdnURLs
        if let http, let store { avatars = Avatars(http: http, store: store) } else { avatars = nil }
    }

    struct Response: Decodable {
        var identityKey: String
        var name: String?
        var about: String?
        var aboutEmoji: String?
        var avatar: String?
        var unidentifiedAccess: String?
        var unrestrictedUnidentifiedAccess: Bool?
        var paymentAddress: String?
        struct Badge: Decodable {
            var id: String
            var visible: Bool?
        }
        var badges: [Badge]?
    }

    @discardableResult
    public func fetch(_ serviceId: String) async throws -> Profile {
        let (profileKey, useV2): (Data?, Bool) = try await database.pool.read { db in
            (try self.storedProfileKey(db, serviceId: serviceId), try Self.isV2Enabled(db))
        }
        if useV2, let profileKey, profileKey.count == 32, let aci = try? Aci.parseFrom(serviceIdString: serviceId) {
            let key = try ProfileKey(contents: profileKey)
            let version = String(decoding: try key.getProfileKeyVersion(userId: aci).serialize(), as: UTF8.self)
            switch try await fetchV2(serviceId, profileKey: profileKey, accessKey: key.deriveAccessKey(), keyVersion: version) {
            case .profile(let profile): return profile
            case .useREST: break
            case .withoutKey: return try await fetchREST(serviceId, profileKey: nil)
            }
        }
        return try await fetchREST(serviceId, profileKey: profileKey)
    }

    func storedProfileKey(_ db: Database, serviceId: String) throws -> Data? {
        if serviceId == self.account.aci {
            // The stored one first: the phone may have changed it since we started.
            return try Items.get(db, "profileKey", as: String.self).flatMap { Data(base64Encoded: $0) } ?? account.profileKey
        }
        guard let json = try String.fetchOne(db, sql: "SELECT json FROM conversations WHERE serviceId = ? AND type = 'private'", arguments: [serviceId])
        else { return nil }
        return (try MessageStore.jsonObject(json)["profileKey"] as? String).flatMap { Data(base64Encoded: $0) }
    }

    func fetchREST(_ serviceId: String, profileKey: Data?) async throws -> Profile {
        var path = "/v1/profile/\(serviceId)"
        var accessKey: Data? = nil
        if let profileKey, profileKey.count == 32, let aci = try? Aci.parseFrom(serviceIdString: serviceId) {
            let key = try ProfileKey(contents: profileKey)
            // The 64-byte version is already lowercase hex text.
            path += "/" + String(decoding: try key.getProfileKeyVersion(userId: aci).serialize(), as: UTF8.self)
            accessKey = key.deriveAccessKey()
        }

        let body: Data
        do {
            if let accessKey, serviceId != account.aci {
                do {
                    body = try await socket.unauthenticatedRequest("GET", path, headers: ["unidentified-access-key": accessKey.base64EncodedString()])
                } catch let e as ChatRequestError where e.status == 401 {
                    body = try await socket.authenticatedRequest("GET", path)
                }
            } else {
                body = try await socket.authenticatedRequest("GET", path)
            }
        } catch let e as ChatRequestError where e.status == 404 {
            throw ProfileError.notFound(serviceId)
        }
        let r = try JSONDecoder().decode(Response.self, from: body)
        let capabilities = ((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["capabilities"] as? [String: Any] ?? [:])
            .compactMapValues { $0 as? Bool }

        guard let identityBytes = Data(lenientBase64: r.identityKey), let identity = try? IdentityKey(bytes: identityBytes) else {
            throw ProfileError.invalidResponse("identityKey")
        }
        var profile = Profile(serviceId: serviceId, identityKey: identity, sealedSender: .disabled, capabilities: capabilities)
        profile.avatarPath = r.avatar
        profile.paymentAddress = r.paymentAddress
        profile.visibleBadgeIds = (r.badges ?? []).filter { $0.visible == true }.map(\.id)
        if let profileKey {
            if let n = r.name.flatMap({ Data(base64Encoded: $0) }) { (profile.givenName, profile.familyName) = try Self.decryptName(n, profileKey: profileKey) }
            if let a = r.about.flatMap({ Data(base64Encoded: $0) }) { profile.about = try Self.decryptString(a, profileKey: profileKey) }
            if let e = r.aboutEmoji.flatMap({ Data(base64Encoded: $0) }) { profile.aboutEmoji = try Self.decryptString(e, profileKey: profileKey) }
        }
        if r.unrestrictedUnidentifiedAccess == true {
            profile.sealedSender = .unrestricted
        } else if let accessKey, let verifier = r.unidentifiedAccess.flatMap({ Data(base64Encoded: $0) }),
                  SignalCrypto.constantTimeEqual(Self.accessKeyVerifier(accessKey), verifier) {
            profile.sealedSender = .enabled
        }

        let result = profile
        try await database.pool.write { db in
            try self.checkProfileResult(db, serviceId: serviceId, key: profileKey)
            try self.store(db, result)
        }
        if let url = result.avatarPath, let profileKey { try? await fetchAvatar(serviceId: serviceId, url: url, profileKey: profileKey) }
        return result
    }

    /// `throttledGetProfiles` (lodash throttle of `getProfiles`, five minutes).
    static let openRefreshInterval: Duration = .seconds(5 * 60)

    /// `onConversationOpened` → `conversation.throttledGetProfiles()`: refetch the profiles of
    /// the chat's members (the contact, or every member of a group) so a changed name, about
    /// or photo shows up; a profile is otherwise fetched only once. At most once per five
    /// minutes per chat; failures are dropped, as upstream's are.
    public func refreshOnOpen(conversationId: String, now: ContinuousClock.Instant = .now) async {
        guard claimOpenRefresh(conversationId, now: now) else { return }
        guard let ids = try? await database.pool.read({ try Self.memberServiceIds($0, conversationId: conversationId) }), !ids.isEmpty else { return }
        await SignalClient.forEach(ids, concurrency: 4) { [self] id in _ = try? await fetch(id) }
    }

    /// Whether a refresh of `conversationId` is due at `now` (and, if so, records it).
    func claimOpenRefresh(_ conversationId: String, now: ContinuousClock.Instant) -> Bool {
        openRefreshes.withLock { last in
            if let previous = last[conversationId], now - previous < Self.openRefreshInterval { return false }
            last[conversationId] = now
            return true
        }
    }

    /// `getMembers`: a direct chat's contact (by ACI: a PNI-only contact has no profile to fetch
    /// with a key), or a group's current members.
    static func memberServiceIds(_ db: Database, conversationId: String) throws -> [String] {
        guard let row = try Row.fetchOne(db, sql: "SELECT type, serviceId, json FROM conversations WHERE id = ?", arguments: [conversationId])
        else { return [] }
        switch row["type"] as String? {
        case "private":
            guard let id: String = row["serviceId"], !id.isEmpty, !id.hasPrefix("PNI:") else { return [] }
            return [id]
        case "group":
            let json = (try? MessageStore.jsonObject(row["json"] ?? "{}")) ?? [:]
            var seen = Set<String>()
            return (json["membersV2"] as? [[String: Any]] ?? []).compactMap { $0["aci"] as? String }.filter { !$0.isEmpty && seen.insert($0).inserted }
        default:
            return []
        }
    }

    /// `setAndMaybeFetchProfileAvatar`: download only for accepted chats and people in a group
    /// with us; keep the stored file while the URL is unchanged; decrypt with the profile key
    /// (AES-256-GCM) and store encrypted at rest as `profileAvatar` {url, path, localKey, …}.
    /// `startAvatarDownload`: the photo of someone we have not accepted, downloaded because the
    /// user asked (it is not fetched for them otherwise).
    public func downloadAvatar(serviceId: String) async throws {
        let found = try await database.pool.read { db -> (url: String, key: Data)? in
            guard let json = try String.fetchOne(db, sql: "SELECT json FROM conversations WHERE serviceId = ? AND type = 'private'", arguments: [serviceId])
                .map(MessageStore.jsonObject), let url = json["remoteAvatarUrl"] as? String,
                  let key = (json["profileKey"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return nil }
            return (url, key)
        }
        guard let found else { return }
        try await fetchAvatar(serviceId: serviceId, url: found.url, profileKey: found.key, force: true)
    }

    func checkProfileResult(_ db: Database, serviceId: String, key: Data?) throws {
        guard try account.ownsCurrentLink(db),
              try serviceId == account.aci || !MessageSender.isBlocked(db, serviceId: serviceId),
              try key == nil || storedProfileKey(db, serviceId: serviceId) == key
        else { throw ProfileError.invalidResponse("profile authorization changed") }
    }

    func fetchAvatar(serviceId: String, url: String, profileKey: Data, force: Bool = false) async throws {
        guard let avatars else { return }
        let ourAci = account.aci
        let decision = try await database.pool.read { db -> (conversationId: String, download: Bool)? in
            guard let row = try Row.fetchOne(db, sql: "SELECT id, json FROM conversations WHERE serviceId = ? AND type = 'private'", arguments: [serviceId])
            else { return nil }
            let id: String = row["id"]
            let json = try MessageStore.jsonObject(row["json"])
            if let existing = json["profileAvatar"] as? [String: Any], let known = existing["url"] as? String,
               ProfileAvatarURL.record(known).path == ProfileAvatarURL.record(url).path, existing["localKey"] != nil {
                return (id, false)
            }
            let accepted = try ConversationState.isAccepted(db, conversationId: id, ourAci: ourAci, ignoreEmptyConvo: true)
            if serviceId == ourAci || accepted || force {
                return (id, true)
            }
            let inGroup = try String.fetchOne(db, sql: """
                SELECT 1 FROM conversations, json_each(conversations.json, '$.membersV2') AS m
                WHERE conversations.type = 'group' AND coalesce(json_extract(conversations.json, '$.left'), 0) = 0
                  AND json_extract(m.value, '$.aci') = ? LIMIT 1
                """, arguments: [serviceId]) != nil
            return (id, inGroup)
        }
        guard let decision, decision.download else { return }
        guard let source = avatarURL(url) else { throw ProfileError.invalidResponse("avatar URL") }
        let (_, blob) = try await avatars.http.send("GET", source)
        guard blob.count <= Self.maxAvatarBytes else { throw ProfileError.invalidResponse("avatar too large") }
        let image = try SignalCrypto.aes256GCMDecrypt(key: profileKey, blob)
        let (old, path) = try await database.pool.write { db -> (String?, String) in
            try self.checkProfileResult(db, serviceId: serviceId, key: profileKey)
            guard try String.fetchOne(db, sql: "SELECT json_extract(json, '$.remoteAvatarUrl') FROM conversations WHERE id = ? AND serviceId = ?",
                                      arguments: [decision.conversationId, serviceId]) == url
            else { throw ProfileError.invalidResponse("avatar changed") }
            let saved = try avatars.store.storeLocally(image)
            var previous: String?
            try MessageStore.updateConversationJSON(db, conversationId: decision.conversationId) { json in
                previous = (json["profileAvatar"] as? [String: Any])?["path"] as? String
                json["profileAvatar"] = ["url": url, "path": saved.path, "localKey": saved.localKey.base64EncodedString(), "hash": saved.plaintextHash,
                                         "size": image.count]
            }
            return (previous, saved.path)
        }
        if let old, old != path { try? avatars.store.delete(old) }
    }

    /// `getAvatar`: a path is on CDN0; a whole URL is only followed to one of Signal's CDNs.
    func avatarURL(_ stored: String) -> URL? {
        guard stored.hasPrefix("https://") || stored.hasPrefix("http://") else { return cdnURLs[0]?.appendingPathComponent(stored) }
        guard let url = URL(string: stored), avatarPrefixes.contains(where: { stored.hasPrefix($0) }) else { return nil }
        return url
    }

    /// A member's ExpiringProfileKeyCredential (needed to add them to a group with a
    /// presentation): cached on the conversation as `profileKeyCredential` +
    /// `profileKeyCredentialExpiration`, else fetched with a versioned profile request carrying a
    /// credential request (`credentialType=expiringProfileKey`). nil without a profile key.
    public func expiringCredential(_ aci: String, serverPublicParams: Data, now: Date = Date()) async throws -> ExpiringProfileKeyCredential? {
        let (profileKey, cached): (Data?, Data?) = try await database.pool.read { db in
            if aci == self.account.aci {
                let stored = try Items.get(db, "profileKey", as: String.self).flatMap { Data(base64Encoded: $0) }
                let key = self.account.profileKey ?? stored
                let c = (try Items.get(db, "profileKeyCredential", as: String.self)).flatMap { Data(base64Encoded: $0) }
                return (key, c)
            }
            guard let json = try String.fetchOne(db, sql: "SELECT json FROM conversations WHERE serviceId = ? AND type = 'private'", arguments: [aci])
                .map(MessageStore.jsonObject) else { return (nil, nil) }
            return ((json["profileKey"] as? String).flatMap { Data(base64Encoded: $0) }, (json["profileKeyCredential"] as? String).flatMap { Data(base64Encoded: $0) })
        }
        if let cached, let c = try? ExpiringProfileKeyCredential(contents: cached), c.expirationTime > now.addingTimeInterval(3600) { return c }
        guard let profileKey, profileKey.count == 32 else { return nil }
        let userId = try Aci.parseFrom(serviceIdString: aci)
        let key = try ProfileKey(contents: profileKey)
        let ops = ClientZkProfileOperations(serverPublicParams: try ServerPublicParams(contents: serverPublicParams))
        let context = try ops.createProfileKeyCredentialRequestContext(userId: userId, profileKey: key)
        let version = String(decoding: try key.getProfileKeyVersion(userId: userId).serialize(), as: UTF8.self)
        let path = "/v1/profile/\(aci)/\(version)/\(try context.getRequest().serialize().hexString)?credentialType=expiringProfileKey"
        let body = try await socket.authenticatedRequest("GET", path)
        struct R: Decodable { var credential: String? }
        guard let response = try JSONDecoder().decode(R.self, from: body).credential.flatMap({ Data(base64Encoded: $0) }) else { return nil }
        let credential = try ops.receiveExpiringProfileKeyCredential(profileKeyCredentialRequestContext: context,
                                                                     profileKeyCredentialResponse: ExpiringProfileKeyCredentialResponse(contents: response), now: now)
        let b64 = credential.serialize().base64EncodedString(), expiration = Int64(credential.expirationTime.timeIntervalSince1970 * 1000)
        try await database.pool.write { db in
            if aci == self.account.aci {
                try Items.set(db, "profileKeyCredential", b64)
            } else {
                let id = try MessageStore.privateConversation(db, serviceId: aci)
                try MessageStore.updateConversationJSON(db, conversationId: id) { json in
                    json["profileKeyCredential"] = b64
                    json["profileKeyCredentialExpiration"] = expiration
                }
            }
        }
        return credential
    }

    func store(_ db: Database, _ p: Profile) throws {
        // `updateIdentityKey`: a changed key is recorded with its notice; whether we may send
        // to it is the identity store's decision (approval, or unverified for a verified contact).
        try account.aciStore().updateIdentityKey(db, p.identityKey, serviceId: p.serviceId)
        let conversationId = try MessageStore.privateConversation(db, serviceId: p.serviceId)
        let now = MessageStore.now()
        // `setEncryptedProfileName`: a changed name (the given and family names together) is noted.
        if p.givenName != nil {
            let old = try Row.fetchOne(db, sql: "SELECT profileName, profileFamilyName FROM conversations WHERE id = ?", arguments: [conversationId])
            func combined(_ given: String?, _ family: String?) -> String? {
                let parts = [given, family].compactMap { $0 }.filter { !$0.isEmpty }
                return parts.isEmpty ? nil : parts.joined(separator: " ")
            }
            try ChatEventNotices.profileNameChanged(db, conversationId: conversationId, serviceId: p.serviceId,
                                                    oldName: combined(old?["profileName"], old?["profileFamilyName"]),
                                                    newName: combined(p.givenName, p.familyName), ourAci: account.aci)
        }
        try MessageStore.updateConversationJSON(db, conversationId: conversationId) { json in
            if p.givenName != nil {
                json["profileName"] = p.givenName
                json["profileFamilyName"] = p.familyName
            }
            json["about"] = p.about
            json["aboutEmoji"] = p.aboutEmoji
            // The CDN path; the downloaded file is `profileAvatar` (fetchAvatar). No avatar: drop it.
            json["remoteAvatarUrl"] = p.avatarPath
            if p.avatarPath == nil { json["profileAvatar"] = nil }
            json["sealedSender"] = p.sealedSender.rawValue
            json["capabilities"] = p.capabilities
            json["profileLastFetchedAt"] = now
        }
        let full = p.givenName.map { [$0, p.familyName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ") }
        try db.execute(sql: """
            UPDATE conversations SET profileName = coalesce(?, profileName), profileFamilyName = iif(? IS NULL, profileFamilyName, ?),
              profileFullName = coalesce(?, profileFullName), profileLastFetchedAt = ? WHERE id = ?
            """, arguments: [p.givenName, p.givenName, p.familyName, full, now, conversationId])
    }

    // MARK: crypto

    /// HMAC-SHA256(accessKey, 32 zero bytes): what the server stores to check access keys.
    public static func accessKeyVerifier(_ accessKey: Data) -> Data {
        SignalCrypto.hmacSHA256(key: accessKey, Data(count: 32))
    }

    /// `decryptProfile`: the padded plaintext of a profile field. Upstream refuses anything
    /// shorter than nonce ‖ one byte ‖ tag.
    static func decryptPadded(_ data: Data, profileKey: Data) throws -> Data {
        guard data.count >= 12 + 16 + 1 else { throw SignalCryptoError.badLength("profile field \(data.count)") }
        return try SignalCrypto.aes256GCMDecrypt(key: profileKey, data)
    }

    /// The bytes up to the first NUL (upstream `trimForDisplay`).
    static func untilNUL(_ data: Data) -> Data {
        data.prefix { $0 != 0 }
    }

    static func decryptString(_ data: Data, profileKey: Data) throws -> String? {
        let s = String(decoding: untilNUL(try decryptPadded(data, profileKey: profileKey)), as: UTF8.self)
        return s.isEmpty ? nil : s
    }

    /// `decryptProfileName`: the given name runs to the first NUL, the family name is the
    /// next run of non-NUL bytes after it (anything past a second NUL is padding).
    public static func decryptName(_ data: Data, profileKey: Data) throws -> (String?, String?) {
        let padded = try decryptPadded(data, profileKey: profileKey)
        let given = untilNUL(padded)
        let family = untilNUL(padded.dropFirst(given.count + 1))
        return (given.isEmpty ? nil : String(decoding: given, as: UTF8.self), family.isEmpty ? nil : String(decoding: family, as: UTF8.self))
    }

    /// Encrypts a name the way clients upload it (padded to 53 or 257 bytes).
    public static func encryptName(given: String, family: String?, profileKey: Data) throws -> Data {
        var plain = Data(given.utf8)
        if let family, !family.isEmpty { plain.append(0); plain.append(contentsOf: family.utf8) }
        return try encryptPadded(plain, lengths: PaddedLengths.name, profileKey: profileKey)
    }

    /// `PaddedLengths`
    public enum PaddedLengths {
        public static let name = [53, 257]
        public static let about = [128, 254, 512]
        public static let aboutEmoji = [32]
    }

    /// `encryptProfileItemWithPadding`: zero-padded to the first length that fits.
    public static func encryptPadded(_ item: Data, lengths: [Int], profileKey: Data) throws -> Data {
        guard let length = lengths.first(where: { item.count <= $0 }) else { throw ProfileWriteError.tooLong }
        return try SignalCrypto.aes256GCMEncrypt(key: profileKey, item + Data(count: length - item.count))
    }
}
