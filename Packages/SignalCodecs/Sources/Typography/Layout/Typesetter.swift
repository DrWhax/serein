// Paragraph layout: itemization (bidi levels, scripts, spans, per-cluster font fallback),
// shaping and line slicing, in the shape of CoreText's CTTypesetter / CTLine so the UI can
// move over one call at a time.
//
// The paragraph is shaped once; lines are slices of it, reordered per line (UAX #9 L1–L2).
// Font fallback is Blink's: per grapheme cluster, the first font of the span's cascade that
// covers every (non-ignorable) scalar, else the caller's resolver, else one covering the base.
// Positions are in points, y up, relative to the line's origin.

import Synchronization

/// One attributed range of the text (CoreText's attributes, reduced to what layout needs).
public struct TextSpan: Sendable {
    /// UTF-16 offsets into the typesetter's text.
    public var range: Range<Int>
    /// Font cascade: the span's font first, then its fallbacks.
    public var fonts: [OpenTypeFont]
    /// Points per em.
    public var size: Double
    public var features: [FontTag: Int]
    /// Added after every grapheme cluster (CoreText tracking, CSS letter-spacing).
    public var tracking: Double
    /// Added after each character of the span instead of the tracking (CoreText kern).
    public var kern: Double?
    /// Raises the span's glyphs (CoreText baseline offset).
    public var baselineOffset: Double
    /// The caller's attribute: runs never merge across spans.
    public var tag: Int

    public init(range: Range<Int>, fonts: [OpenTypeFont], size: Double, features: [FontTag: Int] = [:], tracking: Double = 0,
                kern: Double? = nil, baselineOffset: Double = 0, tag: Int = 0) {
        self.range = range
        self.fonts = fonts
        self.size = size
        self.features = features
        self.tracking = tracking
        self.kern = kern
        self.baselineOffset = baselineOffset
        self.tag = tag
    }
}

/// System font fallback: a font for a cluster none of the span's fonts covers.
public struct FontFallback: Sendable {
    /// (cluster scalars, its script, whether it should be a colour emoji, the weight class of
    /// the span's font) → a font, or nil.
    public let resolve: @Sendable ([Unicode.Scalar], Script, Bool, Int) -> OpenTypeFont?
    public init(_ resolve: @escaping @Sendable ([Unicode.Scalar], Script, Bool, Int) -> OpenTypeFont?) { self.resolve = resolve }
    public init(_ resolve: @escaping @Sendable ([Unicode.Scalar], Script, Bool) -> OpenTypeFont?) {
        self.resolve = { scalars, script, emoji, _ in resolve(scalars, script, emoji) }
    }
}

/// A run of one line: one font, one span, one direction, glyphs in visual order.
public struct TypesetRun: Sendable {
    public let font: OpenTypeFont
    public let size: Double
    public let tag: Int
    public let isRightToLeft: Bool
    /// UTF-16 range of the characters the run covers.
    public let range: Range<Int>
    public let glyphs: [UInt16]
    /// Glyph origins (points; x from the line's origin, y up, baseline offset included).
    public let positions: [(x: Double, y: Double)]
    /// UTF-16 offset of each glyph's cluster.
    public let clusters: [Int]
    /// The run's left edge and advance width.
    public let x: Double
    public let width: Double
}

/// One line: a slice of the paragraph, in visual order (CTLine).
public struct TypesetLine: Sendable {
    public let range: Range<Int>
    public let runs: [TypesetRun]
    /// Typographic width, trailing white space included (CTLineGetTypographicBounds).
    public let width: Double
    public let ascent: Double
    public let descent: Double
    /// Per cluster in the line: (UTF-16 range, left edge, right edge, right-to-left).
    let carets: [(range: Range<Int>, left: Double, right: Double, rtl: Bool)]
    let paragraphRTL: Bool

    /// The x of the caret before UTF-16 offset `index` (CTLineGetOffsetForStringIndex, primary).
    public func offset(for index: Int) -> Double {
        guard !carets.isEmpty else { return 0 }
        for c in carets where c.range.contains(index) {
            let w = c.right - c.left
            let f = Double(index - c.range.lowerBound) / Double(c.range.count)
            return c.rtl ? c.right - f * w : c.left + f * w
        }
        if index < range.lowerBound { return paragraphRTL ? width : 0 }
        // Past the end: the trailing edge of the logically last cluster.
        guard let last = carets.max(by: { $0.range.lowerBound < $1.range.lowerBound }) else { return 0 }
        return last.rtl ? last.left : last.right
    }

