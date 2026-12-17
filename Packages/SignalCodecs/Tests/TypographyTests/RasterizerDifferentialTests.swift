// The Swift rasterizer against CoreText (Chromium on macOS rasterises glyphs with CoreText):
// the same glyph, size and subpixel origin, compared pixel by pixel.

#if canImport(CoreText)
import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import Typography

enum CoreTextOracle {
    /// Renders `glyph` of the font file at `size` px into a w×h grayscale mask with the origin at (ox, oy) (y down).
    static func render(fontURL: URL, glyph: UInt16, size: Double, width: Int, height: Int, originX: Double, originY: Double,
                       smoothing: Bool) -> [UInt8] {
        let descriptors = CTFontManagerCreateFontDescriptorsFromURL(fontURL as CFURL) as! [CTFontDescriptor]
        let font = CTFontCreateWithFontDescriptor(descriptors[0], size, nil)
        var pixels = [UInt8](repeating: 0, count: width * height)
        let space = CGColorSpaceCreateDeviceGray()
        unsafe pixels.withUnsafeMutableBytes { raw in
            let ctx = unsafe CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                       space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(smoothing)
            ctx.setShouldSmoothFonts(smoothing)
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)
            ctx.setAllowsFontSubpixelQuantization(false)
            ctx.setShouldSubpixelQuantizeFonts(false)
            ctx.setFillColor(gray: 1, alpha: 1)
            var g = [CGGlyph(glyph)]
            var p = [CGPoint(x: originX, y: Double(height) - originY)]
            unsafe CTFontDrawGlyphs(font, &g, &p, 1, ctx)
        }
        return pixels
    }
}

@Suite struct RasterizerDifferentialTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let text: String
        let size: Double
        var testDescription: String { "\(text) @\(size)px" }
    }

    static let cases: [Case] = ["a", "g", "@", "W", "é", "%", "ß", "Q", "&", "s"].flatMap { t in [10, 14, 20, 28, 48].map { Case(text: t, size: $0) } }

    @Test(arguments: cases)
    func matchesCoreText(_ c: Case) throws {
        let font = try Fonts.load("Inter-Regular.ttf")
        let url = Fonts.directory.appendingPathComponent("Inter-Regular.ttf")
        let glyph = Shaper.shape(font, ShapingRequest(c.text))[0].glyph
        let scale = c.size / Double(font.unitsPerEm)
        let w = Int(c.size * 2) + 8, h = Int(c.size * 2) + 8
        let ox = 4.25, oy = Double(h) - c.size * 0.6
        let ours = GlyphRasterizer.rasterize(try font.outline(glyph), scale: scale, originX: ox - ox.rounded(.down), originY: oy - oy.rounded(.down),
                                              darkening: .macOS(pixelsPerEm: c.size))
        var mine = [UInt8](repeating: 0, count: w * h)
        for y in 0..<ours.height {
            for x in 0..<ours.width {
                let X = Int(ox.rounded(.down)) + ours.left + x, Y = Int(oy.rounded(.down)) + ours.top + y
                if X >= 0, X < w, Y >= 0, Y < h { mine[Y * w + X] = ours.alpha[y * ours.width + x] }
            }
        }
        let reference = CoreTextOracle.render(fontURL: url, glyph: glyph, size: c.size, width: w, height: h, originX: ox, originY: oy, smoothing: true)
        var sum = 0, maxDiff = 0, ink = 0
        for i in 0..<(w * h) {
            let d = abs(Int(mine[i]) - Int(reference[i]))
            sum += d
            maxDiff = max(maxDiff, d)
            ink += Int(reference[i])
        }
        // Relative error in total ink, and the worst pixel.
        let relative = Double(sum) / Double(max(ink, 1))
        print("RASTER \(c.testDescription) relErr=\((relative * 10000).rounded() / 10000) maxDiff=\(maxDiff)")
        #expect(relative < 0.03, "ink difference \(relative)")
    }
}
#endif
