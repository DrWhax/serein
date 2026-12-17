// Glyph rasterisation: outline → anti-aliased coverage mask.
//
// Exact-area coverage with an accumulation buffer (the signed-area method of libart /
// font-rs / stb_truetype v2): every line segment deposits, per pixel cell it crosses, the
// signed area it covers to its right; a running sum along each row gives the coverage.
// Quadratic curves are flattened adaptively. Winding is nonzero (TrueType outlines are
// overlap-free in Serein's fonts; overlapping contours saturate at full coverage).

public struct CoverageMask: Sendable, Equatable {
    public let width: Int
    public let height: Int
    /// Pixel offsets of the mask's top-left corner from the glyph origin (y down).
    public let left: Int
    public let top: Int
    /// Row-major coverage, 0…255.
    public let alpha: [UInt8]

    public static let empty = CoverageMask(width: 0, height: 0, left: 0, top: 0, alpha: [])
}

public enum GlyphRasterizer {
    /// Curve flatness (pixels) matching CoreText's glyph rasteriser (see RasterizerDifferentialTests).
    public static let defaultFlatness = 0.12

    /// Largest mask edge, so an absurd size cannot allocate unbounded memory.
    public static let maxDimension = 4096

    /// Rasterises `outline` (font units, y up) at `scale` pixels per font unit with the glyph
    /// origin at (`originX`, `originY`) within its pixel (fractional parts in 0..<1; y down).
    public static func rasterize(_ outline: GlyphOutline, scale: Double, originX: Double = 0, originY: Double = 0,
                                 darkening: StemDarkening = .none, flatness: Double = GlyphRasterizer.defaultFlatness) -> CoverageMask {
        guard scale > 0, scale.isFinite else { return .empty }
        // Curves are flattened first (to 0.02px) so the dilation offsets the true curve, not its
        // control polygon.
        let outline = darkening.amount > 0
            ? dilate(flatten(outline, tolerance: flatness / scale), amount: darkening.amount / scale) : outline
        guard let b = outline.bounds else { return .empty }
        let minX = (b.minX * scale + originX).rounded(.down)
        let maxX = (b.maxX * scale + originX).rounded(.up)
        let minY = (-b.maxY * scale + originY).rounded(.down)
        let maxY = (-b.minY * scale + originY).rounded(.up)
        guard minX.isFinite, maxX.isFinite, minY.isFinite, maxY.isFinite else { return .empty }
        let width = Int(maxX - minX) + 1, height = Int(maxY - minY) + 1
        guard width > 0, height > 0, width <= maxDimension, height <= maxDimension else { return .empty }

        var acc = Accumulator(width: width, height: height, tolerance: flatness)
        let dx = originX - minX, dy = originY - minY
        for contour in outline.contours {
            let pts = contour.map { GlyphPoint(x: $0.x * scale + dx, y: -$0.y * scale + dy, onCurve: $0.onCurve, cubic: $0.cubic) }
            for s in segments(pts) {
                switch s {
                case .line(let p0, let p1): acc.line(p0, p1)
                case .quad(let p0, let p1, let p2): acc.quad(p0, p1, p2)
                case .cubic(let p0, let p1, let p2, let p3): acc.cubic(p0, p1, p2, p3)
                }
            }
        }
        return CoverageMask(width: width, height: height, left: Int(minX), top: Int(minY), alpha: acc.resolve())
    }

    enum Segment {
        case line((Double, Double), (Double, Double))
        case quad((Double, Double), (Double, Double), (Double, Double))
        case cubic((Double, Double), (Double, Double), (Double, Double), (Double, Double))
    }

