// Glyph painting for Serein's own text stack (SignalCodecs/Typography): outline glyphs as
// coverage masks from Typography's rasteriser, sbix glyphs from their PNG strikes, and glyph
// outlines as paths (underline skip-ink). Glyph placement follows Skia on macOS: x on quarter
// device pixels, the baseline on whole device pixels.

#if canImport(CoreText)
import CoreText
import CoreGraphics
import CoreImage
import Foundation
import ImagePNG
import Synchronization
import Typography

enum SwiftGlyphPainter {
    struct MaskKey: Hashable {
        let font: String
        let glyph: UInt16
        let pixelSize: Double
        let quarter: Int
    }

    private static let ciContext = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let masks = Mutex<[MaskKey: CoverageMask]>([:])

    /// A glyph's coverage at a device pixel size and quarter-pixel x offset.
    static func mask(_ font: OpenTypeFont, name: String, glyph: UInt16, pixelSize: Double, quarter: Int) -> CoverageMask {
        let key = MaskKey(font: name, glyph: glyph, pixelSize: pixelSize, quarter: quarter)
        if let m = masks.withLock({ $0[key] }) { return m }
        let outline = (try? font.outline(glyph)) ?? .empty
        let m = GlyphRasterizer.rasterize(outline, scale: pixelSize / Double(font.unitsPerEm), originX: Double(quarter) / 4,
                                         darkening: .macOS(pixelsPerEm: pixelSize))
        masks.withLock { cache in
            if cache.count > 20000 { cache.removeAll(keepingCapacity: true) }
            cache[key] = m
        }
        return m
    }

    /// A glyph mask's key with the font interned to a number (hashing a name per glyph is costly).
    struct TintKey: Hashable {
        let font: Int32
        let glyph: UInt16
        let quarter: UInt8
        let pixelSize: Double
        /// Premultiplied sRGB colour, 8 bits a channel (r, g, b, a packed).
        let color: UInt32
    }

    /// A tinted glyph image (premultiplied sRGB) and its offsets from the glyph origin
    /// (pixels, y down).
    struct Tinted {
        let image: CGImage
        let left: Int
        let top: Int
    }

    /// Glyphs already tinted, so each glyph is one image draw: a clip-and-fill per glyph costs
    /// SwiftUI's display list several times as much. Empty glyphs are cached as nil.
    private static let tinted = Mutex<[TintKey: Tinted?]>([:])
    private static let fontIDs = Mutex<[String: Int32]>([:])
    /// Atlas width for building new tinted glyphs in one CoreImage conversion.
    static let atlasWidth = 2048

    static func fontID(_ name: String) -> Int32 {
        fontIDs.withLock { ids in
            if let id = ids[name] { return id }
            let id = Int32(ids.count)
            ids[name] = id
            return id
        }
    }

    struct ColorID: Hashable {
        let space: String
        let components: [Double]
    }

    /// Colour conversions to sRGB, memoized (CGColor matching is slow, and a timeline uses
    /// a handful of colours).
    private static let colorKeys = Mutex<[ColorID: UInt32]>([:])

    /// The colour as 8-bit sRGB components (r, g, b, a), packed.
    static func colorKey(_ color: CGColor) -> UInt32? {
        func b(_ v: CGFloat) -> UInt32 { UInt32((max(0, min(1, v)) * 255).rounded()) }
        guard let k = color.components else { return nil }
        if color.colorSpace?.name == CGColorSpace.sRGB, k.count == 4 { return b(k[0]) << 24 | b(k[1]) << 16 | b(k[2]) << 8 | b(k[3]) }
        guard let name = color.colorSpace?.name else { return nil }
        let id = ColorID(space: name as String, components: k.map { Double($0) })
        if let hit = colorKeys.withLock({ $0[id] }) { return hit }
        guard let c = color.converted(to: sRGB, intent: .defaultIntent, options: nil), let k = c.components, k.count >= 4 else { return nil }
        let key = b(k[0]) << 24 | b(k[1]) << 16 | b(k[2]) << 8 | b(k[3])
        colorKeys.withLock { cache in
            if cache.count > 1024 { cache.removeAll() }
            cache[id] = key
        }
        return key
    }