    /// The UTF-16 offset whose caret is nearest `x` (CTLineGetStringIndexForPosition).
    public func index(at x: Double) -> Int {
        guard let first = carets.min(by: { $0.left < $1.left }), let last = carets.max(by: { $0.right < $1.right }) else {
            return range.lowerBound
        }
        if x < first.left { return first.rtl ? first.range.upperBound : first.range.lowerBound }
        if x >= last.right { return last.rtl ? last.range.lowerBound : last.range.upperBound }
        for c in carets where x >= c.left && x < c.right {
            let before = x < (c.left + c.right) / 2
            return before != c.rtl ? c.range.lowerBound : c.range.upperBound
        }
        return range.upperBound
    }
}

public final class Typesetter {
    public let units: [UInt16]
    let spans: [TextSpan]
    let levels: BidiLevels
    /// Per UTF-16 offset: the advance of the cluster starting there (0 elsewhere), and
    /// prefix sums of it.
    private(set) var unitAdvance: [Double]
    private var prefix: [Double]
    /// Per UTF-16 offset: a grapheme boundary before it, and the line-break opportunity before it.
    private var graphemeStart: [Bool]
    private var breaks: [LineBreakOpportunity]
    private var items: [Item] = []
    private let baseRTL: Bool
    /// Per UTF-16 offset: the index of the scalar it belongs to.
    private var scalarOfUnit: [Int]

    struct Glyph {
        var glyph: UInt16
        var cluster: Int
        var advance: Double
        var dx: Double
        var dy: Double
    }

    struct Item {
        let range: Range<Int>
        let font: OpenTypeFont
        let size: Double
        let span: Int
        let level: UInt8
        /// Visual order within the item.
        var glyphs: [Glyph]
    }