    /// A closed contour → segments. TrueType: implied on-curve points between consecutive
    /// quadratic controls. CFF: two cubic controls between on-curve points (a lone or third
    /// cubic control is malformed and drawn as straight lines).
    static func segments(_ pts: [GlyphPoint]) -> [Segment] {
        guard pts.count >= 2 else { return [] }
        let n = pts.count
        // Start at an on-curve point (or the midpoint of the last and first quadratic controls).
        let start: (Double, Double)
        let order: [Int]
        if let s = pts.firstIndex(where: { $0.onCurve }) {
            start = (pts[s].x, pts[s].y)
            order = (1...n).map { (s + $0) % n }
        } else {
            start = ((pts[n - 1].x + pts[0].x) / 2, (pts[n - 1].y + pts[0].y) / 2)
            order = Array(0..<n)
        }
        var segments: [Segment] = []
        var current = start
        var control: (Double, Double)?
        var cubic: [(Double, Double)] = []
        func finish(_ to: (Double, Double)) {
            if cubic.count == 2 {
                segments.append(.cubic(current, cubic[0], cubic[1], to))
            } else if let c = control {
                segments.append(.quad(current, c, to))
            } else {
                for c in cubic { segments.append(.line(current, c)); current = c }
                if current != to { segments.append(.line(current, to)) }
            }
            control = nil
            cubic.removeAll()
            current = to
        }
        for index in order {
            let p = pts[index]
            if p.onCurve {
                finish((p.x, p.y))
            } else if p.cubic {
                if cubic.count == 2 || control != nil { finish((p.x, p.y)) } else { cubic.append((p.x, p.y)) }
            } else if let c = control {
                let m = ((c.0 + p.x) / 2, (c.1 + p.y) / 2)
                segments.append(.quad(current, c, m))
                current = m
                control = (p.x, p.y)
            } else if !cubic.isEmpty {
                finish((p.x, p.y))
            } else {
                control = (p.x, p.y)
            }
        }
        finish(start)
        return segments
    }

    /// macOS font smoothing ("stem darkening"), which Chromium on macOS rasterises with.
    /// Measured against CoreText (Inter, 6–100px, smoothing on vs off): vertical edges move out by
    /// `amount` = min(0.0158 × pixels per em, 0.3) px on each side, and the glyph grows upward by
    /// 2 × amount with its bottom edge unmoved: the outline swept by the box
    /// [−amount, amount] × [0, 2·amount] (y up).
    public struct StemDarkening: Sendable, Equatable {
        public let amount: Double
        public static let none = StemDarkening(amount: 0)

        public init(amount: Double) { self.amount = max(0, amount) }

        public static func macOS(pixelsPerEm ppem: Double) -> StemDarkening {
            ppem > 0 && ppem.isFinite ? StemDarkening(amount: min(0.0158 * ppem, 0.3)) : .none
        }
    }

    /// The outline as polygons (every point on-curve), quadratics split into chords within
    /// `tolerance` font units.
    static func flatten(_ outline: GlyphOutline, tolerance: Double) -> GlyphOutline {
        var contours: [[GlyphPoint]] = []
        for c in outline.contours {
            var poly: [GlyphPoint] = []
            func emit(_ x: Double, _ y: Double) { poly.append(GlyphPoint(x: x, y: y, onCurve: true)) }
            for seg in segments(c) {
                switch seg {
                case .line(_, let p1):
                    emit(p1.0, p1.1)
                case .cubic(let p0, let p1, let p2, let p3):
                    let n = cubicSteps(p0, p1, p2, p3, tolerance: tolerance)
                    for i in 1...n {
                        let p = cubicPoint(p0, p1, p2, p3, Double(i) / Double(n))
                        emit(p.0, p.1)
                    }
                case .quad(let p0, let p1, let p2):
                    let ddx = p0.0 - 2 * p1.0 + p2.0, ddy = p0.1 - 2 * p1.1 + p2.1
                    let dd = (ddx * ddx + ddy * ddy).squareRoot()
                    let n = min(256, max(1, Int((dd / (8 * tolerance)).squareRoot().rounded(.up))))
                    for i in 1...n {
                        let t = Double(i) / Double(n), mt = 1 - t
                        poly.append(GlyphPoint(x: mt * mt * p0.0 + 2 * mt * t * p1.0 + t * t * p2.0,
                                               y: mt * mt * p0.1 + 2 * mt * t * p1.1 + t * t * p2.1, onCurve: true))
                    }
                }
            }
            if !poly.isEmpty { contours.append(poly) }
        }
        return GlyphOutline(contours: contours)
    }