    /// Builds tinted images for `missing` (deduplicated), packing their masks into atlases.
    static func buildTinted(_ missing: [(TintKey, CoverageMask)]) -> [TintKey: Tinted?] {
        var found: [TintKey: Tinted?] = [:]
        var batch: [(TintKey, CoverageMask)] = []
        var width = 0
        func flush() {
            let h = batch.map(\.1.height).max() ?? 0
            let w = width
            defer { batch = []; width = 0 }
            guard w > 0, h > 0 else { return }
            var px = [UInt8](repeating: 0, count: w * h * 4)
            var x = 0
            var rects: [(TintKey, CoverageMask, CGRect)] = []
            for (key, m) in batch {
                let r = (key.color >> 24) & 0xFF, g = (key.color >> 16) & 0xFF, bl = (key.color >> 8) & 0xFF, a = key.color & 0xFF
                for row in 0..<m.height {
                    var o = (row * w + x) * 4
                    var i = row * m.width
                    for _ in 0..<m.width {
                        // Coverage × colour alpha, then premultiplied channels.
                        let cov = (UInt32(m.alpha[i]) * a + 127) / 255
                        px[o] = UInt8((r * cov + 127) / 255)
                        px[o + 1] = UInt8((g * cov + 127) / 255)
                        px[o + 2] = UInt8((bl * cov + 127) / 255)
                        px[o + 3] = UInt8(cov)
                        o += 4
                        i += 1
                    }
                }
                rects.append((key, m, CGRect(x: x, y: 0, width: m.width, height: m.height)))
                x += m.width
            }
            let ci = CIImage(bitmapData: Data(px), bytesPerRow: w * 4, size: CGSize(width: w, height: h), format: .RGBA8, colorSpace: sRGB)
            guard let atlas = ciContext.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: sRGB) else { return }
            for (key, m, rect) in rects {
                if let image = atlas.cropping(to: rect) { found[key] = Tinted(image: image, left: m.left, top: m.top) }
            }
        }
        for (key, m) in missing {
            guard m.width > 0, m.height > 0 else { found[key] = .some(nil); continue }
            if width + m.width > atlasWidth { flush() }
            batch.append((key, m))
            width += m.width
        }
        flush()
        return found
    }

    /// Paints glyphs at line-space positions (points, y up, in a context at the line's origin).
    static func paintGlyphs(_ font: OpenTypeFont, name: String, size: Double, glyphs: [UInt16], positions: [(x: Double, y: Double)],
                            color: CGColor, context: CGContext) {
        let ctm = context.userSpaceToDeviceSpaceTransform
        let pixelScale = max(abs(ctm.a), abs(ctm.d))
        let yUp = ctm.d > 0
        let pixelSize = size * Double(pixelScale)
        guard let colorKey = colorKey(color), colorKey & 0xFF != 0, !glyphs.isEmpty else { return }
        let id = fontID(name)
        // Device placement: x on quarter pixels, the baseline on whole pixels (Skia on macOS).
        var keys: [TintKey] = []
        var origins: [(x: Double, y: Double)] = []
        keys.reserveCapacity(glyphs.count)
        origins.reserveCapacity(glyphs.count)
        for (glyph, p) in zip(glyphs, positions) {
            let device = CGPoint(x: p.x, y: p.y).applying(ctm)
            let qx = (Double(device.x) * 4 + 0.5).rounded(.down) / 4
            let ix = qx.rounded(.down)
            keys.append(TintKey(font: id, glyph: glyph, quarter: UInt8(((qx - ix) * 4).rounded()), pixelSize: pixelSize, color: colorKey))
            origins.append((ix, (Double(device.y) + 0.5).rounded(.down)))
        }
        var images = [Tinted?](repeating: nil, count: keys.count)
        var missing: [Int] = []
        tinted.withLock { cache in
            for (i, k) in keys.enumerated() {
                if let hit = cache[k] { images[i] = hit } else { missing.append(i) }
            }
        }
        if !missing.isEmpty {
            var seen = Set<TintKey>()
            var todo: [(TintKey, CoverageMask)] = []
            for i in missing where seen.insert(keys[i]).inserted {
                let k = keys[i]
                todo.append((k, mask(font, name: name, glyph: k.glyph, pixelSize: pixelSize, quarter: Int(k.quarter))))
            }
            let built = buildTinted(todo)
            for i in missing { images[i] = built[keys[i]] ?? nil }
            tinted.withLock { cache in
                if cache.count > 20000 { cache.removeAll(keepingCapacity: true) }
                for (k, v) in built { cache[k] = v }
            }
        }
        context.saveGState()
        context.concatenate(ctm.inverted())
        context.interpolationQuality = .none
        for (t, o) in zip(images, origins) {
            guard let t else { continue }
            let w = CGFloat(t.image.width), h = CGFloat(t.image.height)
            let left = CGFloat(o.x) + CGFloat(t.left)
            if yUp {
                context.draw(t.image, in: CGRect(x: left, y: CGFloat(o.y) - CGFloat(t.top) - h, width: w, height: h))
            } else {
                let top = CGFloat(o.y) + CGFloat(t.top)
                context.saveGState()
                context.translateBy(x: left, y: top + h)
                context.scaleBy(x: 1, y: -1)
                context.draw(t.image, in: CGRect(x: 0, y: 0, width: w, height: h))
                context.restoreGState()
            }
        }
        context.restoreGState()
    }

    /// sbix glyphs: the PNG of the strike nearest the device size, drawn into the glyph's em box.
    static func paintBitmaps(_ run: TypesetRun, context: CGContext) {
        let ctm = context.userSpaceToDeviceSpaceTransform
        let pixelScale = max(1, abs(ctm.a))
        context.interpolationQuality = .low
        for (g, p) in zip(run.glyphs, run.positions) {
            guard let bitmap = try? run.font.bitmap(g, pixelsPerEm: run.size * Double(pixelScale)), bitmap.ppem > 0,
                  let image = image(bitmap) else { continue }
            let k = run.size / Double(bitmap.ppem)
            let rect = CGRect(x: p.x + Double(bitmap.originX) * k, y: p.y + Double(bitmap.originY) * k,
                              width: Double(image.width) * k, height: Double(image.height) * k)
            context.draw(image, in: rect)
        }
    }

    private static let images = Mutex<[[UInt8]: CGImage]>([:])

    /// A strike's PNG (font data, not text) as an image.
    static func image(_ bitmap: GlyphBitmap) -> CGImage? {
        guard bitmap.graphicType == FontTag("png ") else { return nil }
        if let cached = images.withLock({ $0[bitmap.data] }) { return cached }
        // Serein's own PNG decoder (no Apple media decoders in shipping code), then premultiplied
        // through CoreImage like the media editor's bitmaps.
        guard let decoded = try? PNGDecoder.decode(bitmap.data),
              let image = MediaEditorBitmap.makeCGImage(RGBAImage(decoded.stillImage, scale: 1)) else { return nil }
        images.withLock { cache in
            if cache.count > 2000 { cache.removeAll(keepingCapacity: true) }
            cache[bitmap.data] = image
        }
        return image
    }

    /// An outline as a path in font units (y up).
    static func path(_ outline: GlyphOutline) -> CGPath {
        let path = CGMutablePath()
        for contour in outline.contours where !contour.isEmpty {
            // Start on an on-curve point (or the midpoint of two quadratic controls).
            let n = contour.count
            guard let s = contour.firstIndex(where: \.onCurve) else {
                // All off-curve (TrueType): implied on-curve midpoints between each pair.
                let mid = { (a: GlyphPoint, b: GlyphPoint) in CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
                path.move(to: mid(contour[n - 1], contour[0]))
                for i in 0..<n { path.addQuadCurve(to: mid(contour[i], contour[(i + 1) % n]), control: CGPoint(x: contour[i].x, y: contour[i].y)) }
                path.closeSubpath()
                continue
            }
            path.move(to: CGPoint(x: contour[s].x, y: contour[s].y))
            var i = 1
            while i <= n {
                let p = contour[(s + i) % n]
                let pt = CGPoint(x: p.x, y: p.y)
                if p.onCurve {
                    path.addLine(to: pt)
                    i += 1
                } else if p.cubic {
                    let c2 = contour[(s + i + 1) % n], e = contour[(s + i + 2) % n]
                    path.addCurve(to: CGPoint(x: e.x, y: e.y), control1: pt, control2: CGPoint(x: c2.x, y: c2.y))
                    i += 3
                } else {
                    let q = contour[(s + i + 1) % n]
                    let end = q.onCurve ? CGPoint(x: q.x, y: q.y) : CGPoint(x: (p.x + q.x) / 2, y: (p.y + q.y) / 2)
                    path.addQuadCurve(to: end, control: pt)
                    i += q.onCurve ? 2 : 1
                }
            }
            path.closeSubpath()
        }
        return path
    }
}
#endif
