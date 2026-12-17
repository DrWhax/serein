// TUF metadata (specification 1.0, as python-tuf reads it): the signed envelope, keys and
// signature checks, and the four top-level roles plus delegations. Everything here is parsed
// from untrusted bytes; a field of the wrong type, a missing field, a version below 1 or an
// expiry not in the spec's exact format refuses the whole document.

import CryptoKit
import Foundation

public enum TUFError: Error, Equatable, Sendable {
    /// Malformed metadata or a field TUF does not allow.
    case invalid(String)
    /// Fewer valid signatures than the role's threshold.
    case unsigned(String)
    /// A version went backwards, or did not match what the referring metadata says.
    case badVersion(String)
    /// Expired metadata (freeze protection).
    case expired(String)
    /// Length or hashes differ from what the referring metadata says.
    case lengthOrHashMismatch(String)
    /// A download was larger than allowed.
    case tooLarge(String)
    /// The repository answered with an error.
    case download(String)
    /// The target is not listed by any role that may list it.
    case unknownTarget(String)
    /// Local state is unusable (no trusted root).
    case noTrustedRoot
}

// MARK: keys

/// A public key as TUF lists it. Unknown types are kept (a root may list keys this client
/// cannot use) but never verify anything.
public struct TUFKey: Sendable, Equatable {
    public let keytype: String
    public let scheme: String
    public let publicValue: String

    enum Verifier: Sendable {
        case ed25519(Curve25519.Signing.PublicKey)
        case p256(P256.Signing.PublicKey)
        case p384(P384.Signing.PublicKey)
        case unsupported
    }
    let verifier: Verifier

    public static func == (a: TUFKey, b: TUFKey) -> Bool {
        a.keytype == b.keytype && a.scheme == b.scheme && a.publicValue == b.publicValue
    }

    init(_ v: JSONValue) throws {
        guard let o = v.objectValue, let keytype = o["keytype"]?.stringValue, let scheme = o["scheme"]?.stringValue,
              let keyval = o["keyval"]?.objectValue, let pub = keyval["public"]?.stringValue
        else { throw TUFError.invalid("key") }
        self.keytype = keytype
        self.scheme = scheme
        publicValue = pub
        switch (keytype, scheme) {
        case ("ed25519", "ed25519"):
            verifier = Hex.decode(pub).flatMap { try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }.map(Verifier.ed25519) ?? .unsupported
        case ("ecdsa", "ecdsa-sha2-nistp256"), ("ecdsa-sha2-nistp256", "ecdsa-sha2-nistp256"):
            verifier = (try? P256.Signing.PublicKey(pemRepresentation: pub)).map(Verifier.p256) ?? .unsupported
        case ("ecdsa", "ecdsa-sha2-nistp384"), ("ecdsa-sha2-nistp384", "ecdsa-sha2-nistp384"):
            verifier = (try? P384.Signing.PublicKey(pemRepresentation: pub)).map(Verifier.p384) ?? .unsupported
        default:
            verifier = .unsupported
        }
    }

    /// True if `signature` is this key's signature of `data` under its scheme.
    public func verifies(_ signature: [UInt8], of data: [UInt8]) -> Bool {
        switch verifier {
        case .ed25519(let k):
            return signature.count == 64 && k.isValidSignature(signature, for: data)
        case .p256(let k):
            guard let s = try? P256.Signing.ECDSASignature(derRepresentation: signature) else { return false }
            return k.isValidSignature(s, for: data)
        case .p384(let k):
            guard let s = try? P384.Signing.ECDSASignature(derRepresentation: signature) else { return false }
            return k.isValidSignature(s, for: data)
        case .unsupported:
            return false
        }
    }
}

public struct TUFRoleKeys: Sendable, Equatable {
    public let keyids: [String]
    public let threshold: Int

    init(_ v: JSONValue) throws {
        guard let o = v.objectValue, let ids = o["keyids"]?.arrayValue, let t = o["threshold"]?.integerValue, t >= 1, t <= 1024 else {
            throw TUFError.invalid("role keys")
        }
        let keyids = try ids.map { v -> String in
            guard let s = v.stringValue else { throw TUFError.invalid("keyid") }
            return s
        }
        guard Set(keyids).count == keyids.count else { throw TUFError.invalid("duplicate keyids in a role") }
        self.keyids = keyids
        threshold = Int(t)
    }
}