    /// The outline swept by the box [−a, a] × [0, 2a] (font units, y up): each edge moves out
    /// along its normal n by the box's support a·|nx| + 2a·max(ny, 0), and each point to where
    /// its two edges' offset lines meet (capped at sharp corners). Ink is to the right of a
    /// contour's direction in TrueType outlines, to the left when the glyph's total signed area
    /// says the font winds the other way.
    static func dilate(_ outline: GlyphOutline, amount a: Double) -> GlyphOutline {
        var area = 0.0
        for c in outline.contours where c.count > 2 {
            for i in c.indices {
                let p = c[i], q = c[(i + 1) % c.count]
                area += p.x * q.y - q.x * p.y
            }
        }
        let side: Double = area < 0 ? 1 : -1
        func support(_ n: (Double, Double)) -> Double { a * abs(n.0) + 2 * a * max(n.1, 0) }
        var out: [[GlyphPoint]] = []
        for c in outline.contours {
            let n = c.count
            guard n > 2 else { out.append(c); continue }
            var moved = c
            for i in 0..<n {
                let p = c[i]
                var prev = c[(i + n - 1) % n], k = 2
                while prev.x == p.x && prev.y == p.y && k <= n { prev = c[(i + n - k) % n]; k += 1 }
                var next = c[(i + 1) % n]
                k = 2
                while next.x == p.x && next.y == p.y && k <= n { next = c[(i + k) % n]; k += 1 }
                func unit(_ dx: Double, _ dy: Double) -> (Double, Double)? {
                    let l = (dx * dx + dy * dy).squareRoot()
                    return l > 0 ? (dx / l, dy / l) : nil
                }
                guard let d1 = unit(p.x - prev.x, p.y - prev.y), let d2 = unit(next.x - p.x, next.y - p.y) else { continue }
                // Outward (away from the ink) normals of the incoming and outgoing edges.
                let n1 = (-d1.1 * side, d1.0 * side), n2 = (-d2.1 * side, d2.0 * side)
                let s1 = support(n1), s2 = support(n2)
                // v·n1 = s1, v·n2 = s2.
                let det = n1.0 * n2.1 - n1.1 * n2.0
                var v: (Double, Double)
                if abs(det) < 0.05 {
                    // (Nearly) collinear edges: the average offset along the average normal.
                    let m = unit(n1.0 + n2.0, n1.1 + n2.1) ?? n1
                    let s = (s1 + s2) / 2
                    v = (m.0 * s, m.1 * s)
                } else {
                    v = ((s1 * n2.1 - s2 * n1.1) / det, (n1.0 * s2 - n2.0 * s1) / det)
                }
                let length = (v.0 * v.0 + v.1 * v.1).squareRoot(), cap = 4 * a
                if length > cap { v = (v.0 * cap / length, v.1 * cap / length) }
                moved[i].x = p.x + v.0
                moved[i].y = p.y + v.1
            }
            out.append(moved)
        }
        return GlyphOutline(contours: out)
    }
}

/// Chords needed to keep a cubic within its flatness: n chords deviate from the curve by at most
/// max|B''| / (8n²), and |B''| ≤ 6·max(|p0 − 2p1 + p2|, |p1 − 2p2 + p3|). `Accumulator.quad`
/// allows quadratics 2 × `tolerance` (its rule, calibrated against CoreText, counts |p0 − 2p1 + p2|
/// where |B''| is twice that), and cubics get the same 2 × `tolerance`.
func cubicSteps(_ p0: (Double, Double), _ p1: (Double, Double), _ p2: (Double, Double), _ p3: (Double, Double),
                tolerance: Double) -> Int {
    let ax = p0.0 - 2 * p1.0 + p2.0, ay = p0.1 - 2 * p1.1 + p2.1
    let bx = p1.0 - 2 * p2.0 + p3.0, by = p1.1 - 2 * p2.1 + p3.1
    let dd = max((ax * ax + ay * ay).squareRoot(), (bx * bx + by * by).squareRoot())
    let n = (3 * dd / (8 * tolerance)).squareRoot().rounded(.up)
    return n.isFinite ? min(256, max(1, Int(n))) : 1
}

func cubicPoint(_ p0: (Double, Double), _ p1: (Double, Double), _ p2: (Double, Double), _ p3: (Double, Double),
                _ t: Double) -> (Double, Double) {
    let mt = 1 - t
    let a = mt * mt * mt, b = 3 * mt * mt * t, c = 3 * mt * t * t, d = t * t * t
    return (a * p0.0 + b * p1.0 + c * p2.0 + d * p3.0, a * p0.1 + b * p1.1 + c * p2.1 + d * p3.1)
}

/// Signed-area accumulation buffer.
struct Accumulator {
    /// Largest distance, in pixels, between a curve and the chords it is drawn with.
    let tolerance: Double
    let width: Int
    let height: Int
    var cells: [Float]

