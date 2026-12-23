// libsignal's typed profile calls (Signal-Desktop 8.39's profiles v2). They need an HTTP/2
// connection: where the connection is HTTP/1.1 they throw what `needsHTTP2` recognises, and the
// callers use the REST routes.

import Foundation
import LibSignalClient

extension SocketManager {
    /// A fetch or conditional update uses the same parsed recipient and key.
    struct ProfileTarget {
        let aci: Aci
        let key: ProfileKey
        init(_ recipient: String, _ bytes: Data) throws {
            aci = try Aci.parseFrom(serviceIdString: recipient)
            key = try ProfileKey(contents: bytes)
        }

        func version(ifExpected expected: Bool) throws -> ProfileKeyVersion? {
            expected ? try key.getProfileKeyVersion(userId: aci) : nil
        }
    }

    /// `getProfileV2IfChanged`: nil when `etag` is still current. With an access key on the
    /// unauthenticated connection, otherwise on ours.
    func profile(aci: String, profileKey: Data, accessKey: Data?, etag: Data? = nil, avatarPrefixes: [String]) async throws -> FetchedProfile? {
        let target = try ProfileTarget(aci, profileKey)
        let cdn = try AvatarCdnUrlValidationConfig.fromUrlPrefixes(avatarPrefixes)
        if let accessKey {
            return try await withUnauthenticated { chat in
                try await chat.getProfile(aci: target.aci, profileKey: target.key, auth: .accessKey(accessKey), etag: etag, avatarCdnUrlValidationConfig: cdn)
            }
        }
        return try await withAuthenticated { chat in
            try await chat.getProfile(aci: target.aci, profileKey: target.key, etag: etag, avatarCdnUrlValidationConfig: cdn)
        }
    }

    /// `setProfileV2`. `expectedVersion`: whether the account is to have this key's version now
    /// (false: none yet).
    func setProfile(_ profile: LibSignalClient.Profile, aci: String, profileKey: Data, expectedDataHash: Data?, expectedVersion: Bool,
                    avatarPrefixes: [String]) async throws {
        let target = try ProfileTarget(aci, profileKey)
        let cdn = try AvatarCdnUrlValidationConfig.fromUrlPrefixes(avatarPrefixes)
        let version = try target.version(ifExpected: expectedVersion)
        try await withAuthenticated { chat in
            _ = try await chat.setProfile(aci: target.aci, profileKey: target.key, profile: profile, expectedCurrentDataHash: expectedDataHash,
                                          expectedCurrentProfileKeyVersion: version, avatarCdnUrlValidationConfig: cdn)
        }
    }

    /// The badges of ours that others see (`getAccountEntitlements`).
    func visibleBadgeIds() async throws -> [String] {
        try await withAuthenticated { chat in try await chat.getAccountEntitlements() }.badges.filter(\.visible).map(\.id)
    }

    /// `getAccountCapabilities`
    func ownCapabilities() async throws -> Set<DeviceCapability> {
        try await withAuthenticated { chat in try await chat.getAccountCapabilities() }
    }

    /// `getPublicCapabilities`; without an access key the account gives unrestricted access.
    func capabilities(aci: String, accessKey: Data?) async throws -> Set<DeviceCapability> {
        let aci = try Aci.parseFrom(serviceIdString: aci)
        return try await withUnauthenticated { chat in
            try await chat.getCapabilities(aci: aci, auth: accessKey.map { .accessKey($0) } ?? .unrestrictedUnauthenticatedAccess)
        }
    }

    /// `checkAccountExistence`
    func accountExists(aci: String) async throws -> Bool {
        let aci = try Aci.parseFrom(serviceIdString: aci)
        return try await withUnauthenticated { chat in try await chat.accountExists(aci) }
    }
}
