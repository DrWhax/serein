// CSSText on Serein's own text stack (SignalCodecs/Typography), the default on macOS
// (SEREIN_SWIFT_TEXT=0 goes back to CoreText): the attacker-controlled string is itemized, shaped, broken into lines and painted in Swift.
// CoreText is still asked for font *files* (by name, never with text) and the styled text's
// attributes stay CoreText attribute keys, so both paths share CSSText's styling code.
//
// Fonts: bundled ones from Resources/Fonts; the style's cascade and Blink-like system fallback
// from fixed files in /System/Library/Fonts (a script → file table, preferring fonts with
// OpenType layout over AAT-only ones). Variation settings (SignalSymbols' wght) select a gvar
// instance. A paragraph whose fonts cannot all be loaded falls back to CoreText as a whole.

#if canImport(CoreText)
import CoreText
import CoreGraphics
import Foundation
import Synchronization
import Typography

/// A laid-out line: CoreText's, or Typography's.
enum TextLine {
    case coreText(CTLine)
    case swift(TypesetLine, SwiftParagraph)

    var stringRange: CFRange {
        switch self {
        case .coreText(let l): CTLineGetStringRange(l)
        case .swift(let l, _): CFRange(location: l.range.lowerBound, length: l.range.count)
        }
    }

    /// CTLineGetTypographicBounds' width.
    var typographicWidth: CGFloat {
        switch self {
        case .coreText(let l): CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil))
        case .swift(let l, _): CGFloat(l.width)
        }
    }

    /// The width without trailing white space (CTLineGetTrailingWhitespaceWidth subtracted).
    var trimmedWidth: CGFloat {
        switch self {
        case .coreText(let l):
            CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil)) - CGFloat(CTLineGetTrailingWhitespaceWidth(l))
        case .swift(let l, let paragraph):
            CGFloat(l.width) - CSSTextLayout.hangingWidth(self, paragraph.typesetter.units)
        }
    }

    /// One unbroken line of `styled`, on Typography when `swift` and its fonts allow.
    static func single(_ styled: StyledString, swift: Bool) -> TextLine {
        if swift, let paragraph = SwiftParagraph.make(styled) { return paragraph.line(0..<styled.length) }
        return .coreText(CTLineCreateWithAttributedString(styled.ns))
    }

    func offset(_ index: Int) -> CGFloat {
        switch self {
        case .coreText(let l): CTLineGetOffsetForStringIndex(l, index, nil)
        case .swift(let l, _): CGFloat(l.offset(for: index))
        }
    }

    func index(at x: CGFloat) -> Int {
        switch self {
        case .coreText(let l): CTLineGetStringIndexForPosition(l, CGPoint(x: x, y: 0))
        case .swift(let l, _): l.index(at: Double(x))
        }
    }
}

extension CSSText {
    /// Sets the language text is shaped in, from the UI locale ("pt-BR" → "pt"), as upstream
    /// sets the page's `lang` (setDocumentLocale).
    public static func setDocumentLanguage(_ locale: String) {
        let primary = locale.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? locale
        SwiftParagraph.language.withLock { $0 = Language(primary) }
    }
}

/// A styled paragraph typeset by Typography, with the attributes behind its span tags.
final class SwiftParagraph {
    let typesetter: Typesetter
    let attributes: [StyledString.Attributes]

    init(typesetter: Typesetter, attributes: [StyledString.Attributes]) {
        self.typesetter = typesetter
        self.attributes = attributes
    }

    /// The page language (upstream's <html lang>: the UI locale's primary subtag), which
    /// Chromium passes to HarfBuzz for language-specific (`locl`) forms.
    static let language = Mutex<Language?>(nil)

    /// On unless SEREIN_SWIFT_TEXT=0 (CoreText, for comparison).
    static let enabledByEnvironment = ProcessInfo.processInfo.environment["SEREIN_SWIFT_TEXT"] != "0"
    /// Overrides the environment for the current task (benchmarks and tests that compare paths).
    @TaskLocal static var override: Bool?
    static var enabled: Bool { override ?? enabledByEnvironment }