    /// `language`: the text's language (as a page's `lang`), for language-specific forms.
    public init(text: String, spans: [TextSpan], direction: BaseDirection = .auto, fallback: FontFallback? = nil,
                language: Language? = nil) {
        let units = Array(text.utf16)
        self.units = units
        self.spans = spans
        let n = units.count
        var scalars: [Unicode.Scalar] = []
        var offsets: [Int] = []
        scalars.reserveCapacity(n)
        var at = 0
        for s in text.unicodeScalars {
            scalars.append(s)
            offsets.append(at)
            at += UTF16.width(s)
        }
        let codes = scalars.map(\.value)
        levels = Bidi.resolve(codes, direction: direction)
        baseRTL = (levels.paragraphs.first?.level ?? 0) & 1 == 1

        // Unit-indexed tables.
        graphemeStart = Array(repeating: false, count: n + 1)
        breaks = Array(repeating: .prohibited, count: n + 1)
        let gb = GraphemeClusters.boundaries(codes)
        let lb = LineBreaker.opportunities(codes)
        for (k, o) in offsets.enumerated() {
            graphemeStart[o] = gb.indices.contains(k) ? gb[k] : true
            breaks[o] = lb[k]
        }
        graphemeStart[n] = true
        breaks[n] = lb.last ?? .mandatory
        if n > 0 { graphemeStart[0] = true }
        scalarOfUnit = Array(repeating: 0, count: n)
        for (k, o) in offsets.enumerated() {
            scalarOfUnit[o] = k
            if o + 1 < n && UTF16.isTrailSurrogate(units[o + 1]) { scalarOfUnit[o + 1] = k }
        }
        unitAdvance = Array(repeating: 0, count: n)
        prefix = Array(repeating: 0, count: n + 1)

        // Per scalar: span index, script, level.
        var spanOf = Array(repeating: -1, count: scalars.count)
        for (si, span) in spans.enumerated() {
            // The first scalar at or after the span's start, by bisection: a scan of the whole text
            // for every span is quadratic (a paragraph of emoji has a span for each).
            var k = 0, end = offsets.count
            while k < end {
                let middle = (k + end) / 2
                if offsets[middle] < span.range.lowerBound { k = middle + 1 } else { end = middle }
            }
            while k < offsets.count, offsets[k] < span.range.upperBound { spanOf[k] = si; k += 1 }
        }
        var scriptOf = Array(repeating: Script.zyyy, count: scalars.count)
        for run in ScriptItemizer.runs(codes) { for k in run.range { scriptOf[k] = run.script } }

        // Per scalar: font, chosen per grapheme cluster.
        var fontOf: [OpenTypeFont?] = Array(repeating: nil, count: scalars.count)
        var k = 0
        while k < scalars.count {
            var e = k + 1
            while e < scalars.count && !(gb.indices.contains(e) ? gb[e] : true) { e += 1 }
            if spanOf[k] >= 0 {
                let f = Self.chooseFont(Array(scalars[k..<e]), spans[spanOf[k]].fonts, scriptOf[k], fallback)
                for j in k..<e { fontOf[j] = f }
            }
            k = e
        }

        // Items: maximal scalar ranges with one span, font, script and level.
        var start = 0
        func same(_ a: Int, _ b: Int) -> Bool {
            spanOf[a] == spanOf[b] && fontOf[a] === fontOf[b] && scriptOf[a] == scriptOf[b] && levels.levels[a] == levels.levels[b]
        }
        for i in 1...max(scalars.count, 1) where i >= scalars.count || !same(start, i) {
            if start < scalars.count, spanOf[start] >= 0, let font = fontOf[start] {
                let span = spans[spanOf[start]]
                let rtl = levels.levels[start] & 1 == 1
                var request = ShapingRequest(scalars: Array(scalars[start..<i]), clusters: Array(offsets[start..<i]),
                                             script: scriptOf[start], language: language, direction: rtl ? .rightToLeft : .leftToRight,
                                             features: span.features)
                // Without a point size HarfBuzz would track SF Compact, SF Rounded, SF India and
                // New York at 12 pt; whether Chromium does is unverified, so the snapshot-
                // calibrated advances stay untracked (Apple Color Emoji's trak is in its metrics).
                request.appliesTracking = false
                // The neighbouring text, as CoreText and Blink pass it to the shaper.
                request.preContext = scalars[max(0, start - ShapingBuffer.contextLength)..<start].reversed()
                request.postContext = Array(scalars[i..<min(scalars.count, i + ShapingBuffer.contextLength)])
                let plan = Self.plan(font, script: request.script, direction: request.direction, language: language, features: span.features)
                let size = font.renderedSize(span.size)
                let scale = size / Double(font.unitsPerEm)
                let shaped = plan.separatesAtSpaces && !request.beginningOfText ? Self.shapeWords(plan, request) : Shaper.shape(plan, request)
                let unitEnd = i < offsets.count ? offsets[i] : n
                let glyphs = shaped.map { g -> Glyph in
                    // Line and paragraph separators take no space (CoreText, Blink).
                    let u = g.cluster < n ? units[g.cluster] : 0
                    let separator = u == 0x0A || u == 0x0D || u == 0x2028 || u == 0x2029 || u == 0x85
                    return Glyph(glyph: separator ? 0 : g.glyph, cluster: g.cluster, advance: separator ? 0 : font.scaledAdvance(g.xAdvance, size: span.size),
                                 dx: Double(g.xOffset) * scale, dy: Double(g.yOffset) * scale + span.baselineOffset)
                }
                items.append(Item(range: offsets[start]..<unitEnd, font: font, size: size, span: spanOf[start],
                                  level: levels.levels[start], glyphs: glyphs))
            }
            start = i
        }
        applySpacing()
        for i in 0..<n { prefix[i + 1] = prefix[i] + unitAdvance[i] }
    }

    struct PlanKey: Hashable {
        let font: ObjectIdentifier
        let script: Script
        let rtl: Bool
        let language: Language?
        let features: [FontTag: Int]
    }

    /// Shape plans shared by all typesetters (hb_shape_plan_create_cached). A cached plan
    /// keeps its font alive, so the font's identity cannot be reused while it is cached.
    private static let plans = Mutex<[PlanKey: ShapePlan]>([:])
    static let maxCachedPlans = 512

