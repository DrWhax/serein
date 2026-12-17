#if canImport(CoreText)
import CoreText
import SwiftUI

/// Centred caption text clamped to `maxLines` (`line-clamp-N text-center wrap-break-word`):
/// words wrap, an over-long word breaks anywhere, and the last visible line ends in "…" when
/// text remains.
struct LineClampText: View {
    let string: String
    let style: CSSTextStyle
    let maxLines: Int
    @Environment(\.colorScheme) var scheme
    @Environment(\.cssTextColor) var color

    init(_ string: String, style: CSSTextStyle, maxLines: Int) {
        self.string = string
        self.style = style
        self.maxLines = maxLines
    }

    var body: some View {
        let rgba = color.value(for: scheme)
        LineClampFrame(string: string, style: style, maxLines: maxLines) {
            Canvas(opaque: false, rendersAsynchronously: false) { context, size in
                let layout = LineClampLayout.make(string, style, maxLines: maxLines, width: size.width)
                context.withCGContext { cg in
                    layout.draw(in: cg, width: size.width, color: CGColor(srgbRed: rgba.r, green: rgba.g, blue: rgba.b, alpha: rgba.a))
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel(string)
    }
}

struct LineClampLayout {
    var lines: [TextLine]
    /// Widths used to centre each line: a "…" appended to a line that has room for it
    /// hangs past the centred content, as in Chromium.
    var widths: [CGFloat]
    var ascent: CGFloat
    var descent: CGFloat
    var lineHeight: CGFloat
    var height: CGFloat { CGFloat(lines.count) * lineHeight }

    static func attributes(_ font: CTFont, _ style: CSSTextStyle) -> StyledString.Attributes {
        [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTKernAttributeName as String): style.letterSpacing,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
    }

    /// The width without trailing white space.
    static func width(_ line: TextLine, _ units: [UInt16]) -> CGFloat {
        if case .coreText(let l) = line { return CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil)) - CGFloat(CTLineGetTrailingWhitespaceWidth(l)) }
        return line.typographicWidth - CSSTextLayout.hangingWidth(line, units)
    }

    /// One unbroken line of `text`.
    static func single(_ text: String, _ attrs: StyledString.Attributes, swift: Bool) -> TextLine {
        let styled = StyledString(text, attributes: attrs)
        if swift, let paragraph = SwiftParagraph.make(styled) { return paragraph.line(0..<styled.length) }
        return .coreText(CTLineCreateWithAttributedString(styled.ns))
    }

    static func make(_ string: String, _ style: CSSTextStyle, maxLines: Int, width: CGFloat?,
                     swift useSwift: Bool = SwiftParagraph.enabled) -> LineClampLayout {
        let font = style.ctFont
        let attrs = attributes(font, style)
        let styled = StyledString(string, attributes: attrs)
        let units = Array(string.utf16)
        let length = units.count
        let paragraph = useSwift ? SwiftParagraph.make(styled) : nil
        let typesetter = paragraph == nil ? CTTypesetterCreateWithAttributedString(styled.ns) : nil
        let swift = paragraph != nil
        func suggestBreak(_ start: Int, _ width: CGFloat) -> Int {
            if let paragraph { return paragraph.typesetter.suggestLineBreak(start, width: Double(width) + 0.01) }
            return CTTypesetterSuggestLineBreak(typesetter!, start, Double(width) + 0.01)
        }
        func line(_ r: Range<Int>) -> TextLine {
            if let paragraph { return paragraph.line(r) }
            return .coreText(CTTypesetterCreateLine(typesetter!, CFRange(location: r.lowerBound, length: r.count)))
        }
        var lines: [TextLine] = []
        var widths: [CGFloat] = []
        var start = 0
        while start < length && lines.count < maxLines {
            let count = width.map { suggestBreak(start, $0) } ?? (length - start)
            let n = max(1, count)
            let isLast = lines.count == maxLines - 1 && start + n < length
            if isLast, let width {
                let text = String(decoding: units[start..<(start + n)], as: UTF16.self).trimmingCharacters(in: .whitespaces)
                let textUnits = Array(text.utf16)
                let withEllipsis = single(text + "\u{2026}", attrs, swift: swift)
                let plain = single(text, attrs, swift: swift)
                if Self.width(withEllipsis, textUnits + [0x2026]) <= width + 0.01 {
                    lines.append(withEllipsis)
                    widths.append(Self.width(plain, textUnits))
                } else {
                    // No room for "…" after the line: cut the rest of the text where "…" fits.
                    let rest = styled.substring(start..<length)
                    let restUnits = Array(units[start..<length])
                    let truncated: TextLine
                    if let restParagraph = swift ? SwiftParagraph.make(rest) : nil,
                       case .swift(let ellipsis, _) = single("\u{2026}", attrs, swift: true) {
                        truncated = .swift(restParagraph.typesetter.truncatedLine(0..<rest.length, width: Double(width), ellipsis: ellipsis), restParagraph)
                    } else {
                        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "\u{2026}", attributes: attrs))
                        truncated = CTLineCreateTruncatedLine(CTLineCreateWithAttributedString(rest.ns), Double(width), .end, ellipsis).map { .coreText($0) } ?? plain
                    }
                    lines.append(truncated)
                    widths.append(Self.width(truncated, restUnits))
                }
            } else {
                let l = line(start..<(start + n))
                lines.append(l)
                widths.append(Self.width(l, units))
            }
            start += n
        }
        return LineClampLayout(lines: lines, widths: widths, ascent: CTFontGetAscent(font), descent: CTFontGetDescent(font),
                               lineHeight: style.lineHeight)
    }

    func draw(in context: CGContext, width: CGFloat, color: CGColor) {
        context.setFillColor(color)
        context.textMatrix = .identity
        let halfLeading = (lineHeight - (ascent + descent)) / 2
        for (i, line) in lines.enumerated() {
            let baseline = CGFloat(i) * lineHeight + halfLeading + ascent
            context.saveGState()
            context.translateBy(x: (width - widths[i]) / 2, y: baseline)
            context.scaleBy(x: 1, y: -1)
            context.textPosition = .zero
            CSSTextLayout.drawLine(line, context: context, color: color)
            context.restoreGState()
        }
    }
}

struct LineClampFrame: Layout {
    let string: String
    let style: CSSTextStyle
    let maxLines: Int

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let layout = LineClampLayout.make(string, style, maxLines: maxLines, width: proposal.width)
        return CGSize(width: proposal.width ?? (layout.widths.max() ?? 0), height: layout.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for s in subviews { s.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }
}
#endif
