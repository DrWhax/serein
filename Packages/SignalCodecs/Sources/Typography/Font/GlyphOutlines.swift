// glyf / loca: TrueType quadratic outlines.
//
//   loca        := Offset16/2 {numGlyphs+1} | Offset32 {numGlyphs+1}
//   glyph       := numberOfContours:i16 xMin yMin xMax yMax:i16 (simple | composite)
//   simple      := endPtsOfContours:u16{n} instructionLength:u16 instructions:u8{len}
//                  flags (repeat-compressed) xCoordinates yCoordinates
//   composite   := (flags:u16 glyphIndex:u16 args (u8|u16 ×2) [scale | xy-scale | 2×2])+
//
// Glyphs are decoded on demand (system fallback fonts have tens of thousands). Composite
// nesting is bounded; instructions (hinting) are skipped.

public import CodecCore

public struct GlyphPoint: Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var onCurve: Bool
    /// An off-curve point of a cubic Bézier (CFF): two of them sit between on-curve points.
    /// Off-curve points without it are TrueType quadratic controls.
    public var cubic: Bool

    public init(x: Double, y: Double, onCurve: Bool, cubic: Bool = false) {
        self.x = x
        self.y = y
        self.onCurve = onCurve
        self.cubic = cubic
    }
}

/// A glyph outline in font units, y up: closed contours of on/off-curve points (quadratic
/// TrueType controls, or pairs of cubic CFF controls).
public struct GlyphOutline: Sendable {
    public var contours: [[GlyphPoint]]
    public static let empty = GlyphOutline(contours: [])

    /// Bounding box of the points (control points included), or nil when empty.
    public var bounds: (minX: Double, minY: Double, maxX: Double, maxY: Double)? {
        var b: (Double, Double, Double, Double)?
        for c in contours {
            for p in c {
                if let o = b { b = (min(o.0, p.x), min(o.1, p.y), max(o.2, p.x), max(o.3, p.y)) } else { b = (p.x, p.y, p.x, p.y) }
            }
        }
        return b.map { (minX: $0.0, minY: $0.1, maxX: $0.2, maxY: $0.3) }
    }
}

struct GlyphOutlines: Sendable {
    let offsets: [Int]
    let glyf: FontData
    static let maxDepth = 8
    static let maxPoints = 1 << 16

    init(loca: FontData, glyf: FontData, longOffsets: Bool, numGlyphs: Int) throws(ParseFailure) {
        var offsets: [Int] = []
        offsets.reserveCapacity(numGlyphs + 1)
        var c = try loca.cursor(at: 0, "loca")
        for _ in 0...numGlyphs {
            offsets.append(longOffsets ? Int(try c.u32be("loca.offset")) : Int(try c.u16be("loca.offset")) * 2)
        }
        self.offsets = offsets
        self.glyf = glyf
    }

    /// The glyph header's bounding box (xMin, yMin, xMax, yMax), or nil for an empty glyph.
    func headerBounds(_ glyph: UInt16) throws(ParseFailure) -> (Int, Int, Int, Int)? {
        let g = Int(glyph)
        guard g + 1 < offsets.count, offsets[g] < offsets[g + 1] else { return nil }
        var c = try glyf.cursor(at: offsets[g], "glyf.header")
        _ = try c.u16be("glyf.numberOfContours")
        let xMin = Int(Int16(bitPattern: try c.u16be("glyf.xMin"))), yMin = Int(Int16(bitPattern: try c.u16be("glyf.yMin")))
        let xMax = Int(Int16(bitPattern: try c.u16be("glyf.xMax"))), yMax = Int(Int16(bitPattern: try c.u16be("glyf.yMax")))
        return (xMin, yMin, xMax, yMax)
    }

    /// gvar deltas at normalised coordinates.
    struct Vary {
        let gvar: GlyphVariations
        let coords: [Double]
    }

    func outline(_ glyph: UInt16, vary: Vary? = nil) throws(ParseFailure) -> GlyphOutline {
        var contours: [[GlyphPoint]] = []
        var points = 0
        try append(glyph, transform: .identity, depth: 0, vary: vary, into: &contours, points: &points)
        return GlyphOutline(contours: contours)
    }

    /// The advance change at `vary`: phantom point 1's x delta minus phantom point 0's.
    func advanceDelta(_ glyph: UInt16, vary: Vary) -> Double {
        let i = Int(glyph)
        guard i + 1 < offsets.count, let g = try? glyf.sub(offsets[i], length: offsets[i + 1] - offsets[i], "glyf.glyph") else { return 0 }
        var count = 0
        if offsets[i + 1] > offsets[i], let n = try? Int(g.i16(0, "glyf.numberOfContours")) {
            if n > 0 {
                count = ((try? Int(g.u16(10 + 2 * (n - 1), "glyf.endPtsOfContours"))) ?? -1) + 1
            } else if n < 0 {
                count = (try? components(g).count) ?? 0
            }
        }
        var x = Array(repeating: 0.0, count: count + 4), y = x
        vary.gvar.apply(glyph: glyph, coords: vary.coords, x: &x, y: &y, contourEnds: nil)
        // Each phantom point rounds on its own (fontTools, HarfBuzz).
        return (x[count + 1] + 0.5).rounded(.down) - (x[count] + 0.5).rounded(.down)
    }

