// JSON for TUF metadata (docs/updates.md, "The client"). TUF signs the canonical form of a
// document's "signed" value (OLPC canonical JSON, as securesystemslib writes it), so this is
// one strict parser plus that encoder, not Codable:
//   * input is UTF-8 (no BOM); invalid UTF-8, raw control characters in strings, lone
//     surrogates in \u escapes and anything after the value are refused;
//   * numbers are integers only (no fraction or exponent), within Int64; TUF has no others;
//   * an object may not repeat a key (keys compared as Unicode scalars, not as Swift strings,
//     which would equate canonically equivalent spellings);
//   * nesting is limited, and the caller bounds the input size.
// Objects keep their members in source order (a target's first hash names its file under
// consistent snapshots) and are encoded with keys sorted by code point.

public indirect enum JSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case integer(Int64)
    case string(String)
    case array([JSONValue])
    case object(JSONObject)
}

/// An object's members, in source order, without duplicate keys.
public struct JSONObject: Sendable, Equatable {
    public private(set) var members: [(key: String, value: JSONValue)]

    public init() { members = [] }

    public static func == (a: JSONObject, b: JSONObject) -> Bool {
        a.members.count == b.members.count && zip(a.members, b.members).allSatisfy { JSONText.sameKey($0.key, $1.key) && $0.value == $1.value }
    }

    public subscript(key: String) -> JSONValue? {
        members.first { JSONText.sameKey($0.key, key) }?.value
    }

    public var keys: [String] { members.map(\.key) }

    mutating func append(_ key: String, _ value: JSONValue) { members.append((key, value)) }
}

public enum JSONError: Error, Equatable {
    case invalid(String, offset: Int)
    case tooDeep
}

public enum JSONText {
    public static let maxDepth = 32

    static func sameKey(_ a: String, _ b: String) -> Bool { a.unicodeScalars.elementsEqual(b.unicodeScalars) }

    // MARK: parsing

    public static func parse(_ bytes: [UInt8]) throws -> JSONValue {
        var p = Parser(bytes: bytes)
        p.skipSpace()
        let v = try p.value(depth: 0)
        p.skipSpace()
        guard p.i == bytes.count else { throw JSONError.invalid("trailing data", offset: p.i) }
        return v
    }

    struct Parser {
        let bytes: [UInt8]
        var i = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        func fail(_ why: String) -> JSONError { .invalid(why, offset: i) }

        mutating func skipSpace() {
            while i < bytes.count, bytes[i] == 0x20 || bytes[i] == 0x09 || bytes[i] == 0x0A || bytes[i] == 0x0D { i += 1 }
        }

        mutating func literal(_ word: String, _ v: JSONValue) throws -> JSONValue {
            let w = Array(word.utf8)
            guard bytes.count - i >= w.count, bytes[i ..< i + w.count].elementsEqual(w) else { throw fail("bad literal") }
            i += w.count
            return v
        }

        mutating func value(depth: Int) throws -> JSONValue {
            guard depth < JSONText.maxDepth else { throw JSONError.tooDeep }
            guard i < bytes.count else { throw fail("unexpected end") }
            switch bytes[i] {
            case UInt8(ascii: "{"): return .object(try object(depth: depth))
            case UInt8(ascii: "["): return .array(try array(depth: depth))
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): return try literal("true", .bool(true))
            case UInt8(ascii: "f"): return try literal("false", .bool(false))
            case UInt8(ascii: "n"): return try literal("null", .null)
            case UInt8(ascii: "-"), UInt8(ascii: "0") ... UInt8(ascii: "9"): return .integer(try integer())
            default: throw fail("unexpected character")
            }
        }

