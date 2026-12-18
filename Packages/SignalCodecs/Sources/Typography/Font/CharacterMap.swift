// cmap: code point → nominal glyph.
//
//   cmap        := version:u16{0} numTables:u16 encodingRecord{numTables}
//   encodingRecord := platformID:u16 encodingID:u16 offset:Offset32
//   format 4    := 4 length:u16 language:u16 segCountX2:u16 … endCode[n] 0 startCode[n]
//                  idDelta[n] idRangeOffset[n] glyphIdArray[]
//   format 12   := 12 0:u16 length:u32 language:u32 numGroups:u32
//                  (startCharCode:u32 endCharCode:u32 startGlyphID:u32){numGroups}
//   format 13   := as format 12, but every code point of a group maps to its one glyphID
//                  (many-to-one, as in Apple's LastResort font)
//   format 14   := 14 length:u32 numVarSelectorRecords:u32 (varSelector:u24 default:Offset32
//                  nonDefault:Offset32){n}
//
// The selected subtable is compiled into sorted ranges (binary search) plus a dictionary
// for format 4 segments that go through glyphIdArray. A symbol (3,0) subtable is preferred,
// as in HarfBuzz; a code point it lacks is retried at U+F000+c (≤ U+00FF), or through
// HarfBuzz's Arabic PUA maps for Windows 3.1 Arabic font pages.

import CodecCore

struct CharacterMap: Sendable {
    struct Range: Sendable {
        let start: UInt32
        let end: UInt32
        /// format 4: (c + delta) mod 65536; format 12: startGlyph + (c - start); format 13:
        /// the glyph `delta` for the whole range.
        let delta: Int
        let modular: Bool
        var constant = false
    }

    private(set) var ranges: [Range] = []
    private(set) var explicit: [UInt32: UInt16] = [:]
    /// Variation sequences: selector → (base → glyph). A base listed as "default" maps to its
    /// nominal glyph (stored as nil).
    private(set) var variations: [UInt32: [UInt32: UInt16?]] = [:]

    /// How a symbol subtable retries a missing code point.
    enum SymbolRemap: Sendable { case none, privateUse, simplifiedArabic, traditionalArabic }
    private(set) var symbolRemap = SymbolRemap.none

    static let maxGroups = 1 << 16

    /// `fontPage`: OS/2 fsSelection & 0xFF00 for a version 0 OS/2 table, else 0.
    init(_ t: FontData, fontPage: UInt16 = 0) throws(ParseFailure) {
        let count = Int(try t.u16(2, "cmap.numTables"))
        var best: (rank: Int, table: FontData)?
        var variationTable: FontData?
        for i in 0..<count {
            let r = 4 + 8 * i
            let platform = try t.u16(r, "cmap.platformID")
            let encoding = try t.u16(r + 2, "cmap.encodingID")
            guard let sub = try t.offset32(r + 4, "cmap.offset") else { continue }
            let format = try sub.u16(0, "cmap.format")
            if format == 14 {
                variationTable = sub
                continue
            }
            let rank: Int
            switch (platform, encoding, format) {
            case (3, 10, 12), (0, 4, 12), (0, 6, 12), (3, 10, 13), (0, 4, 13), (0, 6, 13): rank = 3
            case (3, 1, 4), (0, 3, 4), (0, _, 4): rank = 2
            case (3, 0, 4): rank = 4  // symbol fonts first (HarfBuzz #1918)
            default: continue
            }
            if rank > (best?.rank ?? 0) { best = (rank, sub) }
        }
        guard let table = best?.table else { throw t.fail(0, "cmap", .invalid("no Unicode subtable in format 4, 12 or 13")) }
        if best?.rank == 4 {
            switch fontPage {
            case 0: symbolRemap = .privateUse
            case 0xB200: symbolRemap = .simplifiedArabic
            case 0xB300: symbolRemap = .traditionalArabic
            default: symbolRemap = .none
            }
        }
        switch try table.u16(0, "cmap.format") {
        case 4: try parseFormat4(table)
        case 13: try parseFormat12(table, manyToOne: true)
        default: try parseFormat12(table)
        }
        if let v = variationTable { try parseFormat14(v) }
    }

    private mutating func parseFormat4(_ t: FontData) throws(ParseFailure) {
        let segCount = Int(try t.u16(6, "cmap4.segCountX2")) / 2
        let ends = try t.u16Array(14, count: segCount, "cmap4.endCode")
        let startsAt = 16 + 2 * segCount
        let starts = try t.u16Array(startsAt, count: segCount, "cmap4.startCode")
        let deltas = try t.u16Array(startsAt + 2 * segCount, count: segCount, "cmap4.idDelta")
        let rangeOffsetsAt = startsAt + 4 * segCount
        let rangeOffsets = try t.u16Array(rangeOffsetsAt, count: segCount, "cmap4.idRangeOffset")
        for i in 0..<segCount {
            let start = UInt32(starts[i]), end = UInt32(ends[i])
            guard start <= end, !(start == 0xFFFF && end == 0xFFFF) else { continue }
            if rangeOffsets[i] == 0 {
                ranges.append(Range(start: start, end: end, delta: Int(deltas[i]), modular: true))
            } else {
                // &idRangeOffset[i] + idRangeOffset[i] + 2 * (c - startCode[i])
                for c in start...end {
                    let at = rangeOffsetsAt + 2 * i + Int(rangeOffsets[i]) + 2 * Int(c - start)
                    let g = try t.u16(at, "cmap4.glyphIdArray")
                    if g != 0 { explicit[c] = UInt16(truncatingIfNeeded: Int(g) + Int(deltas[i])) }
                }
            }
        }
        ranges.sort { $0.start < $1.start }
    }

