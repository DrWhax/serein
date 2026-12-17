// The TUF client workflow (specification section 5, in python-tuf ngclient's order and with its
// choices where the spec leaves room): root rotation one version at a time, then timestamp,
// snapshot and top-level targets, then a pre-order search of delegations for a target. Trusted
// metadata is read from and written to a TUFStore; nothing is written that has not passed every
// check. Rollback protection compares with what the store held, even when that has expired.

import Foundation

/// Where the client keeps the metadata it trusts, by role name.
public protocol TUFStore: AnyObject {
    func load(_ role: String) -> [UInt8]?
    func save(_ role: String, _ bytes: [UInt8]) throws
}

public enum TUFLocation: Sendable, Equatable {
    /// A path under the metadata base URL, already percent-encoded.
    case metadata(String)
    /// A path under the target base URL, already percent-encoded.
    case target(String)
}

public protocol TUFRemote: Sendable {
    /// The file's bytes; nil when the repository says it does not exist (HTTP 403 or 404).
    /// Throws for other failures, and for a body longer than `maxLength`.
    func fetch(_ location: TUFLocation, maxLength: Int) async throws -> [UInt8]?
}

public struct TUFConfig: Sendable {
    public var maxRootRotations = 32
    public var maxDelegations = 32
    public var rootMaxLength = 512 << 10
    public var timestampMaxLength = 16 << 10
    public var snapshotMaxLength = 2 << 20
    public var targetsMaxLength = 5 << 20
    public var prefixTargetsWithHash = true

    public init() {}
}

public final class TUFUpdater {
    let store: any TUFStore
    let remote: any TUFRemote
    /// Seconds since 1970: the reference time for every expiry check.
    let now: Int64
    let config: TUFConfig

    public private(set) var root: TUFRoot
    public private(set) var timestamp: TUFTimestamp?
    public private(set) var snapshot: TUFSnapshot?
    public private(set) var targets: [String: TUFTargets] = [:]
    /// Each loaded targets role's bytes and the delegator they were checked against.
    var verified: [String: (parent: String?, bytes: [UInt8])] = [:]

    struct EqualVersion: Error {}

    /// Starts from the store's root, which must be signed by itself (its expiry is not checked
    /// here: a newer root may follow).
    public init(store: any TUFStore, remote: any TUFRemote, now: Int64, config: TUFConfig = TUFConfig()) throws {
        guard let data = store.load("root") else { throw TUFError.noTrustedRoot }
        let env = try TUFEnvelope(data)
        let root = try TUFRoot(env)
        try env.verify(by: root.role("root"), keys: root.keys, name: "root")
        self.store = store
        self.remote = remote
        self.now = now
        self.config = config
        self.root = root
    }

    /// Brings root, timestamp, snapshot and top-level targets up to date.
    public func refresh() async throws {
        try await loadRoot()
        try await loadTimestamp()
        try await loadSnapshot()
        _ = try await loadTargets("targets", parent: nil)
    }

    // MARK: root

    func loadRoot() async throws {
        let lower = root.common.version + 1
        for version in lower ..< lower + config.maxRootRotations {
            guard let data = try await remote.fetch(.metadata("\(version).root.json"), maxLength: config.rootMaxLength) else { break }
            try updateRoot(data)
            try store.save("root", data)
        }
    }

    func updateRoot(_ data: [UInt8]) throws {
        let env = try TUFEnvelope(data)
        let new = try TUFRoot(env)
        try env.verify(by: root.role("root"), keys: root.keys, name: "root")
        guard new.common.version == root.common.version + 1 else {
            throw TUFError.badVersion("root \(new.common.version), expected \(root.common.version + 1)")
        }
        try env.verify(by: new.role("root"), keys: new.keys, name: "root")
        root = new
    }

    // MARK: timestamp

    func loadTimestamp() async throws {
        if let local = store.load("timestamp") {
            // Kept as the rollback reference even if it has expired.
            try? updateTimestamp(local)
        }
        guard let data = try await remote.fetch(.metadata("timestamp.json"), maxLength: config.timestampMaxLength) else {
            throw TUFError.download("timestamp.json not found")
        }
        do {
            try updateTimestamp(data)
        } catch is EqualVersion {
            return
        }
        try store.save("timestamp", data)
    }