    struct Transform {
        var a = 1.0, b = 0.0, c = 0.0, d = 1.0, dx = 0.0, dy = 0.0
        static let identity = Transform()
        func apply(_ x: Double, _ y: Double) -> (Double, Double) { (a * x + c * y + dx, b * x + d * y + dy) }
        func then(_ o: Transform) -> Transform {
            // self applied first, then o.
            Transform(a: o.a * a + o.c * b, b: o.b * a + o.d * b, c: o.a * c + o.c * d, d: o.b * c + o.d * d,
                      dx: o.a * dx + o.c * dy + o.dx, dy: o.b * dx + o.d * dy + o.dy)
        }
    }

    private func append(_ glyph: UInt16, transform: Transform, depth: Int, vary: Vary?, into contours: inout [[GlyphPoint]], points: inout Int) throws(ParseFailure) {
        let i = Int(glyph)
        guard i + 1 < offsets.count else { return }
        let start = offsets[i], end = offsets[i + 1]
        guard end > start else { return }  // empty glyph (space)
        let g = try glyf.sub(start, length: end - start, "glyf.glyph")
        let n = Int(try g.i16(0, "glyf.numberOfContours"))
        if n >= 0 {
            try simple(g, glyph: glyph, contourCount: n, transform: transform, vary: vary, into: &contours, points: &points)
        } else {
            guard depth < Self.maxDepth else { throw g.fail(0, "glyf.composite", .limitExceeded("nesting deeper than \(Self.maxDepth)")) }
            try composite(g, glyph: glyph, transform: transform, depth: depth, vary: vary, into: &contours, points: &points)
        }
    }

    private func simple(_ g: FontData, glyph: UInt16, contourCount n: Int, transform: Transform, vary: Vary?,
                        into contours: inout [[GlyphPoint]], points: inout Int) throws(ParseFailure) {
        guard n > 0 else { return }
        let ends = try g.u16Array(10, count: n, "glyf.endPtsOfContours").map(Int.init)
        var last = -1
        for e in ends {
            guard e > last else { throw g.fail(10, "glyf.endPtsOfContours", .invalid("not increasing")) }
            last = e
        }
        let count = last + 1
        points += count
        guard points <= Self.maxPoints else { throw g.fail(10, "glyf.points", .limitExceeded("\(points) points")) }
        let instructionLength = Int(try g.u16(10 + 2 * n, "glyf.instructionLength"))
        var c = try g.cursor(at: 12 + 2 * n + instructionLength, "glyf.flags")
        var flags: [UInt8] = []
        flags.reserveCapacity(count)
        while flags.count < count {
            let f = try c.u8("glyf.flag")
            flags.append(f)
            if f & 0x08 != 0 {
                let repeats = Int(try c.u8("glyf.flagRepeat"))
                for _ in 0..<repeats where flags.count < count { flags.append(f) }
            }
        }
        var xs: [Int] = [], ys: [Int] = []
        xs.reserveCapacity(count)
        ys.reserveCapacity(count)
        var v = 0
        for f in flags {
            if f & 0x02 != 0 {
                let d = Int(try c.u8("glyf.xByte"))
                v += f & 0x10 != 0 ? d : -d
            } else if f & 0x10 == 0 {
                v += Int(Int16(bitPattern: try c.u16be("glyf.xShort")))
            }
            xs.append(v)
        }
        v = 0
        for f in flags {
            if f & 0x04 != 0 {
                let d = Int(try c.u8("glyf.yByte"))
                v += f & 0x20 != 0 ? d : -d
            } else if f & 0x20 == 0 {
                v += Int(Int16(bitPattern: try c.u16be("glyf.yShort")))
            }
            ys.append(v)
        }
        var px = xs.map(Double.init), py = ys.map(Double.init)
        if let vary {
            // Four phantom points follow the outline's (their deltas only move metrics).
            px += [0, 0, 0, 0]
            py += [0, 0, 0, 0]
            vary.gvar.apply(glyph: glyph, coords: vary.coords, x: &px, y: &py, contourEnds: ends)
        }
        var first = 0
        for e in ends {
            var contour: [GlyphPoint] = []
            contour.reserveCapacity(e - first + 1)
            for k in first...e {
                let (x, y) = transform.apply(px[k], py[k])
                contour.append(GlyphPoint(x: x, y: y, onCurve: flags[k] & 0x01 != 0))
            }
            contours.append(contour)
            first = e + 1
        }
    }

    struct Component {
        let flags: UInt16
        let glyph: UInt16
        var dx: Double
        var dy: Double
        var transform: Transform
    }