    static func plan(_ font: OpenTypeFont, script: Script, direction: TextDirection, language: Language? = nil,
                     features: [FontTag: Int]) -> ShapePlan {
        let key = PlanKey(font: ObjectIdentifier(font), script: script, rtl: direction == .rightToLeft, language: language,
                          features: features)
        if let p = plans.withLock({ $0[key] }), p.font === font { return p }
        let p = ShapePlan(font: font, script: script, direction: direction, language: language, features: features)
        plans.withLock { cache in
            if cache.count >= maxCachedPlans { cache.removeAll(keepingCapacity: true) }
            cache[key] = p
        }
        return p
    }

    struct WordKey: Hashable {
        let plan: ObjectIdentifier
        let scalars: [UInt32]
    }

    /// Shaped words shared by all typesetters (Blink's ShapeCache), with cluster values from 0.
    /// An entry keeps its plan alive, so the plan's identity is not reused while it is cached.
    private static let words = Mutex<[WordKey: (plan: ShapePlan, glyphs: [ShapedGlyph])]>([:])
    static let maxCachedWords = 8192
    static let maxCachedWordLength = 64

    /// Shapes `request` (for a plan that `separatesAtSpaces`) word by word: split after each
    /// run of spaces where the next scalar starts a cluster, each word from the cache or shaped
    /// alone. The default shaper reads no context, so words are cached without it.
    static func shapeWords(_ plan: ShapePlan, _ request: ShapingRequest) -> [ShapedGlyph] {
        let scalars = request.scalars
        var out: [ShapedGlyph] = []
        out.reserveCapacity(scalars.count)
        var a = 0
        while a < scalars.count {
            var b = a + 1
            while b < scalars.count && !(scalars[b - 1].value == 0x20 && startsWord(scalars[b])) { b += 1 }
            let base = request.clusters[a]
            let key = WordKey(plan: ObjectIdentifier(plan), scalars: scalars[a..<b].map(\.value))
            let glyphs: [ShapedGlyph]
            if let hit = words.withLock({ $0[key] }), hit.plan === plan {
                glyphs = hit.glyphs
            } else {
                var word = request
                word.scalars = Array(scalars[a..<b])
                word.clusters = request.clusters[a..<b].map { $0 - base }
                word.preContext = []
                word.postContext = []
                glyphs = Shaper.shape(plan, word)
                if b - a <= maxCachedWordLength {
                    words.withLock { cache in
                        if cache.count >= maxCachedWords { cache.removeAll(keepingCapacity: true) }
                        cache[key] = (plan, glyphs)
                    }
                }
            }
            for var g in glyphs {
                g.cluster += base
                out.append(g)
            }
            a = b
        }
        return out
    }