        mutating func object(depth: Int) throws -> JSONObject {
            i += 1
            var out = JSONObject()
            var seen = Set<[UInt32]>()
            skipSpace()
            if i < bytes.count, bytes[i] == UInt8(ascii: "}") { i += 1; return out }
            while true {
                skipSpace()
                guard i < bytes.count, bytes[i] == UInt8(ascii: "\"") else { throw fail("expected a key") }
                let key = try string()
                guard seen.insert(key.unicodeScalars.map(\.value)).inserted else { throw fail("duplicate key") }
                skipSpace()
                guard i < bytes.count, bytes[i] == UInt8(ascii: ":") else { throw fail("expected ':'") }
                i += 1
                skipSpace()
                out.append(key, try value(depth: depth + 1))
                skipSpace()
                guard i < bytes.count else { throw fail("unexpected end") }
                if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                if bytes[i] == UInt8(ascii: "}") { i += 1; return out }
                throw fail("expected ',' or '}'")
            }
        }

        mutating func array(depth: Int) throws -> [JSONValue] {
            i += 1
            var out: [JSONValue] = []
            skipSpace()
            if i < bytes.count, bytes[i] == UInt8(ascii: "]") { i += 1; return out }
            while true {
                skipSpace()
                out.append(try value(depth: depth + 1))
                skipSpace()
                guard i < bytes.count else { throw fail("unexpected end") }
                if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                if bytes[i] == UInt8(ascii: "]") { i += 1; return out }
                throw fail("expected ',' or ']'")
            }
        }

        mutating func integer() throws -> Int64 {
            let start = i
            var negative = false
            if bytes[i] == UInt8(ascii: "-") { negative = true; i += 1 }
            guard i < bytes.count, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(bytes[i]) else { throw fail("bad number") }
            if bytes[i] == UInt8(ascii: "0"), i + 1 < bytes.count, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(bytes[i + 1]) {
                throw fail("leading zero")
            }
            // Accumulate negatively so Int64.min fits.
            var v: Int64 = 0
            while i < bytes.count, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(bytes[i]) {
                let (m, o1) = v.multipliedReportingOverflow(by: 10)
                let (s, o2) = m.subtractingReportingOverflow(Int64(bytes[i] - UInt8(ascii: "0")))
                guard !o1, !o2 else { i = start; throw fail("number out of range") }
                v = s
                i += 1
            }
            if i < bytes.count, bytes[i] == UInt8(ascii: ".") || bytes[i] == UInt8(ascii: "e") || bytes[i] == UInt8(ascii: "E") {
                throw fail("only integers are allowed")
            }
            if negative { return v }
            guard v != Int64.min else { i = start; throw fail("number out of range") }
            return -v
        }

        mutating func hex4() throws -> UInt32 {
            guard bytes.count - i >= 4 else { throw fail("short \\u escape") }
            var v: UInt32 = 0
            for _ in 0 ..< 4 {
                let c = bytes[i]
                let d: UInt8
                switch c {
                case UInt8(ascii: "0") ... UInt8(ascii: "9"): d = c - UInt8(ascii: "0")
                case UInt8(ascii: "a") ... UInt8(ascii: "f"): d = c - UInt8(ascii: "a") + 10
                case UInt8(ascii: "A") ... UInt8(ascii: "F"): d = c - UInt8(ascii: "A") + 10
                default: throw fail("bad \\u escape")
                }
                v = v << 4 | UInt32(d)
                i += 1
            }
            return v
        }

        mutating func string() throws -> String {
            i += 1
            var scalars = String.UnicodeScalarView()
            while true {
                guard i < bytes.count else { throw fail("unterminated string") }
                let c = bytes[i]
                if c == UInt8(ascii: "\"") { i += 1; return String(scalars) }
                if c < 0x20 { throw fail("control character in string") }
                if c == UInt8(ascii: "\\") {
                    i += 1
                    guard i < bytes.count else { throw fail("unterminated escape") }
                    let e = bytes[i]
                    i += 1
                    switch e {
                    case UInt8(ascii: "\""): scalars.append("\"")
                    case UInt8(ascii: "\\"): scalars.append("\\")
                    case UInt8(ascii: "/"): scalars.append("/")
                    case UInt8(ascii: "b"): scalars.append("\u{08}")
                    case UInt8(ascii: "f"): scalars.append("\u{0C}")
                    case UInt8(ascii: "n"): scalars.append("\n")
                    case UInt8(ascii: "r"): scalars.append("\r")
                    case UInt8(ascii: "t"): scalars.append("\t")
                    case UInt8(ascii: "u"):
                        var u = try hex4()
                        if (0xD800 ... 0xDBFF).contains(u) {
                            guard bytes.count - i >= 6, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") else { throw fail("lone surrogate") }
                            i += 2
                            let low = try hex4()
                            guard (0xDC00 ... 0xDFFF).contains(low) else { throw fail("lone surrogate") }
                            u = 0x10000 + ((u - 0xD800) << 10) + (low - 0xDC00)
                        } else if (0xDC00 ... 0xDFFF).contains(u) {
                            throw fail("lone surrogate")
                        }
                        guard let s = Unicode.Scalar(u) else { throw fail("bad scalar") }
                        scalars.append(s)
                    default: throw fail("bad escape")
                    }
                    continue
                }
                scalars.append(try utf8Scalar())
            }
        }