    static func number(_ value: Any?) -> Double? {
        if let v = value as? CGFloat { return Double(v) }
        if let v = value as? Double { return v }
        return (value as? NSNumber)?.doubleValue
    }

    /// The paragraph, or nil when one of its fonts is not available to Typography.
    static func make(_ styled: StyledString) -> SwiftParagraph? {
        var spans: [TextSpan] = []
        var attributes: [StyledString.Attributes] = []
        var at = 0
        for segment in styled.segments {
            let a = segment.attributes
            guard let value = a[NSAttributedString.Key(kCTFontAttributeName as String)], CFGetTypeID(value as CFTypeRef) == CTFontGetTypeID(),
                  let face = SwiftFonts.face(value as! CTFont) else { return nil }
            spans.append(TextSpan(range: at..<(at + segment.length), fonts: face.fonts, size: face.size, features: face.features,
                                  tracking: number(a[NSAttributedString.Key(kCTTrackingAttributeName as String)]) ?? 0,
                                  kern: number(a[NSAttributedString.Key(kCTKernAttributeName as String)]),
                                  baselineOffset: number(a[NSAttributedString.Key(kCTBaselineOffsetAttributeName as String)]) ?? 0,
                                  tag: attributes.count))
            attributes.append(a)
            at += segment.length
        }
        let typesetter = Typesetter(text: styled.string, spans: spans, fallback: SwiftFonts.fallback, language: language.withLock { $0 })
        return SwiftParagraph(typesetter: typesetter, attributes: attributes)
    }

    func line(_ r: Range<Int>) -> TextLine { .swift(typesetter.line(r), self) }
}

/// Font files for Typography: bundled faces by PostScript name, system faces by file.
enum SwiftFonts {
    struct Face {
        let fonts: [OpenTypeFont]
        let size: Double
        let features: [FontTag: Int]
    }

    private static let byName = Mutex<[String: OpenTypeFont?]>([:])
    private static let files = Mutex<[String: [UInt8]?]>([:])
    private static let faces = Mutex<[String: Face?]>([:])