    func components(_ g: FontData) throws(ParseFailure) -> [Component] {
        var c = try g.cursor(at: 10, "glyf.composite")
        var out: [Component] = []
        while true {
            let flags = try c.u16be("glyf.component.flags")
            let component = try c.u16be("glyf.component.glyphIndex")
            var dx = 0.0, dy = 0.0
            if flags & 0x0001 != 0 {
                dx = Double(Int16(bitPattern: try c.u16be("glyf.component.arg1")))
                dy = Double(Int16(bitPattern: try c.u16be("glyf.component.arg2")))
            } else {
                dx = Double(Int8(bitPattern: try c.u8("glyf.component.arg1")))
                dy = Double(Int8(bitPattern: try c.u8("glyf.component.arg2")))
            }
            // ARGS_ARE_XY_VALUES unset: point matching, which Serein's fonts do not use.
            if flags & 0x0002 == 0 { dx = 0; dy = 0 }
            var t = Transform()
            func f2dot14() throws(ParseFailure) -> Double { Double(Int16(bitPattern: try c.u16be("glyf.component.F2Dot14"))) / 16384 }
            if flags & 0x0008 != 0 {
                let s = try f2dot14()
                t.a = s
                t.d = s
            } else if flags & 0x0040 != 0 {
                t.a = try f2dot14()
                t.d = try f2dot14()
            } else if flags & 0x0080 != 0 {
                t.a = try f2dot14()
                t.b = try f2dot14()
                t.c = try f2dot14()
                t.d = try f2dot14()
            }
            out.append(Component(flags: flags, glyph: component, dx: dx, dy: dy, transform: t))
            guard out.count <= 1024 else { throw g.fail(10, "glyf.composite", .limitExceeded("more than 1024 components")) }
            if flags & 0x0020 == 0 { break }  // MORE_COMPONENTS
        }
        return out
    }

    private func composite(_ g: FontData, glyph: UInt16, transform: Transform, depth: Int, vary: Vary?,
                           into contours: inout [[GlyphPoint]], points: inout Int) throws(ParseFailure) {
        var parts = try components(g)
        if let vary {
            // One point per component offset, then four phantom points.
            var x = parts.map(\.dx) + [0, 0, 0, 0], y = parts.map(\.dy) + [0, 0, 0, 0]
            vary.gvar.apply(glyph: glyph, coords: vary.coords, x: &x, y: &y, contourEnds: nil)
            for k in parts.indices where parts[k].flags & 0x0002 != 0 {
                parts[k].dx = x[k]
                parts[k].dy = y[k]
            }
        }
        for p in parts {
            var t = p.transform
            t.dx = p.dx
            t.dy = p.dy
            try append(p.glyph, transform: t.then(transform), depth: depth + 1, vary: vary, into: &contours, points: &points)
        }
    }
}

/// hb_glyph_extents_t: y up, so height is negative for a glyph with ink.
public struct GlyphExtents: Sendable, Equatable {
    public var xBearing: Int
    public var yBearing: Int
    public var width: Int
    public var height: Int
}

extension OpenTypeFont {
    /// HarfBuzz's get_glyph_extents for the ot font functions: for glyf, the header box with
    /// the hmtx left side bearing; for CFF, the bounds of the charstring's points. Nil when the
    /// glyph cannot be read.
    public func extents(_ glyph: UInt16) -> GlyphExtents? {
        if let glyphs, vary == nil {
            let box: (Int, Int, Int, Int)?
            do { box = try glyphs.headerBounds(glyph) } catch { return nil }
            guard let (xMin, yMin, xMax, yMax) = box else { return GlyphExtents(xBearing: 0, yBearing: 0, width: 0, height: 0) }
            let lsb = Int(glyph) < leftSideBearings.count ? Int(leftSideBearings[Int(glyph)]) : min(xMin, xMax)
            return GlyphExtents(xBearing: lsb, yBearing: max(yMin, yMax), width: max(xMin, xMax) - min(xMin, xMax),
                                height: min(yMin, yMax) - max(yMin, yMax))
        }
        if glyphs != nil || cff != nil {
            guard let outline = try? outline(glyph) else { return nil }
            guard let b = outline.bounds else { return GlyphExtents(xBearing: 0, yBearing: 0, width: 0, height: 0) }
            let x = Int(b.minX.rounded(.down)), y = Int(b.maxY.rounded(.up))
            return GlyphExtents(xBearing: x, yBearing: y, width: Int(b.maxX.rounded(.up)) - x, height: Int(b.minY.rounded(.down)) - y)
        }
        return nil
    }

    /// The glyph's outline in font units (empty for bitmap-only or missing glyphs).
    public func outline(_ glyph: UInt16) throws(ParseFailure) -> GlyphOutline {
        if let glyphs { return try glyphs.outline(glyph, vary: vary) }
        if let cff { return try cff.outline(glyph, scalars: outlineScalars) }
        return .empty
    }
}
