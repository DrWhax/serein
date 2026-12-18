// Variable fonts: axes (fvar), their normalisation (avar), glyph deltas (gvar), and advance
// and metrics deltas (HVAR, MVAR: ItemVariationStore.swift).
//
//   fvar := majorVersion:u16 minorVersion:u16 axesArrayOffset:Offset16 reserved:u16
//           axisCount:u16 axisSize:u16 instanceCount:u16 instanceSize:u16
//     axis := tag:u32 minValue:Fixed defaultValue:Fixed maxValue:Fixed flags:u16 nameID:u16
//   avar := majorVersion:u16 minorVersion:u16 reserved:u16 axisCount:u16 segmentMap{axisCount}
//     segmentMap := positionMapCount:u16 (fromCoordinate:F2Dot14 toCoordinate:F2Dot14){positionMapCount}
//   gvar := majorVersion:u16 minorVersion:u16 axisCount:u16 sharedTupleCount:u16
//           sharedTuplesOffset:Offset32 glyphCount:u16 flags:u16 glyphVariationDataArrayOffset:Offset32
//           glyphVariationDataOffsets:(Offset16|Offset32){glyphCount + 1}
//     glyphVariationData := tupleVariationCount:u16 dataOffset:Offset16 tupleVariationHeader{count}
//                           serializedData (shared points?, then per tuple: private points?, x deltas, y deltas)
//
// Deltas apply to a simple glyph's points plus four phantom points (advance and side bearings),
// untouched points inferred per contour (IUP); for a composite glyph, to its component offsets.
// Advances come from HVAR when the font has one (as HarfBuzz), else from gvar's phantom points.
// Variation of GPOS values is not supported.

import CodecCore

struct FontVariations: Sendable {
    struct Axis: Sendable {
        let tag: FontTag
        let min: Double
        let defaultValue: Double
        let max: Double
    }

    let axes: [Axis]
    /// Per axis: avar's (from, to) pairs, or empty.
    let segments: [[(Double, Double)]]
    let gvar: GlyphVariations?
    /// Malformed HVAR / MVAR tables are ignored (HarfBuzz's sanitizer drops them).
    let hvar: HorizontalVariations?
    let mvar: MetricsVariations?

    init?(tables: [FontTag: FontData]) {
        guard let fvar = tables[FontTag("fvar")],
              let offset = try? Int(fvar.u16(4, "fvar.axesArrayOffset")), let count = try? Int(fvar.u16(8, "fvar.axisCount")),
              let size = try? Int(fvar.u16(10, "fvar.axisSize")), count > 0, count <= 64, size >= 20 else { return nil }
        var axes: [Axis] = []
        for i in 0..<count {
            let at = offset + i * size
            func fixed(_ o: Int) -> Double? { (try? fvar.u32(at + o, "fvar.axis")).map { Double(Int32(bitPattern: $0)) / 65536 } }
            guard let tag = try? fvar.tag(at, "fvar.axis.tag"), let lo = fixed(4), let def = fixed(8), let hi = fixed(12) else { return nil }
            axes.append(Axis(tag: tag, min: Swift.min(lo, def), defaultValue: def, max: Swift.max(hi, def)))
        }
        self.axes = axes
        var segments = Array(repeating: [(Double, Double)](), count: count)
        if let avar = tables[FontTag("avar")], (try? avar.u16(0, "avar.majorVersion")) == 1,
           let n = try? Int(avar.u16(6, "avar.axisCount")), n == count {
            var at = 8
            for i in 0..<n {
                guard let pairs = try? Int(avar.u16(at, "avar.positionMapCount")) else { break }
                var map: [(Double, Double)] = []
                for k in 0..<pairs {
                    guard let from = try? avar.i16(at + 2 + 4 * k, "avar.from"), let to = try? avar.i16(at + 4 + 4 * k, "avar.to") else { break }
                    map.append((Double(from) / 16384, Double(to) / 16384))
                }
                segments[i] = map
                at += 2 + 4 * pairs
            }
        }
        self.segments = segments
        gvar = tables[FontTag("gvar")].flatMap { GlyphVariations($0, axisCount: count) }
        hvar = tables[FontTag("HVAR")].flatMap { try? HorizontalVariations($0) }
        mvar = tables[FontTag("MVAR")].flatMap { try? MetricsVariations($0) }
    }

    /// User coordinates → normalised ones (default normalisation, then avar), in 2.14 steps.
    func normalize(_ user: [FontTag: Double]) -> [Double] {
        axes.enumerated().map { i, axis in
            let v = Swift.min(Swift.max(user[axis.tag] ?? axis.defaultValue, axis.min), axis.max)
            var n = 0.0
            if v < axis.defaultValue, axis.defaultValue > axis.min {
                n = (v - axis.defaultValue) / (axis.defaultValue - axis.min)
            } else if v > axis.defaultValue, axis.max > axis.defaultValue {
                n = (v - axis.defaultValue) / (axis.max - axis.defaultValue)
            }
            let map = segments[i]
            if map.count >= 2 {
                for k in 1..<map.count where n <= map[k].0 {
                    let (f0, t0) = map[k - 1], (f1, t1) = map[k]
                    n = f1 == f0 ? t0 : t0 + (n - f0) * (t1 - t0) / (f1 - f0)
                    break
                }
            }
            return (n * 16384).rounded() / 16384
        }
    }
}

