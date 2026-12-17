// The service side of SignalUpdateChecker.xpc (docs/updates.md): a TUF refresh against the
// repository the app names, the release manifest it lists, and the disk image that manifest
// names. Every byte from the network is parsed here, never in the app.

import Foundation
import MediaXPCInterface
import TUFClient
import WebFetch

/// The app's trusted metadata, held for one request.
final class MemoryStore: TUFStore {
    var files: [(role: String, bytes: [UInt8])]

    init(_ trusted: [TrustedMetadata]) { files = trusted.map { ($0.role, Array($0.bytes)) } }

    func load(_ role: String) -> [UInt8]? { files.first { $0.role == role }?.bytes }

    func save(_ role: String, _ bytes: [UInt8]) throws {
        if let i = files.firstIndex(where: { $0.role == role }) { files[i].bytes = bytes } else { files.append((role, bytes)) }
    }

    var trusted: [TrustedMetadata] { files.map { TrustedMetadata(role: $0.role, bytes: Data($0.bytes)) } }
}

/// The repository as tuf-on-ci publishes it: `<base>metadata/…` and `<base>targets/…`.
struct WebRemote: TUFRemote {
    let base: URL
    let transport: any WebTransport

    func fetch(_ location: TUFLocation, maxLength: Int) async throws -> [UInt8]? {
        let path: String
        switch location {
        case .metadata(let p): path = "metadata/" + p
        case .target(let p): path = "targets/" + p
        }
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL, url.absoluteString.hasPrefix(base.absoluteString) else {
            throw TUFError.download("bad path \(path)")
        }
        let r = try await transport.get(url, headers: [:], limit: maxLength)
        if r.status == 403 || r.status == 404 { return nil }
        guard r.status == 200 else { throw TUFError.download("HTTP \(r.status) for \(path)") }
        guard r.body.count <= maxLength else { throw TUFError.tooLarge(path) }
        return Array(r.body)
    }
}

public enum ReleaseManifestJSON {
    public static let maxBytes = 16 << 10

    /// `{"version": …, "minimumSystemVersion": …, "url": …, "length": …, "sha256": …,
    /// "releaseNotes": …}` (releaseNotes optional); other members are refused.
    public static func parse(_ bytes: [UInt8]) throws -> ReleaseManifest {
        guard bytes.count <= maxBytes, let o = try JSONText.parse(bytes).objectValue else { throw MediaProcessingError.invalidResult }
        let allowed: Set<String> = ["version", "minimumSystemVersion", "url", "length", "sha256", "releaseNotes"]
        guard o.keys.allSatisfy(allowed.contains),
              let version = o["version"]?.stringValue, let minOS = o["minimumSystemVersion"]?.stringValue,
              let urlString = o["url"]?.stringValue, let url = URL(string: urlString),
              let length = o["length"]?.integerValue, length > 0, length <= Int64(ReleaseManifest.maxDownloadBytes),
              let sha256 = o["sha256"]?.stringValue
        else { throw MediaProcessingError.invalidResult }
        var notes: URL?
        if let n = o["releaseNotes"] {
            guard let s = n.stringValue, let u = URL(string: s) else { throw MediaProcessingError.invalidResult }
            notes = u
        }
        return try ReleaseManifest(version: version, minimumSystemVersion: minOS, url: url, length: Int(length), sha256: sha256, releaseNotes: notes)
            .validated(urlPrefix: "https://")
    }
}

public final class UpdateCheckXPCHandler: XPCMessageHandler {
    let transport: any WebTransport
    let gate: RequestGate
    let clock: @Sendable () -> Int64
    /// A whole check or download; the client waits a little longer.
    public static let budget: Duration = .seconds(540)
    /// Redirects followed for a download (GitHub sends release assets to its asset host).
    public static let maxRedirects = 5

    public init(transport: any WebTransport, gate: RequestGate = RequestGate(maxRunning: 1, maxWaiting: 2),
                clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }) {
        self.transport = transport
        self.gate = gate
        self.clock = clock
    }

    public var maxRequestBytes: Int { UpdateCheckRequest.maxBytes }

    public func reply(to request: XPCMessage) async throws -> XPCMessage {
        let decoded = try MediaXPCWire.decode(UpdateCheckRequest.self, try request.requirePayload(), maxBytes: UpdateCheckRequest.maxBytes)
        let (transport, clock) = (transport, clock)
        return XPCMessage(payload: try await gate.run(budget: Self.budget) {
            switch decoded {
            case .check(let repository, let target, let trusted):
                return try MediaXPCWire.encode(await Self.check(repository: repository, target: target, trusted: trusted, transport: transport, now: clock()))
            case .download(let manifest):
                return try MediaXPCWire.encode(try await Self.download(try manifest.validated(urlPrefix: "https://"), transport: transport))
            }
        })
    }

    public static func check(repository: URL, target: String, trusted: [TrustedMetadata], transport: any WebTransport, now: Int64) async -> UpdateCheckReply {
        let store = MemoryStore(trusted)
        do {
            guard repository.scheme == "https", repository.absoluteString.hasSuffix("/") else { throw TUFError.download("repository must be https and end in /") }
            let updater = try TUFUpdater(store: store, remote: WebRemote(base: repository, transport: transport), now: now)
            try await updater.refresh()
            guard let info = try await updater.targetInfo(target) else { throw TUFError.unknownTarget(target) }
            guard info.length <= ReleaseManifestJSON.maxBytes else { throw TUFError.tooLarge(target) }
            let manifest = try ReleaseManifestJSON.parse(try await updater.download(info))
            return UpdateCheckReply(trusted: store.trusted, manifest: manifest, failure: nil)
        } catch {
            return UpdateCheckReply(trusted: store.trusted, manifest: nil, failure: String(String(describing: error).prefix(1024)))
        }
    }

    public static func download(_ manifest: ReleaseManifest, transport: any WebTransport) async throws -> Data {
        var url = manifest.url
        for _ in 0 ... maxRedirects {
            let r = try await transport.get(url, headers: [:], limit: manifest.length)
            if (300 ..< 400).contains(r.status) {
                guard let location = r.headers["location"], let next = URL(string: location, relativeTo: url)?.absoluteURL, next.scheme == "https" else {
                    throw MediaProcessingError.invalidResult
                }
                url = next
                continue
            }
            guard r.status == 200, manifest.matches(r.body) else { throw MediaProcessingError.invalidResult }
            return r.body
        }
        throw MediaProcessingError.invalidResult
    }
}