// MARK: envelope

/// `{"signed": …, "signatures": […]}`: the canonical bytes that were signed, and the signatures.
public struct TUFEnvelope: Sendable {
    public let signed: JSONObject
    public let signedBytes: [UInt8]
    public let signatures: [(keyid: String, sig: [UInt8])]

    public init(_ bytes: [UInt8]) throws {
        let doc: JSONValue
        do { doc = try JSONText.parse(bytes) } catch { throw TUFError.invalid("not JSON: \(error)") }
        guard let o = doc.objectValue, let signed = o["signed"]?.objectValue, let sigs = o["signatures"]?.arrayValue else {
            throw TUFError.invalid("envelope")
        }
        var seen = Set<String>()
        signatures = try sigs.map { v in
            guard let s = v.objectValue, let keyid = s["keyid"]?.stringValue, let hex = s["sig"]?.stringValue else { throw TUFError.invalid("signature") }
            guard seen.insert(keyid).inserted else { throw TUFError.invalid("duplicate signature keyid") }
            // A signature that is not hex is kept as empty: it verifies nothing.
            return (keyid, Hex.decode(hex) ?? [])
        }
        self.signed = signed
        signedBytes = JSONText.canonical(.object(signed))
    }

    /// Throws unless at least `role.threshold` distinct keys of `role` (from `keys`) signed it.
    public func verify(by role: TUFRoleKeys, keys: [String: TUFKey], name: String) throws {
        var valid: [TUFKey] = []
        for keyid in role.keyids {
            guard let key = keys[keyid], let sig = signatures.first(where: { $0.keyid == keyid }) else { continue }
            // The same key listed under two keyids counts once.
            if key.verifies(sig.sig, of: signedBytes), !valid.contains(key) { valid.append(key) }
        }
        guard valid.count >= role.threshold else { throw TUFError.unsigned("\(name): \(valid.count) of \(role.threshold) signatures") }
    }
}

// MARK: common fields

public struct TUFCommon: Sendable {
    public let type: String
    public let version: Int
    /// Seconds since 1970.
    public let expires: Int64

    init(_ o: JSONObject, type expected: String) throws {
        guard let type = o["_type"]?.stringValue, type == expected else { throw TUFError.invalid("expected \(expected) metadata") }
        guard let spec = o["spec_version"]?.stringValue else { throw TUFError.invalid("spec_version") }
        let parts = spec.split(separator: ".", omittingEmptySubsequences: false)
        guard (2 ... 3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }), parts[0] == "1" else {
            throw TUFError.invalid("unsupported spec_version \(spec)")
        }
        guard let v = o["version"]?.integerValue, v >= 1, v <= Int64(Int32.max) else { throw TUFError.invalid("version") }
        guard let e = o["expires"]?.stringValue, let t = TUFTime.parse(e) else { throw TUFError.invalid("expires") }
        self.type = type
        version = Int(v)
        expires = t
    }

    public func isExpired(at now: Int64) -> Bool { now >= expires }
}

// MARK: roles

public struct TUFRoot: Sendable {
    public let common: TUFCommon
    public let consistentSnapshot: Bool
    public let keys: [String: TUFKey]
    public let roles: [String: TUFRoleKeys]

    public init(_ env: TUFEnvelope) throws {
        let o = env.signed
        common = try TUFCommon(o, type: "root")
        guard let cs = o["consistent_snapshot"]?.boolValue else { throw TUFError.invalid("consistent_snapshot") }
        consistentSnapshot = cs
        keys = try Self.keys(o["keys"])
        guard let r = o["roles"]?.objectValue else { throw TUFError.invalid("roles") }
        var roles: [String: TUFRoleKeys] = [:]
        for m in r.members { roles[m.key] = try TUFRoleKeys(m.value) }
        for name in ["root", "timestamp", "snapshot", "targets"] where roles[name] == nil { throw TUFError.invalid("missing role \(name)") }
        self.roles = roles
    }

