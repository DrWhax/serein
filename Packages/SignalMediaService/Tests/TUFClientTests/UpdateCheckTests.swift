// SignalUpdateChecker.xpc's handler against a repository built here (P-384 keys, consistent
// snapshots, laid out as tuf-on-ci publishes it), served by a fake transport. The TUF workflow
// itself is covered by tuf-conformance (Tools/tuf-conformance.sh); these cover Serein's layer:
// the manifest target, what goes back to the app, and the download.

import CryptoKit
import Foundation
import MediaXPCInterface
import Synchronization
import Testing
@testable import TUFClient
@testable import UpdateCheck
import WebFetch

final class FakeWeb: WebTransport, Sendable {
    let files = Mutex<[String: WebResponse]>([:])
    func serve(_ url: String, _ body: [UInt8], status: Int = 200, headers: [String: String] = [:]) {
        files.withLock { $0[url] = WebResponse(status: status, headers: headers, body: Data(body), url: URL(string: url)!) }
    }
    func request(_ method: String, _ url: URL, headers: [String: String], limit: Int) async throws -> WebResponse {
        guard var r = files.withLock({ $0[url.absoluteString] }) else { return WebResponse(status: 404, headers: [:], body: Data(), url: url) }
        r.body = r.body.prefix(limit + 1)
        return r
    }
}

func obj(_ pairs: [(String, JSONValue)]) -> JSONValue {
    var o = JSONObject()
    for (k, v) in pairs { o.append(k, v) }
    return .object(o)
}

struct TestRepo {
    static let base = "https://updates.example/serein/"
    static let target = "macos-arm64/stable.json"
    let key: P384.Signing.PrivateKey
    let web = FakeWeb()
    let now = TUFTime.parse("2027-01-01T00:00:00Z")!

    var keyJSON: JSONValue {
        obj([("keytype", .string("ecdsa")), ("scheme", .string("ecdsa-sha2-nistp384")), ("keyval", obj([("public", .string(key.publicKey.pemRepresentation))]))])
    }

    func sign(_ signed: JSONValue) -> [UInt8] {
        let sig = try! key.signature(for: JSONText.canonical(signed)).derRepresentation
        let file = JSONText.canonical(obj([("signatures", .array([obj([("keyid", .string("k")), ("sig", .string(Hex.encode(Array(sig))))])])), ("signed", signed)]))
        // Files are ordinary JSON (python's json.dumps): canonical form leaves the PEM's newlines
        // raw, and there are none outside strings, so escape every one.
        return file.flatMap { $0 == 0x0A ? [0x5C, 0x6E] : [$0] }
    }

    func common(_ type: String, _ version: Int, expires: String) -> [(String, JSONValue)] {
        [("_type", .string(type)), ("spec_version", .string("1.0.31")), ("version", .integer(Int64(version))), ("expires", .string(expires))]
    }

    var root: [UInt8] {
        let role = obj([("keyids", .array([.string("k")])), ("threshold", .integer(1))])
        return sign(obj(common("root", 1, expires: "2030-01-01T00:00:00Z") + [
            ("consistent_snapshot", .bool(true)), ("keys", obj([("k", keyJSON)])),
            ("roles", obj([("root", role), ("timestamp", role), ("snapshot", role), ("targets", role)])),
        ]))
    }

    static func manifestBytes(version: String, image: [UInt8]) -> [UInt8] {
        let sha = Hex.encode(Array(SHA256.hash(data: image)))
        return JSONText.canonical(obj([
            ("version", .string(version)), ("minimumSystemVersion", .string("27.0")),
            ("url", .string("https://github.com/DrWhax/serein/releases/download/v\(version)/Serein-\(version).dmg")),
            ("length", .integer(Int64(image.count))), ("sha256", .string(sha)),
        ]))
    }

    /// Publishes timestamp `version` over snapshot and targets `version`, listing `manifest`.
    func publish(_ version: Int, manifest: [UInt8], timestampExpires: String = "2027-01-02T00:00:00Z", served: [UInt8]? = nil) {
        let sha = Hex.encode(Array(SHA256.hash(data: manifest)))
        let targets = sign(obj(common("targets", version, expires: "2027-06-01T00:00:00Z") + [
            ("targets", obj([(Self.target, obj([("length", .integer(Int64(manifest.count))), ("hashes", obj([("sha256", .string(sha))]))]))])),
        ]))
        let snapshot = sign(obj(common("snapshot", version, expires: "2027-02-01T00:00:00Z") + [
            ("meta", obj([("targets.json", obj([("version", .integer(Int64(version)))]))])),
        ]))
        let timestamp = sign(obj(common("timestamp", version, expires: timestampExpires) + [
            ("meta", obj([("snapshot.json", obj([("version", .integer(Int64(version)))]))])),
        ]))
        web.serve(Self.base + "metadata/1.root.json", root)
        web.serve(Self.base + "metadata/timestamp.json", timestamp)
        web.serve(Self.base + "metadata/\(version).snapshot.json", snapshot)
        web.serve(Self.base + "metadata/\(version).targets.json", targets)
        web.serve(Self.base + "targets/macos-arm64/\(sha).stable.json", served ?? manifest)
    }

