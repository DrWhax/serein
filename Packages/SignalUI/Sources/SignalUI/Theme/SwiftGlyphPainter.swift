// Stage 0 spike of the pure-Swift text stack (SignalCodecs/Typography): paints CoreText-laid-out
// runs in bundled fonts with Serein's own shaper and rasteriser instead of CTRunDraw.
//
// Enabled with SEREIN_SWIFT_TEXT=1 (off by default). A run is painted by Typography only when
// its font is a bundled glyf font and the Swift shaper reproduces CoreText's glyph count and
// run width; otherwise it falls back to CTRunDraw (counted, so the spike can report coverage).
// Glyph placement follows Skia on macOS: x on quarter device pixels, the baseline on whole
// device pixels.

#if canImport(CoreText)
import CoreText
import CoreGraphics
import CoreImage
import Foundation
import Synchronization
import Typography

enum SwiftGlyphPainter {
    static let enabled = ProcessInfo.processInfo.environment["SEREIN_SWIFT_TEXT"] == "1"
    static let reportStats = ProcessInfo.processInfo.environment["SEREIN_SWIFT_TEXT_STATS"] == "1"

    static func count(_ update: (inout Stats) -> Void) {
        let s = stats.withLock { s in
            update(&s)
            return s
        }
        let total = s.painted + s.fallbackFont + s.fallbackMismatch
        if reportStats, total % 200 == 0 {
            print("SWIFTTEXT painted=\(s.painted) fallbackFont=\(s.fallbackFont) fallbackMismatch=\(s.fallbackMismatch)")
        }
    }

    struct Stats: Sendable {
        var painted = 0
        var fallbackFont = 0
        var fallbackMismatch = 0
    }
    static let stats = Mutex(Stats())

    private static let fonts = Mutex<[String: OpenTypeFont?]>([:])

    static func font(postScriptName name: String) -> OpenTypeFont? {
        fonts.withLock { cache in
            if let f = cache[name] { return f }
            var loaded: OpenTypeFont?
            if let url = Bundle.module.url(forResource: name, withExtension: "ttf", subdirectory: "Fonts"),
               let data = try? Data(contentsOf: url) {
                loaded = try? OpenTypeFont(bytes: [UInt8](data))
                if loaded?.hasColorBitmaps == true || loaded?.hasTable("glyf") != true { loaded = nil }
            }
            cache[name] = loaded
            return loaded
        }
    }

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

    /// Paints `run` (in a context at the line's origin, y up) and returns true, or returns false
    /// when the caller should draw it with CoreText.
    static func paint(_ run: CTRun, line: CTLine, text: [UInt16], font ctFont: CTFont, color: CGColor, context: CGContext) -> Bool {
        let name = CTFontCopyPostScriptName(ctFont) as String
        guard let font = font(postScriptName: name), (CTFontCopyVariation(ctFont) as? [AnyHashable: Any])?.isEmpty ?? true else {
            count { $0.fallbackFont += 1 }
            return false
        }
        let range = CTRunGetStringRange(run)
        guard range.location >= 0, range.location + range.length <= text.count else { return false }
        let string = String(decoding: text[range.location..<(range.location + range.length)], as: UTF16.self)
        let attributes = CTRunGetAttributes(run) as NSDictionary
        let tracking = (attributes[kCTTrackingAttributeName] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
        let kern = (attributes[kCTKernAttributeName] as? NSNumber).map { CGFloat($0.doubleValue) }
        var features: [FontTag: Int] = [:]
        for setting in (CTFontCopyFeatureSettings(ctFont) as? [[String: Any]]) ?? [] {
            if let tag = setting[kCTFontOpenTypeFeatureTag as String] as? String, let value = setting[kCTFontOpenTypeFeatureValue as String] as? NSNumber {
                features[FontTag(tag)] = value.intValue
            }
        }
        let shaped = Shaper.shape(font, ShapingRequest(string, features: features))
        let size = Double(CTFontGetSize(ctFont))
        let scale = size / Double(font.unitsPerEm)

        // Positions in line space (points, y up), letter-spacing after each cluster.
        var x = Double(CTLineGetOffsetForStringIndex(line, range.location, nil))
        let runStart = x
        var placed: [(glyph: UInt16, x: Double, y: Double)] = []
        for (i, g) in shaped.enumerated() {
            placed.append((g.glyph, x + Double(g.xOffset) * scale, Double(g.yOffset) * scale))
            x += Double(g.xAdvance) * scale
            let clusterEnds = i + 1 == shaped.count || shaped[i + 1].cluster != g.cluster
            if clusterEnds { x += Double(kern ?? tracking) }
        }
        let width = Double(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil))
        guard CTRunGetGlyphCount(run) == shaped.count, abs((x - runStart) - width) < 0.05 else {
            count { $0.fallbackMismatch += 1 }
            return false
        }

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
        count { $0.painted += 1 }
        return true
    }
}
#endif
