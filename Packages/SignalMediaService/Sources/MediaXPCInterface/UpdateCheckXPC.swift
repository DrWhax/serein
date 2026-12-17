// SignalUpdateChecker.xpc (docs/updates.md): the TUF update check and the release download.
// The service fetches and parses everything (TUF metadata, the release manifest) and holds no
// state: the app passes in the metadata it trusts, by role, and stores what comes back. The app
// re-validates the manifest and checks the downloaded disk image's length and SHA-256 itself.

import CryptoKit
import Foundation

/// One trusted TUF metadata file, as the app stores it for the service.
public struct TrustedMetadata: Codable, Sendable, Equatable {
    public var role: String
    public var bytes: Data

    public init(role: String, bytes: Data) {
        self.role = role
        self.bytes = bytes
    }
}

/// A release, as its signed manifest (a TUF target, `macos-arm64/stable.json`) describes it.
public struct ReleaseManifest: Codable, Sendable, Equatable {
    /// Dotted integers, e.g. 0.3.0 (App/SignalSafe/VERSION).
    public var version: String
    /// The oldest macOS it runs on, e.g. 27.0.
    public var minimumSystemVersion: String
    /// The disk image, https.
    public var url: URL
    public var length: Int
    /// Lower-case hex.
    public var sha256: String
    /// The release page.
    public var releaseNotes: URL?

    public init(version: String, minimumSystemVersion: String, url: URL, length: Int, sha256: String, releaseNotes: URL?) {
        self.version = version
        self.minimumSystemVersion = minimumSystemVersion
        self.url = url
        self.length = length
        self.sha256 = sha256
        self.releaseNotes = releaseNotes
    }

    public static let maxDownloadBytes = 512 << 20

    /// Throws unless every field is well formed and both URLs start with `urlPrefix`.
    public func validated(urlPrefix: String) throws -> ReleaseManifest {
        func https(_ u: URL) -> Bool {
            guard let c = URLComponents(url: u, resolvingAgainstBaseURL: false), c.scheme == "https", c.user == nil, c.password == nil, c.port == nil else { return false }
            return u.absoluteString.hasPrefix(urlPrefix) && !u.absoluteString.contains("..")
        }
        guard ReleaseVersion(version) != nil, ReleaseVersion(minimumSystemVersion) != nil,
              urlPrefix.hasPrefix("https://"), https(url), releaseNotes.map(https) ?? true,
              length > 0, length <= Self.maxDownloadBytes,
              sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (0x30 ... 0x39).contains($0) || (0x61 ... 0x66).contains($0) })
        else { throw MediaProcessingError.invalidResult }
        return self
    }

    /// True if `data` is the disk image this manifest describes.
    public func matches(_ data: Data) -> Bool {
        guard data.count == length else { return false }
        let digits = Array("0123456789abcdef".utf8)
        var hex: [UInt8] = []
        for b in SHA256.hash(data: data) {
            hex.append(digits[Int(b >> 4)])
            hex.append(digits[Int(b & 0xF)])
        }
        return String(decoding: hex, as: UTF8.self) == sha256
    }
}

/// Dotted non-negative integers (1 to 4 parts), compared numerically.
public struct ReleaseVersion: Comparable, Sendable, CustomStringConvertible {
    public let parts: [Int]

    public init?(_ s: String) {
        let p = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (1 ... 4).contains(p.count), p.allSatisfy({ !$0.isEmpty && $0.count <= 6 && $0.utf8.allSatisfy { (0x30 ... 0x39).contains($0) } }) else { return nil }
        parts = p.map { Int($0)! }
    }

    public static func < (a: ReleaseVersion, b: ReleaseVersion) -> Bool {
        let n = max(a.parts.count, b.parts.count)
        let x = a.parts + Array(repeating: 0, count: n - a.parts.count)
        let y = b.parts + Array(repeating: 0, count: n - b.parts.count)
        return x.lexicographicallyPrecedes(y)
    }

    public static func == (a: ReleaseVersion, b: ReleaseVersion) -> Bool { !(a < b) && !(b < a) }

    public var description: String { parts.map(String.init).joined(separator: ".") }
}

public enum UpdateCheckRequest: Codable, Sendable {
    /// Refresh the TUF repository at `repository` (its `metadata/` and `targets/`), then fetch
    /// and parse `target`, the release manifest.
    case check(repository: URL, target: String, trusted: [TrustedMetadata])
    /// The disk image a manifest names, checked against it.
    case download(ReleaseManifest)

    public static let maxBytes = 16 << 20
}

public struct UpdateCheckReply: Codable, Sendable {
    /// The metadata the service now trusts (all of it, changed or not), for the app to store.
    public var trusted: [TrustedMetadata]
    /// The release the repository lists; nil when the check failed or lists none.
    public var manifest: ReleaseManifest?
    /// Why the check failed (expired metadata, a signature, the network), for the log.
    public var failure: String?

    public init(trusted: [TrustedMetadata], manifest: ReleaseManifest?, failure: String?) {
        self.trusted = trusted
        self.manifest = manifest
        self.failure = failure
    }

    public static let maxBytes = UpdateCheckRequest.maxBytes

    public func validated() throws -> UpdateCheckReply {
        guard trusted.count <= 64, trusted.allSatisfy({ !$0.role.isEmpty && $0.role.utf8.count <= 255 && $0.bytes.count <= 8 << 20 }),
              (failure?.utf8.count ?? 0) <= 4096 else { throw MediaProcessingError.invalidResult }
        return self
    }
}

#if !os(Linux)
// macOS only: Linux updates come through Flatpak (docs/updates.md).
public final class UpdateCheckerClient: Sendable {
    public static let serviceName = "org.signalsafe.SignalUpdateChecker"
    let channel: XPCChannel

    public init(timeout: Duration = .seconds(600), target: XPCTarget = .service(UpdateCheckerClient.serviceName),
                peer: XPCPeerRequirement? = XPCPeer.requirement(.updates)) {
        channel = XPCChannel(target, peer: peer, timeout: timeout)
    }

    public func check(repository: URL, target: String, trusted: [TrustedMetadata]) async throws -> UpdateCheckReply {
        let request = try MediaXPCWire.encode(UpdateCheckRequest.check(repository: repository, target: target, trusted: trusted))
        return try MediaXPCWire.decode(UpdateCheckReply.self, try await channel.send(request, maxReply: UpdateCheckReply.maxBytes),
                                       maxBytes: UpdateCheckReply.maxBytes).validated()
    }

    /// The disk image, only if its length and SHA-256 are the manifest's.
    public func download(_ manifest: ReleaseManifest) async throws -> Data {
        let max = manifest.length + 64
        let data = try MediaXPCWire.decode(Data.self, try await channel.send(try MediaXPCWire.encode(UpdateCheckRequest.download(manifest)), maxReply: max),
                                           maxBytes: max)
        guard manifest.matches(data) else { throw MediaProcessingError.invalidResult }
        return data
    }
}
#endif