    func check(_ trusted: [TrustedMetadata]) async -> UpdateCheckReply {
        await UpdateCheckXPCHandler.check(repository: URL(string: Self.base)!, target: Self.target, trusted: trusted, transport: web, now: now)
    }

    var initial: [TrustedMetadata] { [TrustedMetadata(role: "root", bytes: Data(root))] }
}

struct UpdateCheckTests {
    let image = Array("a disk image".utf8)

    @Test func checkReturnsTheSignedManifestAndTheTrustedMetadata() async throws {
        let repo = TestRepo()
        repo.publish(1, manifest: TestRepo.manifestBytes(version: "0.3.0", image: image))
        let reply = await repo.check(repo.initial)
        #expect(reply.failure == nil, "\(reply.failure ?? "")")
        #expect(reply.manifest?.version == "0.3.0")
        #expect(reply.manifest?.matches(Data(image)) == true)
        #expect(Set(reply.trusted.map(\.role)) == ["root", "timestamp", "snapshot", "targets"])
        #expect(try reply.validated().manifest?.validated(urlPrefix: "https://github.com/DrWhax/serein/releases/download/") != nil)
        #expect(throws: MediaProcessingError.self) { try reply.manifest?.validated(urlPrefix: "https://github.com/someone-else/") }
    }

    @Test func anOlderTimestampAfterANewerOneIsRefused() async {
        let repo = TestRepo()
        repo.publish(2, manifest: TestRepo.manifestBytes(version: "0.3.1", image: image))
        let first = await repo.check(repo.initial)
        #expect(first.manifest?.version == "0.3.1")
        // The host now serves an older, validly signed repository (rollback).
        let old = TestRepo(keyCopy: repo)
        old.publish(1, manifest: TestRepo.manifestBytes(version: "0.3.0", image: image))
        let second = await old.check(first.trusted)
        #expect(second.manifest == nil)
        #expect(second.failure?.contains("badVersion") == true)
    }

    @Test func expiredTimestampIsRefused() async {
        let repo = TestRepo()
        repo.publish(1, manifest: TestRepo.manifestBytes(version: "0.3.0", image: image), timestampExpires: "2026-12-31T00:00:00Z")
        let reply = await repo.check(repo.initial)
        #expect(reply.manifest == nil)
        #expect(reply.failure?.contains("expired") == true)
        #expect(!reply.trusted.contains { $0.role == "timestamp" })
    }

    @Test func aManifestOtherThanTheSignedOneIsRefused() async {
        let repo = TestRepo()
        let real = TestRepo.manifestBytes(version: "0.3.0", image: image)
        repo.publish(1, manifest: real, served: TestRepo.manifestBytes(version: "9.9.9", image: Array("evil".utf8)))
        let reply = await repo.check(repo.initial)
        #expect(reply.manifest == nil)
        #expect(reply.failure?.contains("lengthOrHashMismatch") == true)
    }

    @Test func unknownManifestFieldsAreRefused() {
        #expect(throws: MediaProcessingError.self) {
            try ReleaseManifestJSON.parse(Array(#"{"version":"1.0","minimumSystemVersion":"27.0","url":"https://x/y.dmg","length":1,"sha256":"\#(String(repeating: "0", count: 64))","extra":1}"#.utf8))
        }
    }

    @Test func downloadFollowsTheAssetRedirectAndChecksTheHash() async throws {
        let web = FakeWeb()
        let manifestJSON = TestRepo.manifestBytes(version: "0.3.0", image: image)
        let manifest = try ReleaseManifestJSON.parse(manifestJSON)
        web.serve(manifest.url.absoluteString, [], status: 302, headers: ["location": "https://release-assets.githubusercontent.com/asset?sig=1"])
        web.serve("https://release-assets.githubusercontent.com/asset?sig=1", image)
        #expect(try await UpdateCheckXPCHandler.download(manifest, transport: web) == Data(image))
        web.serve("https://release-assets.githubusercontent.com/asset?sig=1", Array("a disk imagf".utf8))
        await #expect(throws: MediaProcessingError.self) { try await UpdateCheckXPCHandler.download(manifest, transport: web) }
    }

    @Test func versionsCompareNumerically() {
        #expect(ReleaseVersion("0.10.0")! > ReleaseVersion("0.9.9")!)
        #expect(ReleaseVersion("1.0")! == ReleaseVersion("1.0.0")!)
        #expect(ReleaseVersion("1.0-beta") == nil)
        #expect(ReleaseVersion("") == nil)
    }
}

extension TestRepo {
    /// Another repository state signed with the same key, on a fresh host.
    init(keyCopy other: TestRepo) { key = other.key }

    init() { key = P384.Signing.PrivateKey() }
}