struct GlyphVariations: Sendable {
    let table: FontData
    let axisCount: Int
    let sharedTuples: [[Double]]
    /// Absolute offsets of each glyph's variation data (count + 1).
    let offsets: [Int]

    init?(_ t: FontData, axisCount: Int) {
        guard (try? t.u16(0, "gvar.majorVersion")) == 1, (try? Int(t.u16(4, "gvar.axisCount"))) == axisCount,
              let sharedCount = try? Int(t.u16(6, "gvar.sharedTupleCount")), let sharedOffset = try? Int(t.u32(8, "gvar.sharedTuplesOffset")),
              let glyphCount = try? Int(t.u16(12, "gvar.glyphCount")), let flags = try? t.u16(14, "gvar.flags"),
              let dataOffset = try? Int(t.u32(16, "gvar.glyphVariationDataArrayOffset")) else { return nil }
        var shared: [[Double]] = []
        for i in 0..<sharedCount {
            var tuple: [Double] = []
            for a in 0..<axisCount {
                guard let v = try? t.i16(sharedOffset + 2 * (i * axisCount + a), "gvar.sharedTuple") else { return nil }
                tuple.append(Double(v) / 16384)
            }
            shared.append(tuple)
        }
        var offsets: [Int] = []
        for i in 0...glyphCount {
            let o: Int?
            if flags & 1 != 0 { o = (try? t.u32(20 + 4 * i, "gvar.offset")).map(Int.init) } else { o = (try? t.u16(20 + 2 * i, "gvar.offset")).map { Int($0) * 2 } }
            guard let o else { return nil }
            offsets.append(dataOffset + o)
        }
        table = t
        self.axisCount = axisCount
        sharedTuples = shared
        self.offsets = offsets
    }

    static func scalar(_ coords: [Double], peak: [Double], start: [Double]?, end: [Double]?) -> Double {
        var s = 1.0
        for a in coords.indices {
            let p = a < peak.count ? peak[a] : 0, c = coords[a]
            if p == 0 || c == p { continue }
            if let start, let end {
                let lo = start[a], hi = end[a]
                if lo > p || p > hi || (lo < 0 && hi > 0) { continue }
                if c < lo || c > hi { return 0 }
                s *= c < p ? (c - lo) / (p - lo) : (hi - c) / (hi - p)
            } else {
                if c == 0 || (c < 0) != (p < 0) || abs(c) > abs(p) { return 0 }
                s *= c / p
            }
        }
        return s
    }

    /// Reads packed point numbers; nil means all points.
    static func points(_ c: inout ByteCursor) throws(ParseFailure) -> [Int]? {
        var n = Int(try c.u8("gvar.pointCount"))
        if n == 0 { return nil }
        if n & 0x80 != 0 { n = (n & 0x7F) << 8 | Int(try c.u8("gvar.pointCount")) }
        var out: [Int] = []
        out.reserveCapacity(n)
        var last = 0
        while out.count < n {
            let control = Int(try c.u8("gvar.pointRun"))
            let run = (control & 0x7F) + 1
            for _ in 0..<run where out.count < n {
                last += control & 0x80 != 0 ? Int(try c.u16be("gvar.point")) : Int(try c.u8("gvar.point"))
                out.append(last)
            }
        }
        return out
    }

    static func deltas(_ c: inout ByteCursor, count: Int) throws(ParseFailure) -> [Double] {
        var out: [Double] = []
        out.reserveCapacity(count)
        while out.count < count {
            let control = Int(try c.u8("gvar.deltaRun"))
            let run = (control & 0x3F) + 1
            for _ in 0..<run where out.count < count {
                if control & 0x80 != 0 {
                    out.append(0)
                } else if control & 0x40 != 0 {
                    out.append(Double(Int16(bitPattern: try c.u16be("gvar.delta"))))
                } else {
                    out.append(Double(Int8(bitPattern: try c.u8("gvar.delta"))))
                }
            }
        }
        return out
    }