    static func bytes(_ path: String) -> [UInt8]? {
        if let cached = files.withLock({ $0[path] }) { return cached }
        let data = (try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)).map { [UInt8]($0) }
        files.withLock { $0[path] = data }
        return data
    }

    /// The face of `path` named `postScriptName` (or its only face).
    static func font(path: String, postScriptName: String?) -> OpenTypeFont? {
        let key = path + "#" + (postScriptName ?? "")
        if let cached = byName.withLock({ $0[key] }) { return cached }
        var found: OpenTypeFont?
        if let bytes = bytes(path) {
            let count = OpenTypeFont.faceCount(bytes: bytes)
            for i in 0..<count {
                guard let f = try? OpenTypeFont(bytes: bytes, index: i) else { continue }
                if postScriptName == nil || count == 1 || f.postScriptName == postScriptName {
                    found = f
                    break
                }
            }
        }
        byName.withLock { $0[key] = found }
        return found
    }

    /// A font by PostScript name: bundled, else the file CoreText has for that name.
    static func font(named name: String) -> OpenTypeFont? {
        if let url = Bundle.module.url(forResource: name, withExtension: "ttf", subdirectory: "Fonts") {
            return font(path: url.path, postScriptName: nil)
        }
        let ct = CTFontCreateWithName(name as CFString, 12, nil)
        let actual = CTFontCopyPostScriptName(ct) as String
        guard actual == name || name.hasPrefix("."), let url = CTFontCopyAttribute(ct, kCTFontURLAttribute) as? URL else { return nil }
        return font(path: url.path, postScriptName: actual)
    }

    /// The fonts, size and features of a CTFont (its cascade list after it), or nil when
    /// Typography cannot stand in for it.
    static func face(_ ct: CTFont) -> Face? {
        let name = CTFontCopyPostScriptName(ct) as String
        let size = Double(CTFontGetSize(ct))
        // Variation settings (e.g. SignalSymbols' wght): axis identifier (the tag) → value.
        var variation: [FontTag: Double] = [:]
        for (k, v) in (CTFontCopyVariation(ct) as? [NSNumber: NSNumber]) ?? [:] { variation[FontTag(k.uint32Value)] = v.doubleValue }
        var features: [FontTag: Int] = [:]
        for setting in (CTFontCopyFeatureSettings(ct) as? [[String: Any]]) ?? [] {
            if let tag = setting[kCTFontOpenTypeFeatureTag as String] as? String, let value = setting[kCTFontOpenTypeFeatureValue as String] as? NSNumber {
                features[FontTag(tag)] = value.intValue
            }
        }
        let cascade = ((CTFontCopyAttribute(ct, kCTFontCascadeListAttribute) as? [CTFontDescriptor]) ?? []).compactMap {
            CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String
        }
        let key = ([name] + cascade).joined(separator: ",") + variation.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined()
        let fonts: [OpenTypeFont]? = faces.withLock { $0[key] }.map { $0?.fonts } ?? {
            guard let primary = font(named: name)?.instance(variation) else {
                faces.withLock { $0[key] = .some(nil) }
                return nil
            }
            let list = [primary] + cascade.compactMap { font(named: $0) }
            faces.withLock { $0[key] = Face(fonts: list, size: 0, features: [:]) }
            return list
        }()
        guard let fonts else { return nil }
        return Face(fonts: fonts, size: size, features: features)
    }

    static let fallback = FontFallback { scalars, script, emoji, weight in systemFallback(scalars, script, emoji, weight: weight) }

    static let root = "/System/Library/Fonts/"
    static let supplemental = "/System/Library/Fonts/Supplemental/"

    /// Script → system font files, after CoreText's cascade for the UI fonts, with fonts that
    /// carry OpenType layout preferred over AAT-only ones (Typography does not run `morx`).
    static let scriptFonts: [Script: [String]] = {
        let s = supplemental, r = root
        func noto(_ name: String, _ ext: String = "ttf") -> String { s + "NotoSans\(name)-Regular.\(ext)" }
        return [
            .armn: [r + "NotoSansArmenian.ttc"], .geor: [r + "SFGeorgian.ttf"],
            .syrc: [noto("Syriac")], .thaa: [noto("Thaana")], .nkoo: [noto("NKo")],
            .deva: [r + "Kohinoor.ttc"], .beng: [r + "KohinoorBangla.ttc"], .guru: [r + "MuktaMahee.ttc"],
            .gujr: [r + "KohinoorGujarati.ttc"], .orya: [r + "NotoSansOriya.ttc"], .taml: [s + "Tamil Sangam MN.ttc"],
            .telu: [r + "KohinoorTelugu.ttc"], .knda: [r + "NotoSansKannada.ttc"],
            // AAT-only on macOS: shaped as far as their cmap goes.
            .mlym: [s + "Malayalam Sangam MN.ttc"], .tibt: [s + "Kailasa.ttc"],
            .sinh: [s + "Sinhala Sangam MN.ttc"], .thai: [r + "ThonburiUI.ttc"], .laoo: [s + "Lao Sangam MN.ttf"],
            .mymr: [r + "NotoSansMyanmar.ttc"], .khmr: [s + "Khmer Sangam MN.ttf"], .ethi: [s + "KefaIII.ttf"],
            .cher: [s + "Galvji.ttc"], .cans: [s + "EuphemiaCAS.ttc"], .mong: [noto("Mongolian")],
            .hani: [r + "Hiragino Sans GB.ttc"], .bopo: [r + "Hiragino Sans GB.ttc"],
            .hira: [r + "ヒラギノ角ゴシック W3.ttc"], .kana: [r + "ヒラギノ角ゴシック W3.ttc"], .hrkt: [r + "ヒラギノ角ゴシック W3.ttc"],
            .hang: [r + "AppleSDGothicNeo.ttc"], .yiii: [noto("Yi")], .java: [noto("Javanese", "otf")],
            .bali: [s + "NotoSerifBalinese-Regular.ttf"], .sund: [noto("Sundanese")], .tfng: [noto("Tifinagh", "otf")],
            .adlm: [noto("Adlam")], .rohg: [noto("HanifiRohingya")], .lana: [noto("TaiTham")], .cakm: [noto("Chakma")],
            .batk: [noto("Batak")], .newa: [noto("Newa")], .vaii: [noto("Vai")], .tglg: [noto("Tagalog")],
            .osma: [noto("Osmanya")], .copt: [noto("Coptic")], .glag: [noto("Glagolitic")], .goth: [noto("Gothic")],
            .lisu: [noto("Lisu")], .tale: [noto("TaiLe")], .bamu: [noto("Bamum")],
            .runr: [r + "Apple Symbols.ttf"], .ogam: [r + "Apple Symbols.ttf"], .brai: [r + "Apple Braille.ttf"],
        ]
    }()

    /// Tried in order for anything else (symbols, arrows, CJK punctuation…).
    static let lastResort = [
        root + "Apple Symbols.ttf", root + "ヒラギノ角ゴシック W3.ttc", root + "Hiragino Sans GB.ttc",
        supplemental + "STIXTwoMath.otf", root + "ZapfDingbats.ttf", root + "LucidaGrande.ttc", root + "Menlo.ttc",
        supplemental + "Arial Unicode.ttf",
    ]

    private static let resolved = Mutex<[String: String]>([:])

    /// A path as stored (Hiragino's Japanese file names are NFD on disk).
    static func resolve(_ path: String) -> String {
        if let r = resolved.withLock({ $0[path] }) { return r }
        let r = lookUp(path)
        resolved.withLock { $0[path] = r }
        return r
    }

    private static func lookUp(_ path: String) -> String {
        if FileManager.default.fileExists(atPath: path) { return path }
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent().path
        let name = url.lastPathComponent.precomposedStringWithCanonicalMapping
        let match = (try? FileManager.default.contentsOfDirectory(atPath: dir))?.first { $0.precomposedStringWithCanonicalMapping == name }
        return match.map { dir + "/" + $0 } ?? path
    }

    static let emojiFont = font(path: root + "Apple Color Emoji.ttc", postScriptName: nil)

    private struct ScriptWeight: Hashable {
        let script: Script
        let weight: Int
    }

    /// The script's fallback fonts at a weight, loaded once (this runs per cluster in another
    /// script). CoreText's face for the weight (FallbackFaces.swift) where it is from the same
    /// file, or the same family (Hiragino keeps one weight per file); else the file's face
    /// nearest the weight (a collection's first face may be its Black).
    private static let scriptFontCache = Mutex<[ScriptWeight: [OpenTypeFont]]>([:])
    static func fonts(for script: Script, weight: Int = 400) -> [OpenTypeFont] {
        let key = ScriptWeight(script: script, weight: [400, 500, 600, 700].min { abs($0 - weight) < abs($1 - weight) } ?? 400)
        if let cached = scriptFontCache.withLock({ $0[key] }) { return cached }
        let list = (scriptFonts[script] ?? []).compactMap { path -> OpenTypeFont? in
            if let face = weightedFallbacks[script]?[key.weight], sameFamily(face.path, path) {
                return font(path: resolve(face.path), postScriptName: face.postScriptName)
            }
            return nearestFace(resolve(path), weight: key.weight)
        }
        scriptFontCache.withLock { $0[key] = list }
        return list
    }

    /// Two font files of one family: the same file, or names differing only in a " W<n>"
    /// weight suffix.
    static func sameFamily(_ a: String, _ b: String) -> Bool {
        func family(_ p: String) -> String {
            let name = URL(fileURLWithPath: p).deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
            return name.replacingOccurrences(of: #" W[0-9]+$"#, with: "", options: .regularExpression)
        }
        return a.precomposedStringWithCanonicalMapping == b.precomposedStringWithCanonicalMapping || family(a) == family(b)
    }

    /// The face of a file nearest `weight` (usWeightClass; ties go heavier from 500 up, as CSS
    /// matching does), skipping hidden ('.'-named) faces unless all are.
    static func nearestFace(_ path: String, weight: Int) -> OpenTypeFont? {
        guard let bytes = bytes(path) else { return nil }
        let count = OpenTypeFont.faceCount(bytes: bytes)
        guard count > 1 else { return font(path: path, postScriptName: nil) }
        var faces: [(name: String, weight: Int)] = []
        for i in 0..<count {
            guard let f = try? OpenTypeFont(bytes: bytes, index: i), let name = f.postScriptName else { continue }
            faces.append((name, f.os2?.weightClass ?? 400))
        }
        let visible = faces.filter { !$0.name.hasPrefix(".") }
        let candidates = visible.isEmpty ? faces : visible
        let best = candidates.enumerated().min { a, b in
            let da = abs(a.element.weight - weight), db = abs(b.element.weight - weight)
            if da != db { return da < db }
            if a.element.weight != b.element.weight { return weight >= 500 ? a.element.weight > b.element.weight : a.element.weight < b.element.weight }
            return a.offset < b.offset
        }
        return font(path: path, postScriptName: best?.element.name)
    }

    static func systemFallback(_ scalars: [Unicode.Scalar], _ script: Script, _ emoji: Bool, weight: Int = 400) -> OpenTypeFont? {
        func covers(_ f: OpenTypeFont) -> Bool {
            scalars.allSatisfy { Typesetter.isIgnorable($0) || f.hasGlyph(for: $0) }
        }
        if emoji { return emojiFont }
        for f in fonts(for: script, weight: weight) where covers(f) { return f }
        // Other scripts (Cuneiform, hieroglyphs, Javanese…): CoreText takes macOS's Noto font
        // for the script; symbols (Common) keep the last-resort order below.
        if script != .zyyy && script != .zinh {
            for path in notoFiles {
                if let f = font(path: path, postScriptName: nil), covers(f) { return f }
            }
        }
        for path in lastResort {
            if let f = font(path: resolve(path), postScriptName: nil), covers(f) { return f }
        }
        return nil
    }

    /// macOS's supplemental Noto Sans fonts (then Noto Serif), in name order.
    static let notoFiles: [String] = {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: supplemental)) ?? []
        let sans = names.filter { $0.hasPrefix("NotoSans") }.sorted()
        let serif = names.filter { $0.hasPrefix("NotoSerif") }.sorted()
        return (sans + serif).map { supplemental + $0 }
    }()
}