    func updateTimestamp(_ data: [UInt8]) throws {
        guard !root.common.isExpired(at: now) else { throw TUFError.expired("root") }
        let env = try TUFEnvelope(data)
        let new = try TUFTimestamp(env)
        try env.verify(by: root.role("timestamp"), keys: root.keys, name: "timestamp")
        if let old = timestamp {
            if new.common.version < old.common.version { throw TUFError.badVersion("timestamp \(new.common.version) < \(old.common.version)") }
            if new.common.version == old.common.version { throw EqualVersion() }
            if new.snapshotMeta.version < old.snapshotMeta.version {
                throw TUFError.badVersion("snapshot \(new.snapshotMeta.version) < \(old.snapshotMeta.version)")
            }
        }
        timestamp = new
        guard !new.common.isExpired(at: now) else { throw TUFError.expired("timestamp") }
    }

    // MARK: snapshot

    func loadSnapshot() async throws {
        if let local = store.load("snapshot") {
            do {
                try updateSnapshot(local, trusted: true)
                return
            } catch {
                // Not usable as the final snapshot; still the rollback reference if it verified.
            }
        }
        guard let ts = timestamp else { throw TUFError.invalid("no timestamp") }
        let meta = ts.snapshotMeta
        let path = root.consistentSnapshot ? "\(meta.version).snapshot.json" : "snapshot.json"
        guard let data = try await remote.fetch(.metadata(path), maxLength: meta.length ?? config.snapshotMaxLength) else {
            throw TUFError.download("\(path) not found")
        }
        try updateSnapshot(data, trusted: false)
        try store.save("snapshot", data)
    }

    func updateSnapshot(_ data: [UInt8], trusted: Bool) throws {
        guard let ts = timestamp else { throw TUFError.invalid("no timestamp") }
        guard !ts.common.isExpired(at: now) else { throw TUFError.expired("timestamp") }
        if !trusted { try ts.snapshotMeta.verify(data, "snapshot") }
        let env = try TUFEnvelope(data)
        let new = try TUFSnapshot(env)
        try env.verify(by: root.role("snapshot"), keys: root.keys, name: "snapshot")
        if let old = snapshot {
            for (name, info) in old.meta {
                guard let n = new.meta[name] else { throw TUFError.invalid("new snapshot lacks \(name)") }
                if n.version < info.version { throw TUFError.badVersion("\(name) \(n.version) < \(info.version)") }
            }
        }
        snapshot = new
        try checkFinalSnapshot()
    }

    func checkFinalSnapshot() throws {
        guard let s = snapshot, let ts = timestamp else { throw TUFError.invalid("no snapshot") }
        guard !s.common.isExpired(at: now) else { throw TUFError.expired("snapshot") }
        guard s.common.version == ts.snapshotMeta.version else {
            throw TUFError.badVersion("snapshot \(s.common.version), timestamp says \(ts.snapshotMeta.version)")
        }
    }

    // MARK: targets

    func loadTargets(_ role: String, parent: String?) async throws -> TUFTargets {
        if let t = targets[role], let v = verified[role] {
            // A role reached through another delegator must be signed for this one too.
            if v.parent == parent { return t }
            return try updateTargets(v.bytes, role: role, parent: parent)
        }
        if let local = store.load(role) {
            if let t = try? updateTargets(local, role: role, parent: parent) { return t }
        }
        guard let snapshot else { throw TUFError.invalid("no snapshot") }
        guard let meta = snapshot.meta["\(role).json"] else { throw TUFError.invalid("snapshot does not list \(role)") }
        let file = "\(TUFQuote.component(role)).json"
        let path = root.consistentSnapshot ? "\(meta.version).\(file)" : file
        guard let data = try await remote.fetch(.metadata(path), maxLength: meta.length ?? config.targetsMaxLength) else {
            throw TUFError.download("\(path) not found")
        }
        let t = try updateTargets(data, role: role, parent: parent)
        try store.save(role, data)
        return t
    }