    static func keys(_ v: JSONValue?) throws -> [String: TUFKey] {
        guard let o = v?.objectValue else { throw TUFError.invalid("keys") }
        var out: [String: TUFKey] = [:]
        for m in o.members { out[m.key] = try TUFKey(m.value) }
        return out
    }

    public func role(_ name: String) -> TUFRoleKeys { roles[name]! }
}

/// A `meta` entry: what a timestamp says of snapshot, or a snapshot of a targets file.
public struct TUFMetaFile: Sendable, Equatable {
    public let version: Int
    public let length: Int?
    public let hashes: [(algorithm: String, digest: [UInt8])]?

    public static func == (a: TUFMetaFile, b: TUFMetaFile) -> Bool { a.version == b.version && a.length == b.length }

    init(_ v: JSONValue) throws {
        guard let o = v.objectValue, let ver = o["version"]?.integerValue, ver >= 1, ver <= Int64(Int32.max) else { throw TUFError.invalid("meta version") }
        version = Int(ver)
        if let l = o["length"] {
            guard let n = l.integerValue, n >= 0, n <= Int64(Int32.max) else { throw TUFError.invalid("meta length") }
            length = Int(n)
        } else { length = nil }
        hashes = try o["hashes"].map(TUFHashes.parse)
    }

    func verify(_ data: [UInt8], _ name: String) throws {
        if let length, data.count != length { throw TUFError.lengthOrHashMismatch("\(name): length") }
        if let hashes { try TUFHashes.verify(hashes, data, name) }
    }
}

public struct TUFTimestamp: Sendable {
    public let common: TUFCommon
    public let snapshotMeta: TUFMetaFile

    public init(_ env: TUFEnvelope) throws {
        common = try TUFCommon(env.signed, type: "timestamp")
        guard let meta = env.signed["meta"]?.objectValue, let s = meta["snapshot.json"] else { throw TUFError.invalid("timestamp meta") }
        snapshotMeta = try TUFMetaFile(s)
    }
}

public struct TUFSnapshot: Sendable {
    public let common: TUFCommon
    public let meta: [String: TUFMetaFile]

    public init(_ env: TUFEnvelope) throws {
        common = try TUFCommon(env.signed, type: "snapshot")
        guard let m = env.signed["meta"]?.objectValue else { throw TUFError.invalid("snapshot meta") }
        var meta: [String: TUFMetaFile] = [:]
        for e in m.members { meta[e.key] = try TUFMetaFile(e.value) }
        self.meta = meta
    }
}

public struct TUFTargetFile: Sendable {
    public let path: String
    public let length: Int
    /// In the order the metadata lists them (the first names the file under consistent snapshots).
    public let hashes: [(algorithm: String, digest: [UInt8])]
    public let custom: JSONValue?

    init(path: String, _ v: JSONValue) throws {
        guard let o = v.objectValue, let l = o["length"]?.integerValue, l >= 0, l <= Int64(Int32.max), let h = o["hashes"] else {
            throw TUFError.invalid("target \(path)")
        }
        self.path = path
        length = Int(l)
        hashes = try TUFHashes.parse(h)
        custom = o["custom"]
    }

    public func verify(_ data: [UInt8]) throws {
        guard data.count == length else { throw TUFError.lengthOrHashMismatch("\(path): length") }
        try TUFHashes.verify(hashes, data, path)
    }
}

public struct TUFDelegatedRole: Sendable {
    public let name: String
    public let keys: TUFRoleKeys
    public let terminating: Bool
    public let paths: [String]?
    public let pathHashPrefixes: [String]?

