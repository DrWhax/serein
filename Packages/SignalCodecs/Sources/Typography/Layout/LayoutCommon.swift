// OpenType Layout common table formats: Coverage, ClassDef, GDEF.
//
//   Coverage format 1 := 1 glyphCount:u16 glyphArray:u16{glyphCount}
//   Coverage format 2 := 2 rangeCount:u16 (startGlyphID:u16 endGlyphID:u16 startCoverageIndex:u16){n}
//   ClassDef format 1 := 1 startGlyphID:u16 glyphCount:u16 classValueArray:u16{glyphCount}
//   ClassDef format 2 := 2 classRangeCount:u16 (startGlyphID:u16 endGlyphID:u16 class:u16){n}
//   GDEF := majorVersion:u16{1} minorVersion:u16 glyphClassDef:Offset16 attachList:Offset16
//           ligCaretList:Offset16 markAttachClassDef:Offset16 [markGlyphSetsDef:Offset16 (≥1.2)]

import CodecCore

/// hb_set_digest_t: three 64-bit masks over different bits of the glyph id. A glyph whose
/// bits are missing from any mask is certainly not in the set; most glyphs a lookup does not
/// cover are ruled out without searching its subtables.
struct GlyphDigest: Sendable, Equatable {
    private var masks: (UInt64, UInt64, UInt64) = (0, 0, 0)
    static let shifts: (UInt16, UInt16, UInt16) = (4, 0, 9)

    static let all: GlyphDigest = {
        var d = GlyphDigest()
        d.masks = (.max, .max, .max)
        return d
    }()

    static func == (a: GlyphDigest, b: GlyphDigest) -> Bool { a.masks == b.masks }

    mutating func insert(_ g: UInt16) {
        masks.0 |= 1 << UInt64((g >> Self.shifts.0) & 63)
        masks.1 |= 1 << UInt64((g >> Self.shifts.1) & 63)
        masks.2 |= 1 << UInt64((g >> Self.shifts.2) & 63)
    }

    mutating func insert(_ lo: UInt16, through hi: UInt16) {
        func bits(_ shift: UInt16) -> UInt64 {
            let a = lo >> shift, b = hi >> shift
            if b - a >= 63 { return .max }
            var m: UInt64 = 0
            for k in a...b { m |= 1 << UInt64(k & 63) }
            return m
        }
        masks.0 |= bits(Self.shifts.0)
        masks.1 |= bits(Self.shifts.1)
        masks.2 |= bits(Self.shifts.2)
    }

    mutating func formUnion(_ o: GlyphDigest) {
        masks.0 |= o.masks.0
        masks.1 |= o.masks.1
        masks.2 |= o.masks.2
    }

    /// Whether some glyph may be in both (hb_set_digest_t::may_intersect).
    @inline(__always) func mayIntersect(_ o: GlyphDigest) -> Bool {
        masks.0 & o.masks.0 != 0 && masks.1 & o.masks.1 != 0 && masks.2 & o.masks.2 != 0
    }

    @inline(__always) func mayHave(_ g: UInt16) -> Bool {
        masks.0 & (1 << UInt64((g >> Self.shifts.0) & 63)) != 0
            && masks.1 & (1 << UInt64((g >> Self.shifts.1) & 63)) != 0
            && masks.2 & (1 << UInt64((g >> Self.shifts.2) & 63)) != 0
    }
}

/// Covered glyphs as sorted runs of consecutive glyph ids with consecutive coverage indices,
/// found by binary search (the first index wins for a glyph listed twice). A class, so the
/// shaper's subtable walk copies one reference rather than three arrays.
final class Coverage: Sendable {
    private let starts: [UInt16]
    private let ends: [UInt16]
    private let indices: [Int32]
    let digest: GlyphDigest

    convenience init() { self.init([:]) }