    func updateTargets(_ data: [UInt8], role: String, parent: String?) throws -> TUFTargets {
        guard let snapshot else { throw TUFError.invalid("no snapshot") }
        try checkFinalSnapshot()
        let keys: [String: TUFKey], roleKeys: TUFRoleKeys
        if let parent {
            guard let p = targets[parent], let d = p.delegations.first(where: { $0.name == role }) else { throw TUFError.invalid("no delegation to \(role)") }
            keys = p.delegationKeys
            roleKeys = d.keys
        } else {
            keys = root.keys
            roleKeys = root.role("targets")
        }
        guard let meta = snapshot.meta["\(role).json"] else { throw TUFError.invalid("snapshot does not list \(role)") }
        try meta.verify(data, role)
        let env = try TUFEnvelope(data)
        let new = try TUFTargets(env)
        try env.verify(by: roleKeys, keys: keys, name: role)
        guard new.common.version == meta.version else { throw TUFError.badVersion("\(role) \(new.common.version), snapshot says \(meta.version)") }
        guard !new.common.isExpired(at: now) else { throw TUFError.expired(role) }
        targets[role] = new
        verified[role] = (parent, data)
        return new
    }

    /// The target's entry, from the top-level targets or the delegation tree (pre-order, at
    /// most `maxDelegations` roles); nil if no role lists it. Refreshes first if needed.
    public func targetInfo(_ path: String) async throws -> TUFTargetFile? {
        if targets["targets"] == nil { try await refresh() }
        var toVisit: [(role: String, parent: String?)] = [("targets", nil)]
        var visited: [(String, String?)] = []
        while visited.count <= config.maxDelegations, let (role, parent) = toVisit.popLast() {
            if visited.contains(where: { $0.0 == role && $0.1 == parent }) { continue }
            let t = try await loadTargets(role, parent: parent)
            visited.append((role, parent))
            if let found = t.targets[path] { return found }
            var children: [(role: String, parent: String?)] = []
            for d in t.delegations where d.covers(path) {
                children.append((d.name, role))
                if d.terminating {
                    toVisit.removeAll()
                    break
                }
            }
            toVisit.append(contentsOf: children.reversed())
        }
        return nil
    }

    /// The target's bytes, checked against its length and every hash.
    public func download(_ target: TUFTargetFile) async throws -> [UInt8] {
        var path = target.path
        if root.consistentSnapshot, config.prefixTargetsWithHash {
            let prefix = Hex.encode(target.hashes[0].digest)
            if let slash = path.lastIndex(of: "/") {
                path = "\(path[...slash])\(prefix).\(path[path.index(after: slash)...])"
            } else {
                path = "\(prefix).\(path)"
            }
        }
        guard let data = try await remote.fetch(.target(TUFQuote.path(path)), maxLength: target.length) else {
            throw TUFError.download("\(target.path) not found")
        }
        try target.verify(data)
        return data
    }
}

/// Percent-encoding as Python's `urllib.parse.quote`: unreserved characters stay.
public enum TUFQuote {
    static func encode(_ s: String, keepSlash: Bool) -> String {
        var out = ""
        for b in s.utf8 {
            switch b {
            case UInt8(ascii: "A") ... UInt8(ascii: "Z"), UInt8(ascii: "a") ... UInt8(ascii: "z"), UInt8(ascii: "0") ... UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
                out.unicodeScalars.append(Unicode.Scalar(b))
            case UInt8(ascii: "/") where keepSlash:
                out.append("/")
            default:
                let hex = Array("0123456789ABCDEF".utf8)
                out.append("%")
                out.unicodeScalars.append(Unicode.Scalar(hex[Int(b >> 4)]))
                out.unicodeScalars.append(Unicode.Scalar(hex[Int(b & 0xF)]))
            }
        }
        return out
    }

    /// A role name as one path segment (`quote(name, "")`).
    public static func component(_ s: String) -> String { encode(s, keepSlash: false) }
    /// A target path (`quote(path)`: `/` kept).
    public static func path(_ s: String) -> String { encode(s, keepSlash: true) }
}
