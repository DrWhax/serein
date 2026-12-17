// Bounded random access into an OpenType font.
//
// OpenType is offset-addressed: every table and subtable is located by an offset relative to
// the start of its parent. `FontData` is a window (a `ByteSlice`) with reads at offsets relative
// to the window's start; every read is range-checked by CodecCore's cursor, and a sub-window
// can never extend past its parent. Fonts are parsed once, eagerly, into Swift structures, so
// shaping and rasterising never touch font bytes.

public import CodecCore

struct FontData: Sendable {
    let slice: ByteSlice

    init(_ slice: ByteSlice) { self.slice = slice }

    var count: Int { slice.count }

    func cursor(at offset: Int, _ rule: String) throws(ParseFailure) -> ByteCursor {
        var c = slice.cursor()
        try c.skip(offset, rule)
        return c
    }

    func u8(_ offset: Int, _ rule: String) throws(ParseFailure) -> UInt8 {
        var c = try cursor(at: offset, rule)
        return try c.u8(rule)
    }

    func u16(_ offset: Int, _ rule: String) throws(ParseFailure) -> UInt16 {
        var c = try cursor(at: offset, rule)
        return try c.u16be(rule)
    }

    func i16(_ offset: Int, _ rule: String) throws(ParseFailure) -> Int16 {
        Int16(bitPattern: try u16(offset, rule))
    }

    func u32(_ offset: Int, _ rule: String) throws(ParseFailure) -> UInt32 {
        var c = try cursor(at: offset, rule)
        return try c.u32be(rule)
    }

    /// An `Offset16` field at `offset`, resolved against this window. A zero offset is "absent".
    func offset16(_ offset: Int, _ rule: String) throws(ParseFailure) -> FontData? {
        let o = Int(try u16(offset, rule))
        return o == 0 ? nil : try sub(o, rule)
    }

    func offset32(_ offset: Int, _ rule: String) throws(ParseFailure) -> FontData? {
        let o = Int(try u32(offset, rule))
        return o == 0 ? nil : try sub(o, rule)
    }

    /// The window from `offset` to the end of this one.
    func sub(_ offset: Int, _ rule: String) throws(ParseFailure) -> FontData {
        var c = try cursor(at: offset, rule)
        return FontData(c.rest())
    }

    /// The window [offset, offset + length).
    func sub(_ offset: Int, length: Int, _ rule: String) throws(ParseFailure) -> FontData {
        var c = try cursor(at: offset, rule)
        return FontData(try c.bytes(length, rule))
    }

    /// `count` big-endian u16 values starting at `offset`.
    func u16Array(_ offset: Int, count: Int, _ rule: String) throws(ParseFailure) -> [UInt16] {
        var c = try cursor(at: offset, rule)
        guard count >= 0, count <= c.remaining / 2 else {
            throw c.fail(rule, .unexpectedEnd(needed: max(count, 0) * 2, available: c.remaining))
        }
        var out: [UInt16] = []
        out.reserveCapacity(count)
        for _ in 0..<count { out.append(try c.u16be(rule)) }
        return out
    }

    func tag(_ offset: Int, _ rule: String) throws(ParseFailure) -> FontTag { FontTag(try u32(offset, rule)) }

    func fail(_ offset: Int, _ rule: String, _ reason: ParseFailure.Reason) -> ParseFailure {
        ParseFailure(offset: slice.lowerBound + offset, rule: rule, reason: reason)
    }
}

/// A four-byte OpenType tag ('GSUB', 'latn', 'liga').
public struct FontTag: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let value: UInt32

    public init(_ value: UInt32) { self.value = value }

    /// A tag from up to four ASCII characters, space-padded as the specification requires.
    public init(_ string: String) {
        var v: UInt32 = 0
        var n = 0
        for b in string.utf8.prefix(4) {
            v = v << 8 | UInt32(b)
            n += 1
        }
        while n < 4 {
            v = v << 8 | 0x20
            n += 1
        }
        value = v
    }

    public var description: String {
        var s = ""
        for shift in [24, 16, 8, 0] {
            let b = UInt8(truncatingIfNeeded: value >> UInt32(shift))
            s.unicodeScalars.append(Unicode.Scalar(b))
        }
        return s
    }

    public static func < (a: FontTag, b: FontTag) -> Bool { a.value < b.value }
}
