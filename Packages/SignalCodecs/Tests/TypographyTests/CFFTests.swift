import CodecCore
import Foundation
import Testing
@testable import Typography

#if canImport(CoreText)
import CoreGraphics
import CoreText
#endif

/// A contour as a start point and segments (end points of lines, control points + end of
/// cubics), with zero-length lines and curves dropped: the shape both sides of a comparison
/// agree on, however each closes its contours (CoreText drops degenerate curves).
struct PathShape: Equatable, CustomStringConvertible {
    enum Segment: Equatable {
        case line(Double, Double)
        case cubic(Double, Double, Double, Double, Double, Double)
    }
    struct Contour: Equatable {
        var start: (Double, Double)
        var segments: [Segment]
        static func == (a: Contour, b: Contour) -> Bool { a.start == b.start && a.segments == b.segments }
    }
    var contours: [Contour] = []

    var description: String {
        contours.map { c in "M\(c.start) " + c.segments.map { "\($0)" }.joined(separator: " ") }.joined(separator: "\n")
    }

    /// Path operations (moveTo/lineTo/curveTo/close), as fontTools' RecordingPen or a CGPath gives them.
    static func from(operations: [(String, [(Double, Double)])]) -> PathShape {
        var shape = PathShape()
        var contour: Contour?
        var current = (0.0, 0.0)
        func finish() {
            guard var c = contour else { return }
            if current != c.start { c.segments.append(.line(c.start.0, c.start.1)) }
            if !c.segments.isEmpty { shape.contours.append(c) }
            contour = nil
        }
        for (op, pts) in operations {
            switch op {
            case "moveTo":
                finish()
                current = pts[0]
                contour = Contour(start: pts[0], segments: [])
            case "lineTo":
                if pts[0] != current { contour?.segments.append(.line(pts[0].0, pts[0].1)) }
                current = pts[0]
            case "curveTo":
                if pts.contains(where: { $0 != current }) {
                    contour?.segments.append(.cubic(pts[0].0, pts[0].1, pts[1].0, pts[1].1, pts[2].0, pts[2].1))
                }
                current = pts[2]
            default:  // closePath / endPath
                finish()
            }
        }
        finish()
        return shape
    }

    static func from(_ outline: GlyphOutline) -> PathShape {
        var shape = PathShape()
        for c in outline.contours {
            let segs = GlyphRasterizer.segments(c)
            guard let first = segs.first else { continue }
            var contour: Contour
            switch first {
            case .line(let p, _), .quad(let p, _, _), .cubic(let p, _, _, _): contour = Contour(start: p, segments: [])
            }
            for s in segs {
                switch s {
                case .line(let a, let b): if a != b { contour.segments.append(.line(b.0, b.1)) }
                case .quad(_, _, let b): contour.segments.append(.line(b.0, b.1))  // not in CFF
                case .cubic(let a, let c1, let c2, let b):
                    if c1 != a || c2 != a || b != a { contour.segments.append(.cubic(c1.0, c1.1, c2.0, c2.1, b.0, b.1)) }
                }
            }
            if !contour.segments.isEmpty { shape.contours.append(contour) }
        }
        return shape
    }

    /// The same contours with every one drawn the other way round (same start point).
    func reversedContours() -> PathShape {
        var out = PathShape()
        for c in contours {
            var ends: [(Double, Double)] = [c.start]
            for s in c.segments {
                switch s {
                case let .line(x, y): ends.append((x, y))
                case let .cubic(_, _, _, _, x, y): ends.append((x, y))
                }
            }
            var r = Contour(start: ends[ends.count - 1], segments: [])
            for i in stride(from: c.segments.count - 1, through: 0, by: -1) {
                let to = ends[i]
                switch c.segments[i] {
                case .line: r.segments.append(.line(to.0, to.1))
                case let .cubic(x1, y1, x2, y2, _, _): r.segments.append(.cubic(x2, y2, x1, y1, to.0, to.1))
                }
            }
            out.contours.append(r)
        }
        return out
    }

    /// The same closed contour started at each of its on-curve points.
    static func rotations(_ c: Contour) -> [Contour] {
        var ends: [(Double, Double)] = []
        for seg in c.segments {
            switch seg {
            case let .line(x, y): ends.append((x, y))
            case let .cubic(_, _, _, _, x, y): ends.append((x, y))
            }
        }
        let n = c.segments.count
        return (0..<n).map { k in
            Contour(start: k == 0 ? c.start : ends[k - 1], segments: (0..<n).map { c.segments[($0 + k) % n] })
        }
    }

