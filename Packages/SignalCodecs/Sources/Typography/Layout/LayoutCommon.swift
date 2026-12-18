// OpenType Layout common table formats: Coverage, ClassDef, GDEF.
//
//   Coverage format 1 := 1 glyphCount:u16 glyphArray:u16{glyphCount}
//   Coverage format 2 := 2 rangeCount:u16 (startGlyphID:u16 endGlyphID:u16 startCoverageIndex:u16){n}
//   ClassDef format 1 := 1 startGlyphID:u16 glyphCount:u16 classValueArray:u16{glyphCount}
//   ClassDef format 2 := 2 classRangeCount:u16 (startGlyphID:u16 endGlyphID:u16 class:u16){n}
//   GDEF := majorVersion:u16{1} minorVersion:u16 glyphClassDef:Offset16 attachList:Offset16
//           ligCaretList:Offset16 markAttachClassDef:Offset16 [markGlyphSetsDef:Offset16 (≥1.2)]

import CodecCore

struct Coverage: Sendable {
    private var map: [UInt16: Int] = [:]

    init() {}

    init(_ t: FontData) throws(ParseFailure) {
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
    }

    /// A format 1 coverage of `glyphs` (the first index wins for a repeated glyph).
    init(glyphs: [UInt16]) {
        for (i, g) in glyphs.enumerated() where map[g] == nil { map[g] = i }
    }

    func index(_ glyph: UInt16) -> Int? { map[glyph] }
    func contains(_ glyph: UInt16) -> Bool { map[glyph] != nil }
}

struct ClassDef: Sendable {
    private var map: [UInt16: UInt16] = [:]

    init() {}

    init(_ t: FontData) throws(ParseFailure) {
        switch try t.u16(0, "ClassDef.format") {
        case 1:
            let start = Int(try t.u16(2, "ClassDef.startGlyphID"))
            let n = Int(try t.u16(4, "ClassDef.glyphCount"))
            let classes = try t.u16Array(6, count: n, "ClassDef.classValueArray")
            for (i, c) in classes.enumerated() where c != 0 && start + i <= 0xFFFF { map[UInt16(start + i)] = c }
        case 2:
            let n = Int(try t.u16(2, "ClassDef.classRangeCount"))
            var c = try t.cursor(at: 4, "ClassDef.ranges")
            for _ in 0..<n {
                let start = try c.u16be("ClassRangeRecord.startGlyphID")
                let end = try c.u16be("ClassRangeRecord.endGlyphID")
                let cls = try c.u16be("ClassRangeRecord.class")
                guard start <= end, cls != 0 else { continue }
                for g in start...end { map[g] = cls }
            }
        case let f:
            throw t.fail(0, "ClassDef.format", .invalid("\(f)"))
        }
    }

    func callAsFunction(_ glyph: UInt16) -> UInt16 { map[glyph] ?? 0 }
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

    init() {
        glyphClasses = ClassDef()
        markAttachClasses = ClassDef()
        markGlyphSets = []
        hasGlyphClasses = false
    }

    init(_ t: FontData) throws(ParseFailure) {
        let minor = try t.u16(2, "GDEF.minorVersion")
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