    init(width: Int, height: Int, tolerance: Double) {
        self.tolerance = tolerance
        self.width = width
        self.height = height
        cells = [Float](repeating: 0, count: width * height + 1)
    }

    mutating func quad(_ p0: (Double, Double), _ p1: (Double, Double), _ p2: (Double, Double)) {
        // A quadratic split into n chords deviates from them by at most |p0 - 2p1 + p2| / (8n²):
        // keep that under `tolerance` pixels.
        let ddx = p0.0 - 2 * p1.0 + p2.0, ddy = p0.1 - 2 * p1.1 + p2.1
        let dd = (ddx * ddx + ddy * ddy).squareRoot()
        let n = min(256, max(1, Int((dd / (8 * tolerance)).squareRoot().rounded(.up))))
        if n == 1 {
            line(p0, p2)
            return
        }
        var prev = p0
        for i in 1...n {
            let t = Double(i) / Double(n), mt = 1 - t
            let p = (mt * mt * p0.0 + 2 * mt * t * p1.0 + t * t * p2.0, mt * mt * p0.1 + 2 * mt * t * p1.1 + t * t * p2.1)
            line(prev, p)
            prev = p
        }
    }

    mutating func cubic(_ p0: (Double, Double), _ p1: (Double, Double), _ p2: (Double, Double), _ p3: (Double, Double)) {
        let n = cubicSteps(p0, p1, p2, p3, tolerance: tolerance)
        var prev = p0
        for i in 1...n {
            let p = cubicPoint(p0, p1, p2, p3, Double(i) / Double(n))
            line(prev, p)
            prev = p
        }
    }

    /// Deposits the signed area of the segment p0→p1 (font-rs draw_line).
    mutating func line(_ p0: (Double, Double), _ p1: (Double, Double)) {
        if p0.1 == p1.1 { return }
        let (dir, a, b): (Float, (Double, Double), (Double, Double)) = p0.1 < p1.1 ? (1, p0, p1) : (-1, p1, p0)
        let dxdy = (b.0 - a.0) / (b.1 - a.1)
        var x = a.0
        let y0 = max(0, Int(a.1.rounded(.down)))
        if a.1 < 0 { x -= a.1 * dxdy }
        let yEnd = min(height, Int(b.1.rounded(.up)))
        guard y0 < yEnd else { return }
        for y in y0..<yEnd {
            let row = y * width
            let dy = min(Double(y + 1), b.1) - max(Double(y), a.1)
            let xnext = x + dxdy * dy
            let d = Float(dy) * dir
            let (x0, x1) = x < xnext ? (x, xnext) : (xnext, x)
            let x0floor = x0.rounded(.down)
            let x0i = Int(x0floor)
            let x1ceil = x1.rounded(.up)
            let x1i = Int(x1ceil)
            if x1i <= x0i + 1 {
                let xmf = Float(0.5 * (x + xnext) - x0floor)
                add(row + x0i, d - d * xmf)
                add(row + x0i + 1, d * xmf)
            } else {
                let s = Float(1 / (x1 - x0))
                let x0f = Float(x0 - x0floor)
                let a0 = 0.5 * s * (1 - x0f) * (1 - x0f)
                let x1f = Float(x1 - x1ceil + 1)
                let am = 0.5 * s * x1f * x1f
                add(row + x0i, d * a0)
                if x1i == x0i + 2 {
                    add(row + x0i + 1, d * (1 - a0 - am))
                } else {
                    let a1 = s * (1.5 - x0f)
                    add(row + x0i + 1, d * (a1 - a0))
                    for xi in (x0i + 2)..<(x1i - 1) { add(row + xi, d * s) }
                    let a2 = a1 + Float(x1i - x0i - 3) * s
                    add(row + x1i - 1, d * (1 - a2 - am))
                }
                add(row + x1i, d * am)
            }
            x = xnext
        }
    }

    @inline(__always) mutating func add(_ i: Int, _ v: Float) {
        if i >= 0 && i < cells.count { cells[i] += v }
    }

    func resolve() -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * height)
        var sum: Float = 0
        for i in 0..<(width * height) {
            // One running sum over the whole buffer (closed contours cancel within each row;
            // the mask has a spare column, so a deposit past a row's last pixel is zero-sum).
            sum += cells[i]
            out[i] = UInt8(min(255, (min(abs(sum), 1) * 255).rounded()))
        }
        return out
    }
}