    init(_ v: JSONValue) throws {
        guard let o = v.objectValue, let name = o["name"]?.stringValue, let term = o["terminating"]?.boolValue else { throw TUFError.invalid("delegated role") }
        self.name = name
        keys = try TUFRoleKeys(v)
        terminating = term
        func strings(_ k: String) throws -> [String]? {
            guard let a = o[k] else { return nil }
            guard let arr = a.arrayValue else { throw TUFError.invalid(k) }
            return try arr.map { guard let s = $0.stringValue else { throw TUFError.invalid(k) }; return s }
        }
        paths = try strings("paths")
        pathHashPrefixes = try strings("path_hash_prefixes")
        guard (paths == nil) != (pathHashPrefixes == nil) else { throw TUFError.invalid("delegation needs exactly one of paths, path_hash_prefixes") }
    }

    /// python-tuf's `DelegatedRole.is_delegated_path`.
    public func covers(_ target: String) -> Bool {
        if let paths { return paths.contains { TUFPathPattern.matches(target, $0) } }
        let digest = Hex.encode(Array(SHA256.hash(data: Array(target.utf8))))
        return pathHashPrefixes!.contains { digest.hasPrefix($0) }
    }
}

public struct TUFTargets: Sendable {
    public let common: TUFCommon
    public let targets: [String: TUFTargetFile]
    public let delegationKeys: [String: TUFKey]
    public let delegations: [TUFDelegatedRole]

    public init(_ env: TUFEnvelope) throws {
        common = try TUFCommon(env.signed, type: "targets")
        guard let t = env.signed["targets"]?.objectValue else { throw TUFError.invalid("targets") }
        var targets: [String: TUFTargetFile] = [:]
        for m in t.members { targets[m.key] = try TUFTargetFile(path: m.key, m.value) }
        self.targets = targets
        if let d = env.signed["delegations"] {
            guard let o = d.objectValue else { throw TUFError.invalid("delegations") }
            delegationKeys = try TUFRoot.keys(o["keys"])
            if o["succinct_roles"] != nil { throw TUFError.invalid("succinct_roles are not supported") }
            guard let roles = o["roles"]?.arrayValue else { throw TUFError.invalid("delegations roles") }
            delegations = try roles.map(TUFDelegatedRole.init)
            let names = delegations.map(\.name)
            guard Set(names).count == names.count else { throw TUFError.invalid("duplicate delegated role") }
            guard !names.contains(where: { ["root", "timestamp", "snapshot", "targets"].contains($0) }) else { throw TUFError.invalid("delegation to a top-level role") }
        } else {
            delegationKeys = [:]
            delegations = []
        }
    }
}

// MARK: helpers

enum TUFHashes {
    static func parse(_ v: JSONValue) throws -> [(algorithm: String, digest: [UInt8])] {
        guard let o = v.objectValue, !o.members.isEmpty else { throw TUFError.invalid("hashes") }
        return try o.members.map { m in
            guard let hex = m.value.stringValue, let d = Hex.decode(hex) else { throw TUFError.invalid("hash") }
            return (m.key, d)
        }
    }

    /// Every listed hash must match; an algorithm this client does not know fails.
    static func verify(_ hashes: [(algorithm: String, digest: [UInt8])], _ data: [UInt8], _ name: String) throws {
        for h in hashes {
            let actual: [UInt8]
            switch h.algorithm {
            case "sha256": actual = Array(SHA256.hash(data: data))
            case "sha384": actual = Array(SHA384.hash(data: data))
            case "sha512": actual = Array(SHA512.hash(data: data))
            default: throw TUFError.lengthOrHashMismatch("\(name): unsupported hash \(h.algorithm)")
            }
            guard actual == h.digest else { throw TUFError.lengthOrHashMismatch("\(name): \(h.algorithm)") }
        }
    }
}

