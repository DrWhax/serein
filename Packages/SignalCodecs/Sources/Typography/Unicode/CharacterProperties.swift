// Per-code-point Unicode properties from the generated table (UnicodeProperties.swift).
//
// Layout of the packed value (see Tools/gen-unicode-properties.py):
//   bidi 5 | line break 6 | script 8 | grapheme break 4 | InCB 2 | EAW 3 | joining 3 |
//   InSC 6 | InPC 4 | Extended_Pictographic 1

public struct CharacterProperties: Sendable, Equatable {
    let raw: UInt64

    @inline(__always) private func field(_ shift: UInt64, _ bits: UInt64) -> UInt8 {
        UInt8(truncatingIfNeeded: (raw >> shift) & ((1 << bits) - 1))
    }

    public var bidiClass: BidiClass { BidiClass(rawValue: field(0, 5)) ?? .l }
    public var lineBreak: LineBreakClass { LineBreakClass(rawValue: field(5, 6)) ?? .xx }
    public var script: Script { Script(rawValue: field(11, 8)) ?? .zzzz }
    public var graphemeBreak: GraphemeBreak { GraphemeBreak(rawValue: field(19, 4)) ?? .other }
    public var indicConjunctBreak: IndicConjunctBreak { IndicConjunctBreak(rawValue: field(23, 2)) ?? .none }
    public var eastAsianWidth: EastAsianWidth { EastAsianWidth(rawValue: field(25, 3)) ?? .n }
    public var joiningType: JoiningType { JoiningType(rawValue: field(28, 3)) ?? .u }
    public var indicSyllabicCategory: IndicSyllabicCategory { IndicSyllabicCategory(rawValue: field(31, 6)) ?? .other }
    public var indicPositionalCategory: IndicPositionalCategory { IndicPositionalCategory(rawValue: field(37, 4)) ?? .na }
    public var isExtendedPictographic: Bool { field(41, 1) != 0 }
}

extension UnicodeData {
    struct Tables: Sendable {
        let stage1: [UInt16]
        let stage2: [UInt16]
        let palette: [UInt64]
    }

    /// The decoded table (about 108 KB), built on first use.
    static let tables: Tables = {
        let bytes = base64Decode(packed)
        func u16(_ i: Int) -> UInt16 { UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8 }
        var stage1 = [UInt16](repeating: 0, count: stage1Count)
        var stage2 = [UInt16](repeating: 0, count: stage2Count)
        var palette = [UInt64](repeating: 0, count: paletteCount)
        guard bytes.count == stage1Count * 2 + stage2Count * 2 + paletteCount * 8 else {
            preconditionFailure("UnicodeProperties: table size mismatch")
        }
        for i in 0..<stage1Count { stage1[i] = u16(2 * i) }
        let base2 = stage1Count * 2
        for i in 0..<stage2Count { stage2[i] = u16(base2 + 2 * i) }
        let base3 = base2 + stage2Count * 2
        for i in 0..<paletteCount {
            var v: UInt64 = 0
            for b in 0..<8 { v |= UInt64(bytes[base3 + 8 * i + b]) << (8 * UInt64(b)) }
            palette[i] = v
        }
        return Tables(stage1: stage1, stage2: stage2, palette: palette)
    }()

    static func base64Decode(_ text: String) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(text.utf8.count * 3 / 4)
        var acc: UInt32 = 0, bits = 0
        for c in text.utf8 {
            let v: UInt8
            switch c {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): v = c - UInt8(ascii: "A")
            case UInt8(ascii: "a")...UInt8(ascii: "z"): v = c - UInt8(ascii: "a") + 26
            case UInt8(ascii: "0")...UInt8(ascii: "9"): v = c - UInt8(ascii: "0") + 52
            case UInt8(ascii: "+"): v = 62
            case UInt8(ascii: "/"): v = 63
            default: continue  // newlines, padding
            }
            acc = acc << 6 | UInt32(v)
            bits += 6
            if bits >= 8 {
                bits -= 8
                out.append(UInt8(truncatingIfNeeded: acc >> UInt32(bits)))
            }
        }
        return out
    }
}

extension CharacterProperties {
    /// Properties of a code point (unassigned and out-of-range values get the defaults).
    public init(_ codePoint: UInt32) {
        let t = UnicodeData.tables
        guard codePoint < 0x110000 else {
            raw = t.palette[Int(t.stage2[Int(t.stage1[0x10FFFF >> UnicodeData.blockShift]) << UnicodeData.blockShift])]
            return
        }
        let block = Int(t.stage1[Int(codePoint >> UInt32(UnicodeData.blockShift))])
        let i = block << UnicodeData.blockShift | Int(codePoint & ((1 << UInt32(UnicodeData.blockShift)) - 1))
        raw = t.palette[Int(t.stage2[i])]
    }

    public init(_ scalar: Unicode.Scalar) { self.init(scalar.value) }
}

extension Unicode.Scalar {
    /// Script_Extensions: the scripts a character is used with (its Script when not listed).
    public var scriptExtensions: [Script] {
        let r = UnicodeData.scriptExtensionRanges
        var lo = 0, hi = r.count / 3
        while lo < hi {
            let mid = (lo + hi) / 2
            if r[3 * mid + 1] < value { lo = mid + 1 } else { hi = mid }
        }
        if lo < r.count / 3, r[3 * lo] <= value, value <= r[3 * lo + 1] {
            return UnicodeData.scriptExtensionSets[Int(r[3 * lo + 2])].compactMap { Script(rawValue: $0) }
        }
        return [CharacterProperties(value).script]
    }

    /// Bidi_Paired_Bracket and whether this is the opening bracket, if it is one.
    public var pairedBracket: (pair: UInt32, isOpening: Bool)? {
        let t = UnicodeData.brackets
        var lo = 0, hi = t.count / 3
        while lo < hi {
            let mid = (lo + hi) / 2
            if t[3 * mid] < value { lo = mid + 1 } else { hi = mid }
        }
        guard lo < t.count / 3, t[3 * lo] == value else { return nil }
        return (t[3 * lo + 1], t[3 * lo + 2] == 0)
    }

    /// Bidi_Mirroring_Glyph, if any.
    public var mirrored: UInt32? {
        let t = UnicodeData.mirrors
        var lo = 0, hi = t.count / 2
        while lo < hi {
            let mid = (lo + hi) / 2
            if t[2 * mid] < value { lo = mid + 1 } else { hi = mid }
        }
        return lo < t.count / 2 && t[2 * lo] == value ? t[2 * lo + 1] : nil
    }
}