extension TypesetRun {
    /// The glyphs to paint: line and paragraph separators keep a zero-width glyph 0 in the
    /// run (for carets and hit testing) but draw nothing, as in CoreText and Blink.
    func paintable(_ units: [UInt16]) -> (glyphs: [UInt16], positions: [(x: Double, y: Double)]) {
        var keptGlyphs: [UInt16] = [], keptPositions: [(x: Double, y: Double)] = []
        for k in glyphs.indices {
            let c = clusters[k]
            let u = c < units.count ? units[c] : 0
            if u == 0x0A || u == 0x0D || u == 0x2028 || u == 0x2029 || u == 0x85 { continue }
            keptGlyphs.append(glyphs[k])
            keptPositions.append(positions[k])
        }
        return (keptGlyphs, keptPositions)
    }
}

extension CSSTextLayout {
    /// Paints a Typography line (in a context at the line's origin, y up).
    static func drawSwiftLine(_ line: TypesetLine, _ paragraph: SwiftParagraph, context: CGContext, color: CGColor, canvasOrigin: CGPoint) {
        for run in line.runs {
            let attributes = paragraph.attributes.indices.contains(run.tag) ? paragraph.attributes[run.tag] : [:]
            let runColor = attributes[NSAttributedString.Key(kCTForegroundColorAttributeName as String)].map { $0 as! CGColor } ?? color
            let emojiFont = run.font.postScriptName == "SignalEmojiLarge"
            if let box = attributes[EmojiBox.key] as? EmojiBox {
                guard runColor.alpha > 0 else { continue }
                let font = CTFontCreateWithName("SignalEmojiLarge" as CFString, CGFloat(run.size), nil)
                drawEmoji(box.text, left: CGFloat(run.x), shift: box.shift, font: font, snap: .cssPixel, canvasOrigin: canvasOrigin, context: context)
            } else if let plain = attributes[PlainEmoji.key] as? PlainEmoji, emojiFont {
                guard runColor.alpha > 0 else { continue }
                let font = CTFontCreateWithName("SignalEmojiLarge" as CFString, CGFloat(run.size), nil)
                context.saveGState()
                if runColor.alpha < 1 { context.setAlpha(runColor.alpha) }
                drawEmoji(plain.text, left: CGFloat(run.x), shift: 0, font: font, snap: .quarterDevicePixel, canvasOrigin: canvasOrigin, context: context)
                context.restoreGState()
            } else if run.font.hasColorBitmaps {
                guard runColor.alpha > 0 else { continue }
                context.saveGState()
                if runColor.alpha < 1 { context.setAlpha(runColor.alpha) }
                SwiftGlyphPainter.paintBitmaps(run, context: context)
                context.restoreGState()
            } else {
                let key = (run.font.postScriptName ?? "") + run.font.coordinates.map { "@\($0)" }.joined()
                let (glyphs, positions) = run.paintable(paragraph.typesetter.units)
                SwiftGlyphPainter.paintGlyphs(run.font, name: key, size: run.size, glyphs: glyphs,
                                              positions: positions, color: runColor, context: context)
            }
        }
    }