    /// Equal up to the order of contours, the direction each is drawn in and where each starts.
    func matchesUpToOrientation(_ o: PathShape, tolerance: Double) -> Bool {
        guard contours.count == o.contours.count else { return false }
        var remaining = o.contours
        let reversed = reversedContours().contours
        for (c, r) in zip(contours, reversed) {
            let candidates = Self.rotations(c) + Self.rotations(r)
            guard let i = remaining.firstIndex(where: { other in
                candidates.contains { PathShape(contours: [$0]).matches(PathShape(contours: [other]), tolerance: tolerance) }
            }) else { return false }
            remaining.remove(at: i)
        }
        return true
    }

    /// Equal within `tolerance` font units at every coordinate.
    func matches(_ o: PathShape, tolerance: Double) -> Bool {
        guard contours.count == o.contours.count else { return false }
        func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= tolerance }
        for (a, b) in zip(contours, o.contours) {
            guard close(a.start.0, b.start.0), close(a.start.1, b.start.1), a.segments.count == b.segments.count else { return false }
            for (s, t) in zip(a.segments, b.segments) {
                switch (s, t) {
                case let (.line(x0, y0), .line(x1, y1)):
                    guard close(x0, x1), close(y0, y1) else { return false }
                case let (.cubic(a0, a1, a2, a3, a4, a5), .cubic(b0, b1, b2, b3, b4, b5)):
                    guard close(a0, b0), close(a1, b1), close(a2, b2), close(a3, b3), close(a4, b4), close(a5, b5) else { return false }
                default:
                    return false
                }
            }
        }
        return true
    }
}

