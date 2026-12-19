// Typography stand-ins for CoreText metrics outside CSSText: avatar text ink bounds and
// advances (AvatarTextMetrics) and the clamp layout's line widths (LineClampText).

#if canImport(CoreText)
import CodecCore
import CoreText
import Foundation
import SwiftUI
import Testing
@testable import SignalUI
import Typography

@Suite struct SwiftTextMetricsTests {
    /// Fallback faces follow the span's weight as CoreText's do (FallbackFaces.swift, from
    /// Tools/gen-fallback-faces.py), and the table still matches this macOS's CoreText.
    /// In a process of its own: when other suites use CoreText at the same time, it sometimes
    /// settles on another font for a script (kana at 500), for as long as the process lives.
    @Test func fallbackFacesFollowWeight() async {
        await #expect(processExitsWith: .success) {
            AxoFonts.register()
            let cascade = ["SignalEmojiLarge", "SignalEmojiSmall", ".AppleSystemUIFont", "HelveticaNeue", "Helvetica", "ArialMT"]
            let samples: [Script: String] = [.armn: "Ճ", .mymr: "က", .kana: "ア", .deva: "क", .hang: "한", .knda: "ಕ", .taml: "க"]
            for (weight, name) in [(400, "Inter-Regular"), (500, "Inter-Medium"), (600, "Inter-SemiBold"), (700, "Inter-Bold")] {
                let attributes: [CFString: Any] = [kCTFontNameAttribute: name,
                                                   kCTFontCascadeListAttribute: cascade.map { CTFontDescriptorCreateWithNameAndSize($0 as CFString, 14) }]
                let base = CTFontCreateWithFontDescriptor(CTFontDescriptorCreateWithAttributes(attributes as CFDictionary), 14, nil)
                for (script, text) in samples {
                    let ct = CTFontCreateForString(base, text as CFString, CFRange(location: 0, length: (text as NSString).length))
                    let expected = CTFontCopyPostScriptName(ct) as String
                    #expect(SwiftFonts.weightedFallbacks[script]?[weight]?.postScriptName == expected, "\(script) \(weight): regenerate FallbackFaces.swift")
                    let ours = SwiftFonts.systemFallback(Array(text.unicodeScalars), script, false, weight: weight)
                    #expect(ours?.postScriptName == expected, "\(script) \(weight): \(ours?.postScriptName ?? "nil") vs \(expected)")
                }
            }
            // Without a table entry: the file's face nearest the weight, not its first (Black).
            #expect(SwiftFonts.nearestFace("/System/Library/Fonts/NotoSansArmenian.ttc", weight: 400)?.postScriptName == "NotoSansArmenian-Regular")
            #expect(SwiftFonts.nearestFace("/System/Library/Fonts/NotoSansArmenian.ttc", weight: 650)?.postScriptName == "NotoSansArmenian-Bold")
        }
    }

    static let samples = ["AB", "JD", "g", "Wj", "😀", "😀A", "Ω", "ÅÉ"]

    @Test(arguments: [12.0, 28.0, 40.0])
    func avatarInkBoundsMatchCoreText(size: Double) throws {
        AxoFonts.register()
        let font = CTFontCreateWithName("Inter-Regular" as CFString, CGFloat(size), nil)
        for text in Self.samples {
            let styled = StyledString(text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            let paragraph = try #require(SwiftParagraph.make(styled))
            let line = paragraph.typesetter.line(0..<styled.length)
            let ours = CSSTextLayout.inkBounds(line, units: paragraph.typesetter.units)
            let ct = CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(styled.ns), .useGlyphPathBounds)
            let advance = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(styled.ns), nil, nil, nil)
            #expect(abs(line.width - advance) < 0.01, "\(text) @\(size): advance \(line.width) vs \(advance)")
            // CoreText's path bounds are flattened curves; ours are the control-point hull.
            let tolerance = max(0.5, size * 0.02)
            #expect(abs(ours.width - ct.width) < tolerance && abs(ours.height - ct.height) < tolerance,
                    "\(text) @\(size): \(ours) vs \(ct)")
        }
    }

    @Test func lineClampMatchesCoreText() throws {
        AxoFonts.register()
        let style = CSSTextStyle(fontName: AxoFonts.interName(weight: 400), size: 12, lineHeight: 16, letterSpacing: 0.1)
        let texts = ["Call link", "A rather long caption that will wrap onto several lines and then be clamped",
                     "Supercalifragilisticexpialidocious-and-then-some", "שלום עולם and more words here"]
        // No emoji: CTTypesetterSuggestLineBreak and CTLineGetTrailingWhitespaceWidth measure
        // Apple Color Emoji at its nominal size, not the enlarged one CoreText draws (and Chromium
        // lays out); Typography uses the drawn advance throughout.
        for text in texts {
            for width in [40.0, 64.0, 120.0] {
                let ct = LineClampLayout.make(text, style, maxLines: 2, width: width, swift: false)
                let ours = LineClampLayout.make(text, style, maxLines: 2, width: width, swift: true)
                #expect(ours.lines.allSatisfy { if case .swift = $0 { true } else { false } })
                #expect(ours.lines.map(\.stringRange.location) == ct.lines.map(\.stringRange.location), "\(text) @\(width)")
                for (a, b) in zip(ours.widths, ct.widths) {
                    #expect(abs(a - b) < 0.05, "\(text) @\(width): \(ours.widths) vs \(ct.widths)")
                }
            }
        }
    }

    @Test func inlineFlowMatchesCoreText() throws {
        AxoFonts.register()
        let style = CSSTextStyle(fontName: AxoFonts.interName(weight: 400), size: 13, lineHeight: 18)
        let pieces: [AxoInlinePiece] = [.text("Alice changed the group name to "), .styled("Weekend plans", weight: 600, color: nil),
                                        .text(" and "), .action("Learn more", id: 7), .text(" afterwards")]
        for width in [120.0, 200.0, 400.0] {
            for maxLines in [nil, 2] as [Int?] {
                let ct = AxoInlineFlowLayout.make(pieces, style, maxWidth: width, maxLines: maxLines, rtl: false, swift: false)
                let ours = AxoInlineFlowLayout.make(pieces, style, maxWidth: width, maxLines: maxLines, rtl: false, swift: true)
                #expect(ours.ranges.map(\.location) == ct.ranges.map(\.location), "@\(width) clamp \(maxLines as Any)")
                for (a, b) in zip(ours.widths, ct.widths) { #expect(abs(a - b) < 0.05, "@\(width): \(ours.widths) vs \(ct.widths)") }
                // The action is found at the same points on both paths.
                for (i, _) in ct.lines.enumerated() {
                    for x in stride(from: 1.0, to: width, by: 7) {
                        let point = CGPoint(x: x, y: (CGFloat(i) + 0.5) * style.lineHeight)
                        #expect(ours.action(at: point, width: width, alignment: .start, rtl: false)
                                == ct.action(at: point, width: width, alignment: .start, rtl: false), "@\(width) line \(i) x \(x)")
                    }
                }
            }
        }
    }

    @MainActor @Test func emojiDrawingMatchesCoreText() throws {
        AxoFonts.register()
        func render(_ swift: Bool) throws -> PixelBuffer {
            let view = Canvas { context, _ in
                context.withCGContext { cg in
                    let font = CTFontCreateWithName("SignalEmojiLarge" as CFString, 20, nil)
                    cg.translateBy(x: 4, y: 28)
                    cg.scaleBy(x: 1, y: -1)
                    CSSTextLayout.drawEmoji("😹", left: 0, shift: 0, font: font, snap: .cssPixel, canvasOrigin: .zero, context: cg, swift: swift)
                }
            }.frame(width: 40, height: 40)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            return try Snapshot.rgba(try #require(renderer.cgImage))
        }
        let a = try render(false), b = try render(true)
        func box(_ p: PixelBuffer) -> [Int] {
            var r = [999, -1, 999, -1]
            for y in 0..<p.height { for x in 0..<p.width where p.rgba[(y * p.width + x) * 4 + 3] > 40 {
                r = [min(r[0], x), max(r[1], x), min(r[2], y), max(r[3], y)]
            } }
            return r
        }
        #expect(box(a) == box(b), "ink box: CoreText \(box(a)), Typography \(box(b))")
        // Premultiplied (rgba() un-premultiplies, which magnifies faint edge pixels).
        func pre(_ p: PixelBuffer) -> [Int] {
            stride(from: 0, to: p.rgba.count, by: 4).flatMap { i in
                let alpha = Int(p.rgba[i + 3])
                return [0, 1, 2].map { Int(p.rgba[i + $0]) * alpha / 255 } + [alpha]
            }
        }
        let deltas = zip(pre(a), pre(b)).map { abs($0 - $1) }
        // Same strike, same placement; edge pixels differ slightly (CoreText's own PNG decode
        // and compositing against Serein's PNGDecoder, measured at most 29 of 255).
        let differing = deltas.filter { $0 > 32 }.count
        #expect(differing == 0, "\(differing) channels differ by more than 32 (max \(deltas.max() ?? 0)) of \(deltas.count)")
    }
}
#endif