        /// One UTF-8 encoded scalar (shortest form, no surrogates, at most U+10FFFF).
        mutating func utf8Scalar() throws -> Unicode.Scalar {
            let b0 = bytes[i]
            let n: Int, min: UInt32
            var v: UInt32
            switch b0 {
            case 0x00 ... 0x7F: i += 1; return Unicode.Scalar(b0)
            case 0xC2 ... 0xDF: n = 1; v = UInt32(b0 & 0x1F); min = 0x80
            case 0xE0 ... 0xEF: n = 2; v = UInt32(b0 & 0x0F); min = 0x800
            case 0xF0 ... 0xF4: n = 3; v = UInt32(b0 & 0x07); min = 0x10000
            default: throw fail("invalid UTF-8")
            }
            guard bytes.count - i > n else { throw fail("invalid UTF-8") }
            for k in 1 ... n {
                let b = bytes[i + k]
                guard b & 0xC0 == 0x80 else { throw fail("invalid UTF-8") }
                v = v << 6 | UInt32(b & 0x3F)
            }
            guard v >= min, let s = Unicode.Scalar(v) else { throw fail("invalid UTF-8") }
            i += n + 1
            return s
        }
    }

    // MARK: canonical form

    /// securesystemslib's `encode_canonical`, as UTF-8: no whitespace, keys sorted by code
    /// point, strings with only `\` and `"` escaped.
    public static func canonical(_ v: JSONValue) -> [UInt8] {
        var out: [UInt8] = []
        write(v, &out)
        return out
    }

    static func write(_ v: JSONValue, _ out: inout [UInt8]) {
        switch v {
        case .null: out += Array("null".utf8)
        case .bool(let b): out += Array((b ? "true" : "false").utf8)
        case .integer(let n): out += Array(String(n).utf8)
        case .string(let s): writeString(s, &out)
        case .array(let a):
            out.append(UInt8(ascii: "["))
            for (k, e) in a.enumerated() {
                if k > 0 { out.append(UInt8(ascii: ",")) }
                write(e, &out)
            }
            out.append(UInt8(ascii: "]"))
        case .object(let o):
            out.append(UInt8(ascii: "{"))
            let sorted = o.members.sorted { $0.key.unicodeScalars.lexicographicallyPrecedes($1.key.unicodeScalars) { $0.value < $1.value } }
            for (k, m) in sorted.enumerated() {
                if k > 0 { out.append(UInt8(ascii: ",")) }
                writeString(m.key, &out)
                out.append(UInt8(ascii: ":"))
                write(m.value, &out)
            }
            out.append(UInt8(ascii: "}"))
        }
    }

    static func writeString(_ s: String, _ out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        for b in s.utf8 {
            if b == UInt8(ascii: "\\") || b == UInt8(ascii: "\"") { out.append(UInt8(ascii: "\\")) }
            out.append(b)
        }
        out.append(UInt8(ascii: "\""))
    }
}

// MARK: typed access

extension JSONValue {
    public var objectValue: JSONObject? { if case .object(let o) = self { return o }; return nil }
    public var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    public var integerValue: Int64? { if case .integer(let n) = self { return n }; return nil }
    public var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var arrayValue: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
}