@Suite struct CFFTests {
    static func resource(_ name: String, _ ext: String) throws -> Data {
        try Data(contentsOf: Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Resources")!)
    }

    /// Every Type 2 operator, against fontTools' charstring interpreter (Tools/gen-cff-fixtures.py).
    @Test func operatorsMatchFontTools() throws {
        let font = try OpenTypeFont(bytes: [UInt8](try Self.resource("cff-operators", "otf")))
        struct Glyph: Decodable {
            let glyph: Int
            let name: String
            let ops: [Op]
            struct Op: Decodable {
                let name: String
                let points: [[Double]]
                init(from decoder: any Decoder) throws {
                    var c = try decoder.unkeyedContainer()
                    name = try c.decode(String.self)
                    points = try c.decode([[Double]].self)
                }
            }
        }
        let glyphs = try JSONDecoder().decode([Glyph].self, from: try Self.resource("cff-operators", "json"))
        #expect(glyphs.count == font.numGlyphs)
        for g in glyphs {
            let expected = PathShape.from(operations: g.ops.map { ($0.name, $0.points.map { ($0[0], $0[1]) }) })
            let actual = PathShape.from(try font.outline(UInt16(g.glyph)))
            #expect(actual.matches(expected, tolerance: 1e-9), "\(g.name):\nexpected\n\(expected)\nactual\n\(actual)")
        }
    }

    /// Apple's LastResort: a CFF font whose only cmap is format 13 (many-to-one ranges); every
    /// code point maps to its template glyph, as fontTools reads it.
    @Test func lastResortReadsCmapFormat13() throws {
        let path = "/System/Library/Fonts/LastResort.otf"
        guard let data = FileManager.default.contents(atPath: path) else { return }
        let font = try OpenTypeFont(bytes: [UInt8](data))
        for c: UInt32 in [0x41, 0x5A, 0x3B1, 0x5D0, 0xE01, 0x4E00, 0x1F600, 0xE000, 0x2FFFF, 0x10FFFD] {
            #expect(font.glyph(for: Unicode.Scalar(c)!) == 4, "U+\(String(c, radix: 16))")
        }
        #expect(try !font.outline(4).contours.isEmpty)
    }

    /// Broken tables throw (or draw something); they never trap or run away.
    @Test func malformedTablesAreRejected() throws {
        let original = [UInt8](try Self.resource("cff-operators", "otf"))
        // The CFF table's range, from the table directory.
        let numTables = Int(original[4]) << 8 | Int(original[5])
        var range = 0..<0
        for i in 0..<numTables {
            let r = 12 + 16 * i
            if original[r..<(r + 4)].elementsEqual("CFF ".utf8) {
                func u32(_ o: Int) -> Int { original[o..<(o + 4)].reduce(0) { $0 << 8 | Int($1) } }
                range = u32(r + 8)..<(u32(r + 8) + u32(r + 12))
            }
        }
        #expect(!range.isEmpty)
        var rng = SplitMix(seed: 0x5EED)
        var parsed = 0, threw = 0
        for _ in 0..<3000 {
            var bytes = original
            for _ in 0..<(1 + Int(rng.next() % 4)) {
                let at = range.lowerBound + Int(rng.next() % UInt64(range.count))
                bytes[at] = UInt8(truncatingIfNeeded: rng.next())
            }
            do {
                let font = try OpenTypeFont(bytes: bytes)
                for g in 0..<font.numGlyphs {
                    let outline = (try? font.outline(UInt16(g))) ?? .empty
                    _ = GlyphRasterizer.rasterize(outline, scale: 0.02)
                }
                parsed += 1
            } catch {
                threw += 1
            }
        }
        #expect(parsed + threw == 3000)
    }

    @Test func subroutineRecursionIsBounded() throws {
        // A local subr that calls itself: the nesting limit stops it.
        var m = CharStringMachine(globalSubrs: .empty, localSubrs: .empty)
        let program: [UInt8] = [139, 139, 21, 32, 10]  // 0 0 rmoveto -107 callsubr (no subrs)
        #expect(throws: ParseFailure.self) { try m.run(FontData(ByteSlice(program)), depth: 0) }
        var deep = CharStringMachine(globalSubrs: .empty, localSubrs: .empty)
        #expect(throws: ParseFailure.self) { try deep.run(FontData(ByteSlice([139])), depth: CFFTable.maxDepth + 1) }
    }

    #if canImport(CoreText)
    /// System CFF fonts (CID-keyed CJK and name-keyed Indic) against CoreText's glyph paths.
    static let systemFonts = [
        "/System/Library/Fonts/ヒラギノ角ゴシック W3.ttc",
        "/System/Library/Fonts/ヒラギノ明朝 ProN.ttc",
        "/System/Library/Fonts/Hiragino Sans GB.ttc",
        "/System/Library/Fonts/AppleSDGothicNeo.ttc",
        "/System/Library/Fonts/Kohinoor.ttc",
        "/System/Library/Fonts/KohinoorBangla.ttc",
    ]

    static func coreTextShape(_ font: CTFont, _ glyph: UInt16) -> PathShape {
        guard let path = CTFontCreatePathForGlyph(font, CGGlyph(glyph), nil) else { return PathShape() }
        var ops: [(String, [(Double, Double)])] = []
        unsafe path.applyWithBlock { e in
            let type = unsafe e.pointee.type
            let p = unsafe e.pointee.points
            switch type {
            case .moveToPoint: unsafe ops.append(("moveTo", [(p[0].x, p[0].y)]))
            case .addLineToPoint: unsafe ops.append(("lineTo", [(p[0].x, p[0].y)]))
            case .addCurveToPoint: unsafe ops.append(("curveTo", [(p[0].x, p[0].y), (p[1].x, p[1].y), (p[2].x, p[2].y)]))
            case .addQuadCurveToPoint: unsafe ops.append(("qCurveTo", [(p[0].x, p[0].y), (p[1].x, p[1].y)]))
            case .closeSubpath: ops.append(("closePath", []))
            @unknown default: break
            }
        }
        return PathShape.from(operations: ops)
    }

    @Test(arguments: systemFonts)
    func systemFontsMatchCoreText(_ path: String) throws {
        guard FileManager.default.fileExists(atPath: path) else { return }
        let url = URL(fileURLWithPath: path)
        let font = try OpenTypeFont(bytes: [UInt8](try Data(contentsOf: url)))
        #expect(font.cff != nil)
        let descriptor = (CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as! [CTFontDescriptor])[0]
        let ctFont = CTFontCreateWithFontDescriptor(descriptor, CGFloat(font.unitsPerEm), nil)
        let step = max(1, font.numGlyphs / 3000)
        var compared = 0, reoriented = 0, mismatched: [UInt16] = []
        for g in stride(from: 0, to: font.numGlyphs, by: step) {
            let glyph = UInt16(g)
            let ours = PathShape.from(try font.outline(glyph))
            let theirs = Self.coreTextShape(ctFont, glyph)
            compared += 1
            if ours.matches(theirs, tolerance: 0.01) { continue }
            // CoreText rewinds some contours of a few fonts (fontTools agrees with us there).
            if ours.matchesUpToOrientation(theirs, tolerance: 0.01) { reoriented += 1; continue }
            do {
                if mismatched.count < 3 {
                    Issue.record("\(url.lastPathComponent) glyph \(g):\nCoreText\n\(theirs)\nours\n\(ours)")
                }
                mismatched.append(glyph)
            }
        }
        print("CFF \(url.lastPathComponent): \(compared) glyphs compared, \(reoriented) rewound by CoreText, \(mismatched.count) differ")
        #expect(mismatched.isEmpty)
    }

    /// CFF2 (SF India's faces: blend, vsindex, FDSelect) at several instances against CoreText.
    @Test(arguments: [0, 1, 4, 8])
    func cff2InstancesMatchCoreText(_ face: Int) throws {
        let path = "/System/Library/Fonts/SFIndia.ttc"
        guard FileManager.default.fileExists(atPath: path) else { return }
        let url = URL(fileURLWithPath: path)
        let bytes = [UInt8](try Data(contentsOf: url))
        guard face < OpenTypeFont.faceCount(bytes: bytes) else { return }
        let font = try OpenTypeFont(bytes: bytes, index: face)
        #expect(font.cff?.isCFF2 == true)
        // CoreText lists a collection's faces in its own order: match by PostScript name.
        let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as! [CTFontDescriptor]
        let descriptor = try #require(descriptors.first {
            (CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String) == font.postScriptName
        })
        var mismatched = 0, compared = 0
        for (wght, opsz) in [(400.0, 28.0), (1.0, 28.0), (700.0, 17.0), (1000.0, 22.0)] {
            let user: [FontTag: Double] = [FontTag("wght"): wght, FontTag("opsz"): opsz]
            let instance = font.instance(user)
            var variation: [NSNumber: Double] = [:]
            for a in font.axes { variation[NSNumber(value: a.tag.value)] = user[a.tag] ?? a.defaultValue }
            let attributes: [CFString: Any] = [kCTFontVariationAttribute: variation]
            let ct = CTFontCreateWithFontDescriptor(CTFontDescriptorCreateCopyWithAttributes(descriptor, attributes as CFDictionary),
                                                    CGFloat(font.unitsPerEm), nil)
            for g in stride(from: 0, to: font.numGlyphs, by: max(1, font.numGlyphs / 300)) {
                let ours = PathShape.from(try instance.outline(UInt16(g)))
                let theirs = Self.coreTextShape(ct, UInt16(g))
                compared += 1
                if ours.matches(theirs, tolerance: 0.02) || ours.matchesUpToOrientation(theirs, tolerance: 0.02) { continue }
                mismatched += 1
                if mismatched <= 3 { Issue.record("face \(face) wght \(wght) opsz \(opsz) glyph \(g):\nCoreText\n\(theirs)\nours\n\(ours)") }
            }
        }
        print("CFF2 face \(face): \(compared) outlines compared, \(mismatched) differ")
        #expect(mismatched == 0)
    }

    /// Cubic flattening against CoreText's rasteriser, on CJK glyphs.
    @Test func cjkRasterMatchesCoreText() throws {
        let path = "/System/Library/Fonts/ヒラギノ角ゴシック W3.ttc"
        guard FileManager.default.fileExists(atPath: path) else { return }
        let url = URL(fileURLWithPath: path)
        let font = try OpenTypeFont(bytes: [UInt8](try Data(contentsOf: url)))
        var worst = 0.0
        for scalar in "永あ字の鬱ゑ".unicodeScalars {
            let glyph = font.glyph(for: scalar)
            #expect(glyph != 0)
            for size in [12.0, 16.0, 24.0, 40.0] {
                let w = Int(size * 1.6) + 8, h = w, ox = 4.0, oy = Double(h) - 4 - size * 0.2
                let m = GlyphRasterizer.rasterize(try font.outline(glyph), scale: size / Double(font.unitsPerEm),
                                                  originX: ox - ox.rounded(.down), originY: oy - oy.rounded(.down))
                var mine = [UInt8](repeating: 0, count: w * h)
                for y in 0..<m.height { for x in 0..<m.width {
                    let X = Int(ox) + m.left + x, Y = Int(oy) + m.top + y
                    if X >= 0, X < w, Y >= 0, Y < h { mine[Y * w + X] = m.alpha[y * m.width + x] } } }
                let ref = CoreTextOracle.render(fontURL: url, glyph: glyph, size: size, width: w, height: h,
                                                originX: ox, originY: oy, smoothing: false)
                let diff = zip(mine, ref).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                let ink = max(1, ref.reduce(0) { $0 + Int($1) })
                let relative = Double(diff) / Double(ink)
                worst = max(worst, relative)
                print("CFFRASTER \(scalar) @\(size) relErr=\((relative * 10000).rounded() / 10000)")
            }
        }
        #expect(worst < 0.05)
    }
    #endif
}

/// Deterministic test randomness.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