    convenience init(_ t: FontData) throws(ParseFailure) {
        var map: [UInt16: Int] = [:]
        switch try t.u16(0, "Coverage.format") {
        case 1:
            let n = Int(try t.u16(2, "Coverage.glyphCount"))
            let glyphs = try t.u16Array(4, count: n, "Coverage.glyphArray")
            map.reserveCapacity(n)
            for (i, g) in glyphs.enumerated() where map[g] == nil { map[g] = i }
        case 2:
            let n = Int(try t.u16(2, "Coverage.rangeCount"))
            var c = try t.cursor(at: 4, "Coverage.ranges")
            for _ in 0..<n {
                let start = try c.u16be("RangeRecord.startGlyphID")
                let end = try c.u16be("RangeRecord.endGlyphID")
                let index = Int(try c.u16be("RangeRecord.startCoverageIndex"))
                guard start <= end else { continue }
                for g in start...end where map[g] == nil { map[g] = index + Int(g - start) }
            }
        case let f:
            throw t.fail(0, "Coverage.format", .invalid("\(f)"))
        }
        self.init(map)
    }

    /// A format 1 coverage of `glyphs` (the first index wins for a repeated glyph).
    convenience init(glyphs: [UInt16]) {
        var map: [UInt16: Int] = [:]
        for (i, g) in glyphs.enumerated() where map[g] == nil { map[g] = i }
        self.init(map)
    }

    private init(_ map: [UInt16: Int]) {
        var starts: [UInt16] = [], ends: [UInt16] = [], indices: [Int32] = []
        for g in map.keys.sorted() {
            let i = map[g] ?? 0
            if let last = ends.last, last &+ 1 == g, Int(indices[indices.count - 1]) + Int(g - starts[starts.count - 1]) == i {
                ends[ends.count - 1] = g
            } else {
                starts.append(g)
                ends.append(g)
                indices.append(Int32(i))
            }
        }
        var digest = GlyphDigest()
        for k in starts.indices { digest.insert(starts[k], through: ends[k]) }
        self.starts = starts
        self.ends = ends
        self.indices = indices
        self.digest = digest
    }

    func index(_ glyph: UInt16) -> Int? {
        guard digest.mayHave(glyph) else { return nil }
        var lo = 0, hi = starts.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if glyph < starts[mid] {
                hi = mid - 1
            } else if glyph > ends[mid] {
                lo = mid + 1
            } else {
                return Int(indices[mid]) + Int(glyph - starts[mid])
            }
        }
        return nil
    }

    func contains(_ glyph: UInt16) -> Bool { index(glyph) != nil }
}

struct ClassDef: Sendable {
    /// Sorted, disjoint runs of glyphs with one non-zero class each (binary search; class 0
    /// for any glyph outside them).
    private var starts: [UInt16] = []
    private var ends: [UInt16] = []
    private var classes: [UInt16] = []

    init() {}

    init(_ t: FontData) throws(ParseFailure) {
        var runs: [(start: UInt16, end: UInt16, cls: UInt16)] = []
        switch try t.u16(0, "ClassDef.format") {
        case 1:
            let start = Int(try t.u16(2, "ClassDef.startGlyphID"))
            let n = Int(try t.u16(4, "ClassDef.glyphCount"))
            let values = try t.u16Array(6, count: n, "ClassDef.classValueArray")
            for (i, c) in values.enumerated() where c != 0 && start + i <= 0xFFFF {
                let g = UInt16(start + i)
                if let last = runs.last, last.cls == c, last.end &+ 1 == g, last.end != 0xFFFF {
                    runs[runs.count - 1].end = g
                } else {
                    runs.append((g, g, c))
                }
            }
        case 2:
            let n = Int(try t.u16(2, "ClassDef.classRangeCount"))
            var c = try t.cursor(at: 4, "ClassDef.ranges")
            for _ in 0..<n {
                let start = try c.u16be("ClassRangeRecord.startGlyphID")
                let end = try c.u16be("ClassRangeRecord.endGlyphID")
                let cls = try c.u16be("ClassRangeRecord.class")
                guard start <= end, cls != 0 else { continue }
                runs.append((start, end, cls))
            }
        case let f:
            throw t.fail(0, "ClassDef.format", .invalid("\(f)"))
        }
        // Overlapping ranges: a later range overrode an earlier one's glyphs (the dictionary
        // this replaces); keep that by clipping earlier runs.
        runs = Self.resolveOverlaps(runs)
        starts = runs.map(\.start)
        ends = runs.map(\.end)
        classes = runs.map(\.cls)
    }