    /// A scalar the shaper never makes a continuation (hb_set_unicode_props: ASCII and letters),
    /// so a word split before it starts a new cluster.
    static func startsWord(_ s: Unicode.Scalar) -> Bool {
        if s.value < 0x80 { return s.value != 0x20 }
        return switch s.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .otherLetter: true
        default: false
        }
    }

    public static func isIgnorable(_ s: Unicode.Scalar) -> Bool {
        isDefaultIgnorable(s.value) || s.value == 0x20E3
    }

    /// Default_Ignorable_Code_Point (DerivedCoreProperties; a stable set), without the stdlib's
    /// property lookup: this runs per cluster. Checked against the stdlib in TypesetterTests.
    static func isDefaultIgnorable(_ v: UInt32) -> Bool {
        if v < 0xAD { return false }
        return switch v {
        case 0x00AD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180B...0x180F, 0x200B...0x200F,
             0x202A...0x202E, 0x2060...0x206F, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0...0xFFF8,
             0x1BCA0...0x1BCA3, 0x1D173...0x1D17A, 0xE0000...0xE0FFF: true
        default: false
        }
    }

    static func wantsEmoji(_ cluster: [Unicode.Scalar]) -> Bool {
        if cluster.contains(where: { $0.value == 0xFE0F || $0.value == 0x20E3 || $0.value == 0x200D }) {
            return cluster.contains { CharacterProperties($0).isExtendedPictographic || $0.value == 0x20E3 }
        }
        guard let first = cluster.first else { return false }
        if (0x1F1E6...0x1F1FF).contains(first.value) { return true }  // regional indicators
        return first.value >= 0x1F000 && CharacterProperties(first).isExtendedPictographic
    }

    static func chooseFont(_ cluster: [Unicode.Scalar], _ fonts: [OpenTypeFont], _ script: Script, _ fallback: FontFallback?) -> OpenTypeFont? {
        // Most clusters: one visible scalar below the emoji planes. Not emoji (wantsEmoji needs a
        // joiner, VS16, keycap or a scalar from U+1F000), so the first font that has it.
        if cluster.count == 1, let s = cluster.first, s.value < 0x1F000, s.value != 0x0A, s.value != 0x0D, s.value != 0x09,
           !isIgnorable(s), let f = fonts.first(where: { $0.hasGlyph(for: s) }) {
            return f
        }
        let needed = cluster.filter { !isIgnorable($0) && $0.value != 0x0A && $0.value != 0x0D && $0.value != 0x09 }
        func covers(_ f: OpenTypeFont) -> Bool { needed.allSatisfy { f.hasGlyph(for: $0) } }
        let emoji = wantsEmoji(cluster)
        // Emoji presentation goes to the system emoji font, unless the span's own fonts include
        // a colour emoji font that has it (CoreText keeps a requested emoji font).
        if emoji, let f = fonts.first(where: { $0.hasColorBitmaps && covers($0) }) { return f }
        let weight = fonts.first?.os2?.weightClass ?? 400
        if emoji, let f = fallback?.resolve(cluster, script, true, weight), covers(f) { return f }
        if needed.isEmpty { return fonts.first }
        if let f = fonts.first(where: covers) { return f }
        if let f = fallback?.resolve(cluster, script, emoji, weight), covers(f) { return f }
        if let base = needed.first {
            if let f = fonts.first(where: { $0.hasGlyph(for: base) }) { return f }
            if let f = fallback?.resolve([base], script, false, weight), f.hasGlyph(for: base) { return f }
        }
        return fonts.first
    }

    /// Zero-width format characters (Unicode default-ignorables in the BMP).
    static func isInvisibleFormat(_ u: UInt16) -> Bool {
        switch u {
        case 0x00AD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180B...0x180F, 0x200B...0x200F,
             0x202A...0x202E, 0x2060...0x206F, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0...0xFFF8: true
        default: false
        }
    }

    /// Tracking after each grapheme cluster, or the span's kern after each character.
    private func applySpacing() {
        for ii in items.indices {
            let span = spans[items[ii].span]
            let range = items[ii].range
            if span.kern != nil || span.tracking != 0, !range.isEmpty {
                // Each cluster's total advance and visually last glyph, by cluster - range start.
                var clusterAdvance = [Double?](repeating: nil, count: range.count)
                var lastIndex = [Int](repeating: -1, count: range.count)
                for (gi, g) in items[ii].glyphs.enumerated() where range.contains(g.cluster) {
                    let k = g.cluster - range.lowerBound
                    clusterAdvance[k] = (clusterAdvance[k] ?? 0) + g.advance
                    lastIndex[k] = gi
                }
                var k = 0
                while k < range.count {
                    guard let advance = clusterAdvance[k] else { k += 1; continue }
                    var next = k + 1
                    while next < range.count && clusterAdvance[next] == nil { next += 1 }
                    let c = range.lowerBound + k, end = range.lowerBound + next
                    k = next
                    // Invisible format characters (bidi isolates around mentions, ZWSP, joiners…)
                    // take no spacing in CoreText.
                    if advance == 0, (c..<end).allSatisfy({ Self.isInvisibleFormat(units[$0]) }) { continue }
                    var extra = 0.0
                    if let kern = span.kern {
                        extra = kern * Double((c..<end).filter { !UTF16.isTrailSurrogate(units[$0]) }.count)
                    } else {
                        // Only at grapheme cluster ends.
                        let ends = (c + 1...end).filter { $0 == end || graphemeStart[$0] }.count
                        extra = span.tracking * Double(max(ends, 1))
                    }
                    // Onto the cluster's visually last glyph.
                    items[ii].glyphs[lastIndex[c - range.lowerBound]].advance += extra
                }
            }
            for g in items[ii].glyphs where g.cluster < unitAdvance.count { unitAdvance[g.cluster] += g.advance }
        }
    }

    /// Width of the logical range (no reordering, no hanging).
    public func width(_ r: Range<Int>) -> Double { prefix[r.upperBound] - prefix[r.lowerBound] }

    func isHanging(_ u: UInt16) -> Bool { u == 0x20 || u == 0x09 || u == 0x3000 || u == 0x0A || u == 0x0D || u == 0x2028 || u == 0x2029 }

    /// Width without trailing white space (which may overflow the line).
    func fittingWidth(_ start: Int, _ end: Int) -> Double {
        var e = end
        while e > start && isHanging(units[e - 1]) { e -= 1 }
        return width(start..<e)
    }

    /// UTF-16 units that fit in `width` from `start`, ending at a line-break opportunity, or
    /// at a grapheme boundary when no opportunity fits (CTTypesetterSuggestLineBreak).
    public func suggestLineBreak(_ start: Int, width limit: Double) -> Int {
        let n = units.count
        guard start < n else { return 0 }
        var best: Int?
        var b = start + 1
        while b <= n {
            if breaks[b] != .prohibited && graphemeStart[b] {
                if fittingWidth(start, b) > limit { break }
                best = b
                if breaks[b] == .mandatory { break }
            }
            b += 1
        }
        if let best { return best - start }
        return suggestClusterBreak(start, width: limit)
    }

    /// UTF-16 units of whole grapheme clusters that fit in `width` (at least one cluster).
    public func suggestClusterBreak(_ start: Int, width limit: Double) -> Int {
        let n = units.count
        guard start < n else { return 0 }
        var best = start + 1
        while best < n && !graphemeStart[best] { best += 1 }
        var b = best + 1
        while b <= n {
            if graphemeStart[b] {
                if width(start..<b) > limit { break }
                best = b
                if b < n && (units[b - 1] == 0x0A || units[b - 1] == 0x2029) { break }
            }
            b += 1
        }
        return best - start
    }

    /// The line for a UTF-16 range (CTTypesetterCreateLine).
    public func line(_ r: Range<Int>) -> TypesetLine {
        let r = max(0, r.lowerBound)..<min(units.count, r.upperBound)
        // Line levels per UTF-16 unit (L1).
        // Indexed by unit - r.lowerBound; nil on trailing surrogates.
        let scalarStarts = r.filter { !UTF16.isTrailSurrogate(units[$0]) }
        var lineLevels = [UInt8?](repeating: nil, count: r.count)
        if let first = scalarStarts.first, let last = scalarStarts.last {
            let lo = scalarOfUnit[first], hi = scalarOfUnit[last]
            let ll = levels.lineLevels(lo..<(hi + 1))
            for u in scalarStarts { lineLevels[u - r.lowerBound] = ll[scalarOfUnit[u] - lo] }
        }
        func levelAt(_ u: Int) -> UInt8? { lineLevels[u - r.lowerBound] }
        // Pieces: items clipped to the line, split where the line level changes.
        struct Piece {
            let item: Int
            let range: Range<Int>
            let level: UInt8
        }
        var pieces: [Piece] = []
        for (ii, item) in items.enumerated() where item.range.overlaps(r) {
            let lo = max(item.range.lowerBound, r.lowerBound), hi = min(item.range.upperBound, r.upperBound)
            var s = lo
            var u = lo
            while u <= hi {
                let level = u < hi ? levelAt(u) : nil
                if u == hi || (level != nil && level != levelAt(s)) {
                    if s < u { pieces.append(Piece(item: ii, range: s..<u, level: levelAt(s) ?? item.level)) }
                    s = u
                }
                u += 1
            }
        }
        let order = BidiLevels.visualOrder(pieces.map(\.level))
        var runs: [TypesetRun] = []
        var carets: [(range: Range<Int>, left: Double, right: Double, rtl: Bool)] = []
        // In a right-to-left paragraph the trailing white space (at the paragraph level after
        // L1, so visually leftmost) hangs before x = 0, as CoreText places it.
        var hang = 0.0
        if baseRTL {
            var t = r.upperBound
            while t > r.lowerBound, Self.isTrailingWhitespace(units[t - 1]) { t -= 1 }
            if t < r.upperBound {
                for item in items where item.range.overlaps(t..<r.upperBound) {
                    for g in item.glyphs where (t..<r.upperBound).contains(g.cluster) { hang += g.advance }
                }
            }
        }
        var x = -hang
        var ascent = 0.0, descent = 0.0
        for pi in order {
            let p = pieces[pi]
            let item = items[p.item]
            let glyphs = item.glyphs.filter { p.range.contains($0.cluster) }
            let rtl = item.level & 1 == 1
            let runX = x
            var positions: [(x: Double, y: Double)] = []
            positions.reserveCapacity(glyphs.count)
            // Each cluster's horizontal extent, by cluster - p.range.lowerBound.
            var clusterEdges = [(Double, Double)?](repeating: nil, count: p.range.count)
            for g in glyphs {
                positions.append((x + g.dx, g.dy))
                let k = g.cluster - p.range.lowerBound
                let e = clusterEdges[k] ?? (x, x)
                clusterEdges[k] = (min(e.0, x), max(e.1, x + g.advance))
                x += g.advance
            }
            // A caret range per cluster, from its start to the next cluster's (or the piece end).
            var previous: (start: Int, edges: (Double, Double))?
            for (k, e) in clusterEdges.enumerated() {
                guard let e else { continue }
                let start = p.range.lowerBound + k
                if let q = previous { carets.append((q.start..<start, q.edges.0, q.edges.1, rtl)) }
                previous = (start, e)
            }
            if let q = previous { carets.append((q.start..<p.range.upperBound, q.edges.0, q.edges.1, rtl)) }
            let scale = item.size / Double(item.font.unitsPerEm)
            ascent = max(ascent, Double(item.font.ascender) * scale)
            descent = max(descent, -Double(item.font.descender) * scale)
            runs.append(TypesetRun(font: item.font, size: item.size, tag: spans[item.span].tag, isRightToLeft: rtl, range: p.range,
                                   glyphs: glyphs.map(\.glyph), positions: positions, clusters: glyphs.map(\.cluster),
                                   x: runX, width: x - runX))
        }
        return TypesetLine(range: r, runs: runs, width: x + hang, ascent: ascent, descent: descent, carets: carets, paragraphRTL: baseRTL)
    }

    /// White space that rule L1 resets to the paragraph level at a line end (bidi classes WS, S, B).
    static func isTrailingWhitespace(_ u: UInt16) -> Bool {
        switch u {
        case 0x09...0x0D, 0x1C...0x20, 0x85, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x205F, 0x3000: true
        default: false
        }
    }

    /// The line cut at a grapheme boundary so that it and `ellipsis` fit in `width`, with the
    /// ellipsis's runs appended (CTLineCreateTruncatedLine, end truncation).
    public func truncatedLine(_ r: Range<Int>, width limit: Double, ellipsis: TypesetLine) -> TypesetLine {
        let full = line(r)
        guard full.width > limit else { return full }
        var end = r.lowerBound
        var b = r.lowerBound + 1
        while b <= r.upperBound {
            if graphemeStart[b] {
                if width(r.lowerBound..<b) + ellipsis.width > limit { break }
                end = b
            }
            b += 1
        }
        // White space before the ellipsis goes (CoreText: "fox…", not "fox …").
        while end > r.lowerBound && isHanging(units[end - 1]) { end -= 1 }
        let head = line(r.lowerBound..<end)
        let shift = head.width
        var runs = head.runs
        for run in ellipsis.runs {
            runs.append(TypesetRun(font: run.font, size: run.size, tag: run.tag, isRightToLeft: run.isRightToLeft, range: end..<end,
                                   glyphs: run.glyphs, positions: run.positions.map { ($0.x + shift, $0.y) }, clusters: run.clusters.map { _ in end },
                                   x: run.x + shift, width: run.width))
        }
        return TypesetLine(range: r, runs: runs, width: shift + ellipsis.width, ascent: max(head.ascent, ellipsis.ascent),
                           descent: max(head.descent, ellipsis.descent), carets: head.carets, paragraphRTL: baseRTL)
    }
}
