// Typesetter against CoreText's CTTypesetter / CTLine: break points, line widths and caret
// offsets for the same text, fonts and widths.

#if canImport(CoreText)
import CoreText
import Foundation
import Testing
@testable import Typography

@Suite struct TypesetterTests {
    /// Word-by-word shaping (the word cache) gives the whole run's glyphs wherever a plan says
    /// it separates at spaces. Inter does not: a `calt` chain rule has the space in its
    /// backtrack (three glyphs back), so its words depend on the previous word.
    @Test func wordShapingMatchesWholeRuns() throws {
        let inter = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../SignalUI/Sources/SignalUI/Resources/Fonts/Inter-Regular.ttf").standardized.path
        let paths = [inter, "/System/Library/Fonts/SFNS.ttf", "/System/Library/Fonts/Helvetica.ttc", "/System/Library/Fonts/Times.ttc",
                     "/System/Library/Fonts/Supplemental/Georgia.ttf", "/System/Library/Fonts/Hiragino Sans GB.ttc",
                     "/System/Library/Fonts/Supplemental/Zapfino.ttf", "/System/Library/Fonts/Supplemental/Hoefler Text.ttc"]
        let texts = ["Hello world, office affinity — \"fi\" fl ffi 1/2 3⁄4 ->  => != www  T. Va AV To",
                     "Привет, как дела?  Ελληνικά κείμενα", "東京 で 会いましょう 。 明日", "a  b   c ﬁ é é ñ ǅ x"]
        var separable: [String: Bool] = [:]
        for path in paths {
            guard let data = FileManager.default.contents(atPath: path) else { continue }
            let font = try OpenTypeFont(bytes: [UInt8](data))
            for features: [FontTag: Int] in [[:], [FontTag("liga"): 0], [FontTag("smcp"): 1, FontTag("onum"): 1]] {
                for script in [Script.latn, .cyrl, .hani] {
                    let plan = Typesetter.plan(font, script: script, direction: .leftToRight, features: features)
                    if features.isEmpty && script == .latn { separable[(path as NSString).lastPathComponent] = plan.separatesAtSpaces }
                    guard plan.separatesAtSpaces else { continue }
                    for text in texts {
                        let scalars = Array(text.unicodeScalars)
                        var offsets: [Int] = []
                        var at = 0
                        for s in scalars { offsets.append(at); at += UTF16.width(s) }
                        let request = ShapingRequest(scalars: scalars, clusters: offsets, script: script, features: features)
                        #expect(Typesetter.shapeWords(plan, request) == Shaper.shape(plan, request), "\(path) \(features) \(text)")
                        // Again, from the cache.
                        #expect(Typesetter.shapeWords(plan, request) == Shaper.shape(plan, request), "\(path) \(features) \(text)")
                    }
                }
            }
        }
        #expect(separable["Inter-Regular.ttf"] == false)
        #expect(separable["Georgia.ttf"] != false && separable["Hiragino Sans GB.ttc"] != false)
    }

    /// The hard-coded Default_Ignorable_Code_Point set agrees with the stdlib's Unicode data.
    @Test func defaultIgnorablesMatchTheStdlib() {
        for v in UInt32(0)...0x10FFFF {
            guard let s = Unicode.Scalar(v) else { continue }
            #expect(Typesetter.isDefaultIgnorable(v) == s.properties.isDefaultIgnorableCodePoint, "U+\(String(v, radix: 16))")
        }
    }

    static func ctFont(_ name: String, size: Double) throws -> CTFont {
        let data = try Data(contentsOf: Fonts.directory.appendingPathComponent(name)) as CFData
        let descriptor = try #require(CTFontManagerCreateFontDescriptorFromData(data))
        return CTFontCreateWithFontDescriptor(descriptor, size, nil)
    }

    static func systemFont(_ path: String) throws -> (OpenTypeFont, CTFont) {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let font = try OpenTypeFont(bytes: [UInt8](data))
        let descriptor = try #require(CTFontManagerCreateFontDescriptorFromData(data as CFData))
        return (font, CTFontCreateWithFontDescriptor(descriptor, 16, nil))
    }