    /// CTLineGetBoundsWithOptions(.useGlyphPathBounds): the outlines' box, with a colour
    /// bitmap glyph's image rectangle standing in for its outline as CoreText does.
    static func inkBounds(_ line: TypesetLine, units: [UInt16]) -> CGRect {
        var box = outlinePath(line, units: units).boundingBoxOfPath
        for run in line.runs where run.font.hasColorBitmaps {
            for (g, p) in zip(run.glyphs, run.positions) {
                guard let bitmap = try? run.font.bitmap(g, pixelsPerEm: run.size), bitmap.ppem > 0,
                      let image = SwiftGlyphPainter.image(bitmap) else { continue }
                let k = run.size / Double(bitmap.ppem)
                let rect = CGRect(x: p.x + Double(bitmap.originX) * k, y: p.y + Double(bitmap.originY) * k,
                                  width: Double(image.width) * k, height: Double(image.height) * k)
                box = box.isNull ? rect : box.union(rect)
            }
        }
        return box.isNull ? .zero : box
    }

    /// The line's glyph outlines as one path (line space, y up): underline skip-ink.
    static func outlinePath(_ line: TypesetLine, units: [UInt16]) -> CGPath {
        let path = CGMutablePath()
        for run in line.runs where !run.font.hasColorBitmaps {
            let scale = run.size / Double(run.font.unitsPerEm)
            let (glyphs, positions) = run.paintable(units)
            for (g, p) in zip(glyphs, positions) {
                guard let outline = try? run.font.outline(g) else { continue }
                path.addPath(SwiftGlyphPainter.path(outline), transform: CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: p.x, ty: p.y))
            }
        }
        return path
    }
}
#endif