public enum Hex {
    public static func decode(_ s: String) -> [UInt8]? {
        let b = Array(s.utf8)
        guard b.count % 2 == 0 else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case UInt8(ascii: "0") ... UInt8(ascii: "9"): return c - UInt8(ascii: "0")
            case UInt8(ascii: "a") ... UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A") ... UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
            default: return nil
            }
        }
        var out: [UInt8] = []
        out.reserveCapacity(b.count / 2)
        var k = 0
        while k < b.count {
            guard let h = nibble(b[k]), let l = nibble(b[k + 1]) else { return nil }
            out.append(h << 4 | l)
            k += 2
        }
        return out
    }

    public static func encode(_ b: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(b.count * 2)
        for x in b {
            out.append(digits[Int(x >> 4)])
            out.append(digits[Int(x & 0xF)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// `YYYY-MM-DDTHH:MM:SSZ`, exactly (python-tuf's strptime format).
public enum TUFTime {
    public static func parse(_ s: String) -> Int64? {
        let b = Array(s.utf8)
        guard b.count == 20, b[4] == UInt8(ascii: "-"), b[7] == UInt8(ascii: "-"), b[10] == UInt8(ascii: "T"),
              b[13] == UInt8(ascii: ":"), b[16] == UInt8(ascii: ":"), b[19] == UInt8(ascii: "Z") else { return nil }
        func num(_ r: Range<Int>) -> Int64? {
            var v: Int64 = 0
            for k in r {
                guard (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(b[k]) else { return nil }
                v = v * 10 + Int64(b[k] - UInt8(ascii: "0"))
            }
            return v
        }
        guard let y = num(0 ..< 4), let mo = num(5 ..< 7), let d = num(8 ..< 10), let h = num(11 ..< 13), let mi = num(14 ..< 16), let sec = num(17 ..< 19),
              y >= 1, (1 ... 12).contains(mo), h <= 23, mi <= 59, sec <= 59 else { return nil }
        let leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
        let days: [Int64] = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard d >= 1, d <= days[Int(mo - 1)] else { return nil }
        // Days from civil (Howard Hinnant's algorithm).
        let yy = mo <= 2 ? y - 1 : y
        let era = (yy >= 0 ? yy : yy - 399) / 400
        let yoe = yy - era * 400
        let mp = (mo + 9) % 12
        let doy = (153 * mp + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let epochDays = era * 146097 + doe - 719468
        return epochDays * 86400 + h * 3600 + mi * 60 + sec
    }
}

/// python-tuf's `_is_target_in_pathpattern`: the same number of `/`-separated parts, each
/// matched with fnmatch (`*`, `?`, `[seq]`, `[!seq]`; `*` does not cross `/`).
public enum TUFPathPattern {
    public static func matches(_ target: String, _ pattern: String) -> Bool {
        let t = target.split(separator: "/", omittingEmptySubsequences: false)
        let p = pattern.split(separator: "/", omittingEmptySubsequences: false)
        guard t.count == p.count else { return false }
        return zip(t, p).allSatisfy { fnmatch(Array($0.unicodeScalars), Array($1.unicodeScalars)) }
    }

    static func fnmatch(_ s: [Unicode.Scalar], _ p: [Unicode.Scalar]) -> Bool {
        // Iterative matcher with backtracking to the last `*`.
        var si = 0, pi = 0, star = -1, mark = 0
        while si < s.count {
            if pi < p.count, p[pi] == "*" {
                star = pi; mark = si; pi += 1
                continue
            }
            if pi < p.count {
                let (ok, next) = single(s[si], p, pi)
                if ok {
                    si += 1; pi = next
                    continue
                }
            }
            guard star >= 0 else { return false }
            pi = star + 1; mark += 1; si = mark
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    /// Whether `c` matches the single-character pattern at `p[i]`, and where the pattern goes on.
    static func single(_ c: Unicode.Scalar, _ p: [Unicode.Scalar], _ i: Int) -> (Bool, Int) {
        switch p[i] {
        case "?": return (true, i + 1)
        case "[":
            var j = i + 1
            var negate = false
            if j < p.count, p[j] == "!" { negate = true; j += 1 }
            var matched = false
            var first = true
            while j < p.count, p[j] != "]" || first {
                first = false
                if j + 2 < p.count, p[j + 1] == "-", p[j + 2] != "]" {
                    if p[j].value <= c.value && c.value <= p[j + 2].value { matched = true }
                    j += 3
                } else {
                    if p[j] == c { matched = true }
                    j += 1
                }
            }
            // No closing bracket: fnmatch treats "[" literally.
            guard j < p.count else { return (c == "[", i + 1) }
            return (matched != negate, j + 1)
        default:
            return (p[i] == c, i + 1)
        }
    }
}