    /// Deltas for a glyph's `x`, `y` points (phantoms included) at `coords`. `contourEnds`
    /// (simple glyphs) enables IUP for points a tuple leaves out.
    func apply(glyph: UInt16, coords: [Double], x: inout [Double], y: inout [Double], contourEnds: [Int]?) {
        let g = Int(glyph)
        guard g + 1 < offsets.count, offsets[g] < offsets[g + 1], coords.contains(where: { $0 != 0 }) else { return }
        let count = x.count
        guard let data = try? table.sub(offsets[g], length: offsets[g + 1] - offsets[g], "gvar.glyph"),
              let header = try? data.u16(0, "gvar.tupleVariationCount"), let dataOffset = try? Int(data.u16(2, "gvar.dataOffset")),
              var serial = try? data.cursor(at: dataOffset, "gvar.serializedData") else { return }
        let original = (x, y)
        var dx = Array(repeating: 0.0, count: count), dy = Array(repeating: 0.0, count: count)
        var shared: [Int]?? = .none
        if header & 0x8000 != 0 {
            // nil means every point: `try?` would conflate it with a failure.
            do { shared = .some(try Self.points(&serial)) } catch { return }
        }
        var at = 4
        for _ in 0..<Int(header & 0x0FFF) {
            guard let size = try? Int(data.u16(at, "gvar.variationDataSize")), let index = try? data.u16(at + 2, "gvar.tupleIndex") else { return }
            at += 4
            var peak: [Double]
            if index & 0x8000 != 0 {
                peak = []
                for a in 0..<axisCount { peak.append(Double((try? data.i16(at + 2 * a, "gvar.peak")) ?? 0) / 16384) }
                at += 2 * axisCount
            } else {
                let i = Int(index & 0x0FFF)
                guard i < sharedTuples.count else { return }
                peak = sharedTuples[i]
            }
            var start: [Double]?, end: [Double]?
            if index & 0x4000 != 0 {
                var s: [Double] = [], e: [Double] = []
                for a in 0..<axisCount { s.append(Double((try? data.i16(at + 2 * a, "gvar.start")) ?? 0) / 16384) }
                at += 2 * axisCount
                for a in 0..<axisCount { e.append(Double((try? data.i16(at + 2 * a, "gvar.end")) ?? 0) / 16384) }
                at += 2 * axisCount
                start = s
                end = e
            }
            // This tuple's serialized data.
            guard var c = try? data.cursor(at: serial.consumed, "gvar.tuple"), serial.remaining >= size else { return }
            try? serial.skip(size)
            let scalar = Self.scalar(coords, peak: peak, start: start, end: end)
            guard scalar != 0 else { continue }
            let points: [Int]?
            if index & 0x2000 != 0 {
                do { points = try Self.points(&c) } catch { return }
            } else {
                points = shared ?? nil
            }
            let n = points?.count ?? count
            guard let xd = try? Self.deltas(&c, count: n), let yd = try? Self.deltas(&c, count: n) else { return }
            if let points {
                var tx = Array(repeating: 0.0, count: count), ty = tx
                var touched = Array(repeating: false, count: count)
                for (k, p) in points.enumerated() where p < count {
                    tx[p] += xd[k]
                    ty[p] += yd[k]
                    touched[p] = true
                }
                if let contourEnds { Self.interpolateUntouched(&tx, &ty, touched, original.0, original.1, contourEnds) }
                for i in 0..<count {
                    dx[i] += tx[i] * scalar
                    dy[i] += ty[i] * scalar
                }
            } else {
                for i in 0..<count {
                    dx[i] += xd[i] * scalar
                    dy[i] += yd[i] * scalar
                }
            }
        }
        for i in 0..<count {
            x[i] += dx[i]
            y[i] += dy[i]
        }
    }

    /// IUP: per contour, a point between two touched points (in contour order) moves by
    /// interpolation of their deltas, or by the nearer one's delta outside their range.
    static func interpolateUntouched(_ dx: inout [Double], _ dy: inout [Double], _ touched: [Bool],
                                     _ x: [Double], _ y: [Double], _ contourEnds: [Int]) {
        var start = 0
        for end in contourEnds {
            defer { start = end + 1 }
            guard end < touched.count, end >= start else { continue }
            let indices = Array(start...end)
            let marked = indices.filter { touched[$0] }
            if marked.isEmpty || marked.count == indices.count { continue }
            func shift(_ d: inout [Double], _ v: [Double]) {
                for (m, a) in marked.enumerated() {
                    let b = marked[(m + 1) % marked.count]
                    var p = a + 1
                    while true {
                        if p > end { p = start }
                        if p == b { break }
                        let va = v[a], vb = v[b], vp = v[p]
                        if va == vb {
                            d[p] = d[a] == d[b] ? d[a] : 0
                        } else {
                            let lo = va < vb ? a : b, hi = va < vb ? b : a
                            if vp <= v[lo] {
                                d[p] = d[lo]
                            } else if vp >= v[hi] {
                                d[p] = d[hi]
                            } else {
                                d[p] = d[lo] + (vp - v[lo]) * (d[hi] - d[lo]) / (v[hi] - v[lo])
                            }
                        }
                        p += 1
                    }
                }
            }
            shift(&dx, x)
            shift(&dy, y)
        }
    }
}