    struct Piece {
        let text: String
        let font: OpenTypeFont
        let ct: CTFont
        var tracking: Double = 0
    }

    /// Both typesetters for the same pieces.
    static func make(_ pieces: [Piece], size: Double) -> (Typesetter, CTTypesetter, String) {
        let attributed = NSMutableAttributedString()
        var spans: [TextSpan] = []
        var at = 0
        for p in pieces {
            let ct = CTFontCreateCopyWithAttributes(p.ct, size, nil, nil)
            var attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): ct]
            if p.tracking != 0 { attributes[NSAttributedString.Key(kCTTrackingAttributeName as String)] = p.tracking }
            attributed.append(NSAttributedString(string: p.text, attributes: attributes))
            let n = p.text.utf16.count
            spans.append(TextSpan(range: at..<(at + n), fonts: [p.font], size: size, tracking: p.tracking))
            at += n
        }
        let text = attributed.string
        return (Typesetter(text: text, spans: spans), CTTypesetterCreateWithAttributedString(attributed), text)
    }

    static let paragraphs = [
        "The quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs!",
        "Signal is an independent nonprofit. We’re not tied to any major tech companies, and we can never be acquired by one either.",
        "Supercalifragilisticexpialidocious antidisestablishmentarianism floccinaucinihilipilification",
        "Line one\nLine two is a little longer\n\nAfter a blank line",
        "Numbers 1,234.56 and URLs like https://signal.org/download/ break at slashes",
        "AV To Wa Ty fi fl ffi — “quotes” ‘single’ (parens) [brackets] {braces}",
    ]

    /// Glyph x positions, run by run in visual order (from per-glyph typographic widths:
    /// CoreText's glyph and position getters are pointer APIs).
    static func compareGlyphs(_ line: TypesetLine, _ ctLine: CTLine) {
        var ours: [(Double, Double)] = []
        for run in line.runs {
            for (k, p) in run.positions.enumerated() {
                let next = k + 1 < run.positions.count ? run.positions[k + 1].x : run.x + run.width
                if run.glyphs[k] != 0 || next - p.x != 0 { ours.append((p.x, next - p.x)) }
            }
        }
        var theirs: [(Double, Double)] = []
        var x = 0.0
        for run in (CTLineGetGlyphRuns(ctLine) as? [CTRun]) ?? [] {
            for k in 0..<CTRunGetGlyphCount(run) {
                let w = CTRunGetTypographicBounds(run, CFRange(location: k, length: 1), nil, nil, nil)
                theirs.append((x, w))
                x += w
            }
        }
        theirs.removeAll { t in t.1 == 0 && !ours.contains(where: { o in abs(o.0 - t.0) < 1e-6 && o.1 == 0 }) }
        #expect(ours.count == theirs.count, "glyph count \(ours.count) vs \(theirs.count)")
        for (a, b) in zip(ours, theirs) { #expect(abs(a.0 - b.0) < 0.05 && abs(a.1 - b.1) < 0.05, "glyph at \(a) vs \(b)") }
    }

    @Test func latinBreaksWidthsAndCarets() throws {
        let inter = try Fonts.load("Inter-Regular.ttf")
        let ct = try Self.ctFont("Inter-Regular.ttf", size: 16)
        for tracking in [0.0, 0.5] {
            for text in Self.paragraphs {
                let (ours, theirs, _) = Self.make([Piece(text: text, font: inter, ct: ct, tracking: tracking)], size: 14)
                for width in [60.0, 120.0, 200.0, 333.0, 1000.0] {
                    var start = 0
                    while start < ours.units.count {
                        let a = ours.suggestLineBreak(start, width: width)
                        let b = CTTypesetterSuggestLineBreak(theirs, start, width)
                        if tracking == 0 { #expect(a == b, "break at \(start) width \(width) tracking \(tracking): \(a) vs \(b) in \(text.prefix(30))") }
                        let n = max(1, b)
                        let line = ours.line(start..<(start + n))
                        let ctLine = CTTypesetterCreateLine(theirs, CFRange(location: start, length: n))
                        let ctWidth = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
                        #expect(abs(line.width - ctWidth) < 0.05, "width \(line.width) vs \(ctWidth) for \(start)..<\(start + n)")
                        Self.compareGlyphs(line, ctLine)
                        start += n
                    }
                }
            }
        }
    }

    @Test func truncation() throws {
        let inter = try Fonts.load("Inter-Regular.ttf")
        let ct = try Self.ctFont("Inter-Regular.ttf", size: 16)
        let (ellipsis, ctEllipsis, _) = Self.make([Piece(text: "\u{2026}", font: inter, ct: ct)], size: 14)
        let ellipsisLine = ellipsis.line(0..<1)
        let ctEllipsisLine = CTTypesetterCreateLine(ctEllipsis, CFRange(location: 0, length: 1))
        for text in Self.paragraphs.map({ $0.replacingOccurrences(of: "\n", with: " ") }) {
            let (ours, theirs, _) = Self.make([Piece(text: text, font: inter, ct: ct)], size: 14)
            let n = ours.units.count
            let ctLine = CTTypesetterCreateLine(theirs, CFRange(location: 0, length: n))
            for width in [40.0, 97.5, 150.0, 260.0] {
                let line = ours.truncatedLine(0..<n, width: width, ellipsis: ellipsisLine)
                let ctTruncated = CTLineCreateTruncatedLine(ctLine, width, .end, ctEllipsisLine)
                let ctWidth: Double = ctTruncated.map { CTLineGetTypographicBounds($0, nil, nil, nil) } ?? 0
                #expect(abs(line.width - ctWidth) < 0.05, "truncated \(text.prefix(20)) at \(width): \(line.width) vs \(ctWidth)")
            }
        }
    }

    @Test func bidiCarets() throws {
        let inter = try Fonts.load("Inter-Regular.ttf")
        let ct = try Self.ctFont("Inter-Regular.ttf", size: 16)
        let (hebrew, ctHebrew) = try Self.systemFont("/System/Library/Fonts/Supplemental/Arial.ttf")
        let cases: [[Piece]] = [
            [Piece(text: "Hello ", font: inter, ct: ct), Piece(text: "שלום עולם", font: hebrew, ct: ctHebrew), Piece(text: " world", font: inter, ct: ct)],
            [Piece(text: "שלום", font: hebrew, ct: ctHebrew), Piece(text: " abc 123 ", font: inter, ct: ct), Piece(text: "עולם", font: hebrew, ct: ctHebrew)],
        ]
        for pieces in cases {
            let (ours, theirs, text) = Self.make(pieces, size: 16)
            let n = text.utf16.count
            let line = ours.line(0..<n)
            let ctLine = CTTypesetterCreateLine(theirs, CFRange(location: 0, length: n))
            let ctWidth: Double = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
            #expect(abs(line.width - ctWidth) < 0.05)
            Self.compareGlyphs(line, ctLine)
            // Carets at cluster starts are the glyph positions (Chromium's, not CoreText's,
            // which ignore kerning and centre tracking).
            for run in line.runs {
                for (k, c) in run.clusters.enumerated() where !run.isRightToLeft && (k == 0 || run.clusters[k - 1] != c) {
                    #expect(abs(line.offset(for: c) - run.positions[k].x) < 1e-9)
                }
            }
            // Glyph runs in the same visual order.
            let ctRuns = (CTLineGetGlyphRuns(ctLine) as? [CTRun]) ?? []
            let ourCount: Int = line.runs.reduce(0) { $0 + $1.glyphs.count }
            let ctCount: Int = ctRuns.reduce(0) { $0 + CTRunGetGlyphCount($1) }
            #expect(ourCount == ctCount)
        }
    }

    /// Tracking skips invisible format characters (bidi isolates around mentions), as CoreText does.
    @Test func trackingSkipsInvisibleFormatCharacters() throws {
        let inter = try Fonts.load("Inter-Regular.ttf")
        let ct = try Self.ctFont("Inter-Regular.ttf", size: 14)
        // (Not ZWJ: CoreText moves a cluster ending in a ZWJ the font lacks to another font.)
        for text in ["a\u{2068}@b\u{2069}c", "x\u{200B}y\u{200C}z", "\u{202B}abc\u{202C} d", "xy\u{2060}z\u{FEFF}"] {
            let (ours, theirs, _) = Self.make([Piece(text: text, font: inter, ct: ct, tracking: -0.084)], size: 14)
            let n = text.utf16.count
            let a = ours.line(0..<n).width
            let b = CTLineGetTypographicBounds(CTTypesetterCreateLine(theirs, CFRange(location: 0, length: n)), nil, nil, nil)
            #expect(abs(a - b) < 0.01, "\(text.debugDescription): \(a) vs \(b)")
        }
    }

    /// Arabic letters keep their joining forms when a word is split across spans (shaping context).
    @Test func joiningAcrossSpans() throws {
        let (arial, ct) = try Self.systemFont("/System/Library/Fonts/Supplemental/Arial.ttf")
        for (left, right) in [("\u{062A}\u{062A}\u{0639}", "\u{062C}\u{0651}\u{0628}"), ("\u{0643}", "\u{062B}\u{064A}\u{0631}\u{0629}"),
                              ("\u{0627}\u{0644}\u{0628}", "\u{062A}\u{0627}\u{0639}")] {
            let (ours, theirs, text) = Self.make([Piece(text: left, font: arial, ct: ct), Piece(text: right, font: arial, ct: ct)], size: 14)
            let n = text.utf16.count
            let line = ours.line(0..<n)
            let ctLine = CTTypesetterCreateLine(theirs, CFRange(location: 0, length: n))
            #expect(line.runs.count == 2)
            #expect(abs(line.width - CTLineGetTypographicBounds(ctLine, nil, nil, nil)) < 0.01, "\(text)")
            let joined = Typesetter(text: text, spans: [TextSpan(range: 0..<n, fonts: [arial], size: 14)]).line(0..<n)
            #expect(line.runs.flatMap(\.glyphs).sorted() == joined.runs.flatMap(\.glyphs).sorted(), "\(text)")
        }
    }

    /// In a right-to-left paragraph a line's trailing spaces hang left of x = 0, as in CoreText.
    @Test func rightToLeftTrailingSpaceHangs() throws {
        let (arial, ct) = try Self.systemFont("/System/Library/Fonts/Supplemental/Arial.ttf")
        let text = "\u{0643}\u{0644}\u{0645}\u{0629} \u{062A}\u{062F}\u{0644} abc \u{0639}\u{0644}\u{0649}  \u{0627}"
        let (ours, theirs, _) = Self.make([Piece(text: text, font: arial, ct: ct)], size: 14)
        let n = text.utf16.count - 1  // the line ends after the two spaces
        let line = ours.line(0..<n)
        let ctLine = CTTypesetterCreateLine(theirs, CFRange(location: 0, length: n))
        #expect(abs(line.width - CTLineGetTypographicBounds(ctLine, nil, nil, nil)) < 0.01)
        for i in 0...n {
            let theirs = CTLineGetOffsetForStringIndex(ctLine, i, nil)
            #expect(abs(line.offset(for: i) - theirs) < 0.01, "offset \(i): \(line.offset(for: i)) vs \(theirs)")
        }
    }

    @Test func emptyAndSeparatorOnlyText() throws {
        let inter = try Fonts.load("Inter-Regular.ttf")
        for text in ["", "\n", " ", "\u{2029}\n"] {
            let n = text.utf16.count
            let t = Typesetter(text: text, spans: [TextSpan(range: 0..<n, fonts: [inter], size: 13)])
            let line = t.line(0..<n)
            #expect(line.range == 0..<n)
            let lineEnd = t.suggestLineBreak(0, width: 100)
            #expect(n == 0 ? lineEnd == 0 : (1...n).contains(lineEnd))
        }
    }
}
#endif