    /// Disjoint sorted runs where, for each glyph, the last run listing it wins.
    private static func resolveOverlaps(_ runs: [(start: UInt16, end: UInt16, cls: UInt16)]) -> [(start: UInt16, end: UInt16, cls: UInt16)] {
        let sorted = runs.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
        var disjoint = true
        for i in sorted.indices.dropFirst() where sorted[i].element.start <= sorted[i - 1].element.end { disjoint = false }
        if disjoint { return sorted.map(\.element) }
        // Rare: paint glyph by glyph in listing order.
        var map: [UInt16: UInt16] = [:]
        for r in runs { for g in r.start...r.end { map[g] = r.cls } }
        var out: [(start: UInt16, end: UInt16, cls: UInt16)] = []
        for g in map.keys.sorted() {
            let c = map[g]!
            if let last = out.last, last.cls == c, last.end &+ 1 == g, last.end != 0xFFFF { out[out.count - 1].end = g } else { out.append((g, g, c)) }
        }
        return out
    }

    func callAsFunction(_ glyph: UInt16) -> UInt16 {
        var lo = 0, hi = starts.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if glyph < starts[mid] { hi = mid - 1 } else if glyph > ends[mid] { lo = mid + 1 } else { return classes[mid] }
        }
        return 0
    }
}

/// GDEF glyph classes.
public struct GlyphDefinitions: Sendable {
    public enum GlyphClass: UInt16, Sendable {
        case unclassified = 0, base = 1, ligature = 2, mark = 3, component = 4
    }

    let glyphClasses: ClassDef
    let markAttachClasses: ClassDef
    let markGlyphSets: [Coverage]
    let hasGlyphClasses: Bool
    /// GDEF 1.3's item variation store (GPOS deltas); a malformed one is ignored.
    let variationStore: ItemVariationStore?

    init() {
        glyphClasses = ClassDef()
        markAttachClasses = ClassDef()
        markGlyphSets = []
        variationStore = nil
        hasGlyphClasses = false
    }

    init(_ t: FontData) throws(ParseFailure) {
        let minor = try t.u16(2, "GDEF.minorVersion")
        variationStore = minor >= 3 ? (try? t.offset32(14, "GDEF.itemVarStoreOffset")).flatMap { $0 }.flatMap { try? ItemVariationStore($0) } : nil
        let classes = try t.offset16(4, "GDEF.glyphClassDef")
        glyphClasses = try classes.map { (d) throws(ParseFailure) in try ClassDef(d) } ?? ClassDef()
        hasGlyphClasses = classes != nil
        markAttachClasses = try t.offset16(10, "GDEF.markAttachClassDef").map { (d) throws(ParseFailure) in try ClassDef(d) } ?? ClassDef()
        var sets: [Coverage] = []
        if minor >= 2, let s = try t.offset16(12, "GDEF.markGlyphSetsDef") {
            let n = Int(try s.u16(2, "MarkGlyphSets.markGlyphSetCount"))
            for i in 0..<n {
                if let cov = try s.offset32(4 + 4 * i, "MarkGlyphSets.coverageOffset") {
                    sets.append(try Coverage(cov))
                } else {
                    sets.append(Coverage())
                }
            }
        }
        markGlyphSets = sets
    }

    public func glyphClass(_ glyph: UInt16) -> GlyphClass { GlyphClass(rawValue: glyphClasses(glyph)) ?? .unclassified }
    func markAttachClass(_ glyph: UInt16) -> UInt16 { markAttachClasses(glyph) }
    func inMarkSet(_ set: Int, _ glyph: UInt16) -> Bool {
        set >= 0 && set < markGlyphSets.count && markGlyphSets[set].contains(glyph)
    }
}
