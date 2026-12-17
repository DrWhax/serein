// Typography stand-ins for CoreText metrics outside CSSText: avatar text ink bounds and
// advances (AvatarTextMetrics) and the clamp layout's line widths (LineClampText).

#if canImport(CoreText)
import CoreText
import Foundation
import Testing
@testable import SignalUI

@Suite struct SwiftTextMetricsTests {
    static let samples = ["AB", "JD", "g", "Wj", "😀", "😀A", "Ω", "ÅÉ"]

    @Test(arguments: [12.0, 28.0, 40.0])
    func avatarInkBoundsMatchCoreText(size: Double) throws {
        AxoFonts.register()
        let font = CTFontCreateWithName("Inter-Regular" as CFString, CGFloat(size), nil)
        for text in Self.samples {
            let styled = StyledString(text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            let paragraph = try #require(SwiftParagraph.make(styled))
            let line = paragraph.typesetter.line(0..<styled.length)
            let ours = CSSTextLayout.inkBounds(line)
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
}
#endif