    private mutating func parseFormat12(_ t: FontData, manyToOne: Bool = false) throws(ParseFailure) {
        let groups = Int(try t.u32(12, "cmap12.numGroups"))
        guard groups <= Self.maxGroups else { throw t.fail(12, "cmap12.numGroups", .limitExceeded("\(groups) groups")) }
        var c = try t.cursor(at: 16, "cmap12.groups")
        for _ in 0..<groups {
            let start = try c.u32be("cmap12.startCharCode")
            let end = try c.u32be("cmap12.endCharCode")
            let glyph = try c.u32be("cmap12.startGlyphID")
            guard start <= end, end <= 0x10FFFF else { continue }
            if manyToOne {
                ranges.append(Range(start: start, end: end, delta: Int(glyph), modular: false, constant: true))
            } else {
                ranges.append(Range(start: start, end: end, delta: Int(glyph) - Int(start), modular: false))
            }
        }
        ranges.sort { $0.start < $1.start }
    }

    private mutating func parseFormat14(_ t: FontData) throws(ParseFailure) {
        let count = Int(try t.u32(6, "cmap14.numVarSelectorRecords"))
        guard count <= 256 else { throw t.fail(6, "cmap14.numVarSelectorRecords", .limitExceeded("\(count)")) }
        for i in 0..<count {
            let r = 10 + 11 * i
            var c = try t.cursor(at: r, "cmap14.record")
            let selector = try c.u24be("cmap14.varSelector")
            let defaultOffset = Int(try c.u32be("cmap14.defaultUVSOffset"))
            let nonDefaultOffset = Int(try c.u32be("cmap14.nonDefaultUVSOffset"))
            var map: [UInt32: UInt16?] = [:]
            if defaultOffset != 0 {
                let d = try t.sub(defaultOffset, "cmap14.defaultUVS")
                let n = Int(try d.u32(0, "cmap14.numUnicodeValueRanges"))
                guard n <= Self.maxGroups else { throw d.fail(0, "cmap14.numUnicodeValueRanges", .limitExceeded("\(n)")) }
                var dc = try d.cursor(at: 4, "cmap14.ranges")
                for _ in 0..<n {
                    let start = try dc.u24be("cmap14.startUnicodeValue")
                    let extra = UInt32(try dc.u8("cmap14.additionalCount"))
                    for u in start...(start + extra) { map[u] = .some(nil) }
                }
            }
            if nonDefaultOffset != 0 {
                let d = try t.sub(nonDefaultOffset, "cmap14.nonDefaultUVS")
                let n = Int(try d.u32(0, "cmap14.numUVSMappings"))
                guard n <= Self.maxGroups else { throw d.fail(0, "cmap14.numUVSMappings", .limitExceeded("\(n)")) }
                var dc = try d.cursor(at: 4, "cmap14.mappings")
                for _ in 0..<n {
                    let u = try dc.u24be("cmap14.unicodeValue")
                    map[u] = .some(try dc.u16be("cmap14.glyphID"))
                }
            }
            variations[selector] = map
        }
    }

    func glyph(_ c: UInt32) -> UInt16 {
        let g = lookup(c)
        guard g == 0 else { return g }
        switch symbolRemap {
        case .none: return 0
        case .privateUse: return c <= 0xFF ? lookup(0xF000 + c) : 0
        case .simplifiedArabic: return ArabicFallbackTables.simplifiedPUA[c].map(lookup) ?? 0
        case .traditionalArabic: return ArabicFallbackTables.traditionalPUA[c].map(lookup) ?? 0
        }
    }

    private func lookup(_ c: UInt32) -> UInt16 {
        if let g = explicit[c] { return g }
        var lo = 0, hi = ranges.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let r = ranges[mid]
            if c < r.start {
                hi = mid - 1
            } else if c > r.end {
                lo = mid + 1
            } else {
                let g = r.constant ? r.delta : Int(c) + r.delta
                if r.modular { return UInt16(truncatingIfNeeded: g) }
                return g > 0 && g <= 0xFFFF ? UInt16(g) : 0
            }
        }
        return 0
    }

    func variant(_ c: UInt32, selector: UInt32) -> UInt16? {
        guard let map = variations[selector], let entry = map[c] else { return nil }
        return entry ?? glyph(c)
    }
}
