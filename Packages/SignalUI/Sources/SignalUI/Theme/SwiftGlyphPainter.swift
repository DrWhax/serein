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
    private static let masks = Mutex<[MaskKey: (CoverageMask, CGImage?)]>([:])

    static func mask(_ font: OpenTypeFont, name: String, glyph: UInt16, pixelSize: Double, quarter: Int) -> (CoverageMask, CGImage?) {
        let key = MaskKey(font: name, glyph: glyph, pixelSize: pixelSize, quarter: quarter)
        if let m = masks.withLock({ $0[key] }) { return m }
        let outline = (try? font.outline(glyph)) ?? .empty
        let m = GlyphRasterizer.rasterize(outline, scale: pixelSize / Double(font.unitsPerEm), originX: Double(quarter) / 4,
                                         darkening: .macOS(pixelsPerEm: pixelSize))
        var image: CGImage?
        if m.width > 0, m.height > 0 {
            // A DeviceGray image (no unsafe pointer APIs: through CoreImage, as MediaEditorCanvas does).
            let ci = CIImage(bitmapData: Data(m.alpha), bytesPerRow: m.width, size: CGSize(width: m.width, height: m.height), format: .L8,
                             colorSpace: CGColorSpaceCreateDeviceGray())
            image = ciContext.createCGImage(ci, from: ci.extent, format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        }
        masks.withLock { cache in
            if cache.count > 20000 { cache.removeAll(keepingCapacity: true) }
            cache[key] = (m, image)
        }
        return (m, image)
    }

    /// Paints glyphs at line-space positions (points, y up, in a context at the line's origin).
    static func paintGlyphs(_ font: OpenTypeFont, name: String, size: Double, glyphs: [UInt16], positions: [(x: Double, y: Double)],
                            color: CGColor, context: CGContext) {
        let placed = zip(glyphs, positions).map { (glyph: $0, x: $1.x, y: $1.y) }
        let ctm = context.userSpaceToDeviceSpaceTransform
        let pixelScale = max(abs(ctm.a), abs(ctm.d))
        let yUp = ctm.d > 0
        context.saveGState()
        context.concatenate(ctm.inverted())
        context.setFillColor(color)
        for p in placed {
            let device = CGPoint(x: p.x, y: p.y).applying(ctm)
            let qx = (Double(device.x) * 4 + 0.5).rounded(.down) / 4
            let by = (Double(device.y) + 0.5).rounded(.down)
            let ix = qx.rounded(.down)
            let quarter = Int(((qx - ix) * 4).rounded())
            let (m, image) = mask(font, name: name, glyph: p.glyph, pixelSize: size * Double(pixelScale), quarter: quarter)
            guard let image else { continue }
            let w = CGFloat(m.width), h = CGFloat(m.height)
            let left = CGFloat(ix) + CGFloat(m.left)
            let rect: CGRect
            if yUp {
                rect = CGRect(x: left, y: CGFloat(by) - CGFloat(m.top) - h, width: w, height: h)
                context.saveGState()
                context.clip(to: rect, mask: image)
                context.fill(rect)
                context.restoreGState()
            } else {
                let top = CGFloat(by) + CGFloat(m.top)
                context.saveGState()
                context.translateBy(x: left, y: top + h)
                context.scaleBy(x: 1, y: -1)
                let r = CGRect(x: 0, y: 0, width: w, height: h)
                context.clip(to: r, mask: image)
                context.fill(r)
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
