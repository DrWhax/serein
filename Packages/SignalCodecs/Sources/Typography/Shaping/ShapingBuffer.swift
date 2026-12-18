// The glyph buffer and the GSUB / GPOS lookup engine.
//
// Follows HarfBuzz 15.2 (hb-ot-layout-gsubgpos.hh, hb-ot-layout.hh, hb-buffer.cc; MIT,
// https://github.com/harfbuzz/harfbuzz): a lookup applies only to glyphs whose mask has a bit
// of its feature; the skipping iterator's rules for marks, joiners and hidden glyphs;
// per-syllable lookups stay in the syllable they start in; ligature ids and components
// (lig_props) for mark attachment.

struct GlyphInfo {
    var glyph: UInt16 = 0
    var codepoint: UInt32
    var cluster: Int
    var mask: UInt32 = 0

    // Unicode properties (hb unicode_props).
    var generalCategory: Unicode.GeneralCategory = .otherLetter
    /// HarfBuzz's modified combining class (marks only; 0 otherwise).
    var combiningClass: UInt8 = 0
    var ignorable = false
    var isZWNJ = false
    var isZWJ = false
    var isHidden = false
    var continuation = false
    /// A variation selector without a cmap-14 variant (hidden after positioning).
    var isVariationSelector = false
    /// Deleted by an AAT `morx` subtable (glyph 0xFFFF); removed after substitution.
    var aatDeleted = false
    /// The width rule for a space the font lacks, drawn with the ASCII space glyph.
    var spaceFallback: SpaceFallback = .none

    // Glyph properties (hb glyph_props).
    var glyphClass: GlyphDefinitions.GlyphClass = .unclassified
    var substituted = false
    var ligated = false
    var multiplied = false
    /// hb lig_props: ligature id (3 bits), whether this is the ligature itself, component.
    var ligatureID: UInt8 = 0
    var isLigatureBase = false
    var ligatureComponentRaw: UInt8 = 0

    var syllable: UInt8 = 0
    /// Shaper scratch: Indic/USE/Khmer/Myanmar category or Arabic action; Indic position.
    var shaperCategory: UInt8 = 0
    var shaperPosition: UInt8 = 0

    init(codepoint: UInt32, cluster: Int) {
        self.codepoint = codepoint
        self.cluster = cluster
        setUnicodeProperties()
    }

    var isUnicodeMark: Bool {
        generalCategory == .nonspacingMark || generalCategory == .spacingMark || generalCategory == .enclosingMark
    }
    var isMark: Bool { glyphClass == .mark }
    var isLigature: Bool { glyphClass == .ligature }
    var isBaseGlyph: Bool { glyphClass == .base }
    /// _hb_glyph_info_is_default_ignorable: ignorable and not substituted.
    var isDefaultIgnorable: Bool { ignorable && !substituted }

    var ligatureComponent: Int { isLigatureBase ? 0 : Int(ligatureComponentRaw) }
    var ligatureComponentCount: Int { isLigature && isLigatureBase ? Int(ligatureComponentRaw) : 1 }
    var componentsInLigation: Int { multiplied && ligatureComponent != 0 ? 0 : ligatureComponentCount }

    mutating func setLigatureProperties(id: UInt8, components: Int) {
        ligatureID = id
        isLigatureBase = true
        ligatureComponentRaw = UInt8(components & 0x0F)
    }

    mutating func setMarkLigatureProperties(id: UInt8, component: Int) {
        ligatureID = id
        isLigatureBase = false
        ligatureComponentRaw = UInt8(component & 0x0F)
    }

    /// _hb_glyph_info_set_unicode_props.
    mutating func setUnicodeProperties() {
        let p = Unicode.Scalar(codepoint)?.properties
        generalCategory = p?.generalCategory ?? .unassigned
        ignorable = false
        isZWNJ = false
        isZWJ = false
        isHidden = false
        continuation = false
        combiningClass = 0
        guard codepoint >= 0x80 else { return }
        if p?.isDefaultIgnorableCodePoint == true {
            ignorable = true
            switch codepoint {
            case 0x200C: isZWNJ = true
            case 0x200D: isZWJ = true
            case 0x180B...0x180D, 0x180F, 0xE0020...0xE007F, 0x034F: isHidden = true
            default: break
            }
        }
        if isUnicodeMark {
            continuation = true
            combiningClass = Self.modifiedCombiningClass(codepoint)
        }
    }

    /// hb_unicode_funcs_t::modified_combining_class: Hebrew, Arabic, Syriac, Telugu, Thai,
    /// Lao and Tibetan classes renumbered so marks sort the way fonts expect.
    static func modifiedCombiningClass(_ u: UInt32) -> UInt8 {
        if u == 0x1A60 || u == 0x0FC6 { return 254 }
        if u == 0x0F39 { return 127 }
        return modifiedClass(Unicode.Scalar(u)?.properties.canonicalCombiningClass.rawValue ?? 0)
    }

    /// A Unicode combining class renumbered as HarfBuzz does.
    static func modifiedClass(_ c: UInt8) -> UInt8 {
        switch c {
        case 10...36: return modifiedClasses10to36[Int(c) - 10]
        case 84: return 4
        case 91: return 5
        case 103: return 3
        case 130: return 132
        case 132: return 131
        default: return c
        }
    }

    private static let modifiedClasses10to36: [UInt8] = [
        22, 15, 16, 17, 23, 18, 19, 20, 21, 14, 24, 12, 25, 13, 10, 11, 26,  // Hebrew 10–26
        28, 29, 30, 31, 32, 33, 27, 34, 35,  // Arabic 27–35
        36,  // Syriac
    ]

    /// The layout class HarfBuzz derives from a GDEF class (component and unclassified: none).
    static func layoutClass(_ c: GlyphDefinitions.GlyphClass) -> GlyphDefinitions.GlyphClass {
        c == .component ? .unclassified : c
    }
}

/// hb_unicode_funcs_t::space_t.
enum SpaceFallback: Sendable, Equatable {
    case none, space, em(Int), fourEm18, figure, punctuation, narrow

    init(_ u: UInt32) {
        switch u {
        case 0x0020, 0x00A0: self = .space
        case 0x2000, 0x2002: self = .em(2)
        case 0x2001, 0x2003, 0x3000: self = .em(1)
        case 0x2004: self = .em(3)
        case 0x2005: self = .em(4)
        case 0x2006: self = .em(6)
        case 0x2007: self = .figure
        case 0x2008: self = .punctuation
        case 0x2009: self = .em(5)
        case 0x200A: self = .em(16)
        case 0x202F: self = .narrow
        case 0x205F: self = .fourEm18
        default: self = .none
        }
    }
}

struct GlyphPosition {
    var xAdvance = 0, yAdvance = 0, xOffset = 0, yOffset = 0
    /// Relative index of the glyph this one attaches to (0: none).
    var attachChain = 0
    var attachIsCursive = false
}

/// The lookup being applied and its feature's settings (hb_ot_apply_context_t).
struct LookupContext {
    let table: LayoutTable
    var lookup: Lookup
    let mask: UInt32
    let autoZWNJ: Bool
    let autoZWJ: Bool
    let perSyllable: Bool
    var random = false
    let positioning: Bool

    func with(_ lookup: Lookup) -> LookupContext {
        var c = self
        c.lookup = lookup
        return c
    }
}

struct ShapingBuffer {
    let font: OpenTypeFont
    var direction: TextDirection
    /// The font instance's GPOS deltas (nil at the default instance).
    var layoutVariations: LayoutVariations?
    var items: [GlyphInfo] = []
    var positions: [GlyphPosition] = []
    let maxLength: Int
    var opsLeft: Int
    var serial = 0
    var randomState: UInt32 = 1
    static let maxNesting = 64
    static let maxContextNesting = 8
    /// HB_BUFFER_CONTEXT_LENGTH.
    static let contextLength = 5
    /// Code points before and after the buffer, nearest first.
    var preContext: [UInt32] = []
    var postContext: [UInt32] = []
    /// While a plan runs its GSUB or GPOS lookups: a superset of the glyphs in the buffer, so a
    /// lookup that cannot match any is skipped whole (HarfBuzz's buffer digest). Lookups add
    /// the glyphs they write; nil (no skipping) outside those loops.
    var glyphDigest: GlyphDigest?

    mutating func refreshGlyphDigest() {
        var d = GlyphDigest()
        for it in items { d.insert(it.glyph) }
        glyphDigest = d
    }

    init(font: OpenTypeFont, direction: TextDirection, inputLength: Int) {
        self.font = font
        self.direction = direction
        maxLength = max(8192, inputLength * 32)
        opsLeft = max(16384, inputLength * 1024)
    }

    var count: Int { items.count }

    mutating func allocateLigatureID() -> UInt8 {
        while true {
            serial += 1
            let id = UInt8(serial & 0x07)
            if id != 0 { return id }
        }
    }

    // MARK: buffer operations (hb_buffer_t)

    /// hb_buffer_t::merge_clusters: every cluster in `range`, extended over whole clusters at
    /// both ends, becomes the minimum.
    mutating func mergeClusters(_ range: Range<Int>) {
        guard range.count > 1 else { return }
        var start = range.lowerBound, end = range.upperBound
        var cluster = items[start].cluster
        for i in (start + 1)..<end { cluster = min(cluster, items[i].cluster) }
        if cluster != items[end - 1].cluster {
            while end < items.count && items[end - 1].cluster == items[end].cluster { end += 1 }
        }
        if cluster != items[start].cluster {
            while start > 0 && items[start - 1].cluster == items[start].cluster { start -= 1 }
        }
        opsLeft -= end - start
        for i in start..<end { items[i].cluster = cluster }
    }

    /// hb_buffer_t::delete_glyph: the glyph's cluster merges into a neighbour unless another
    /// glyph keeps it.
    mutating func deleteGlyph(at i: Int) {
        let cluster = items[i].cluster
        let survives = (i + 1 < items.count && items[i + 1].cluster == cluster) || (i > 0 && items[i - 1].cluster == cluster)
        if !survives {
            if i > 0 {
                if cluster < items[i - 1].cluster {
                    let old = items[i - 1].cluster
                    var k = i
                    while k > 0 && items[k - 1].cluster == old {
                        items[k - 1].cluster = cluster
                        k -= 1
                    }
                }
            } else if i + 1 < items.count {
                mergeClusters(i..<(i + 2))
            }
        }
        items.remove(at: i)
        if positions.count > items.count { positions.remove(at: i) }
    }

    /// hb_buffer_t::sort: stable insertion sort of `range` by `key`, merging the clusters of
    /// every glyph that moved with the glyphs it passed.
    mutating func sort(_ range: Range<Int>, by key: (GlyphInfo) -> Int) {
        guard range.count > 1 else { return }
        for i in (range.lowerBound + 1)..<range.upperBound {
            var j = i
            let k = key(items[i])
            while j > range.lowerBound && key(items[j - 1]) > k { j -= 1 }
            if i == j { continue }
            mergeClusters(j..<(i + 1))
            let t = items[i]
            items.remove(at: i)
            items.insert(t, at: j)
        }
    }

    mutating func reverse(_ range: Range<Int>) {
        items[range].reverse()
        if positions.count == items.count { positions[range].reverse() }
    }

    mutating func reverse() { reverse(0..<items.count) }

    /// _hb_clear_substitution_flags (a GSUB pause).
    mutating func clearSubstitutionFlags() {
        for i in items.indices { items[i].substituted = false }
    }

    /// _hb_ot_layout_reverse_graphemes: reverse the buffer, keeping each grapheme's glyphs in
    /// order.
    mutating func reverseGraphemes() {
        for g in graphemes() { reverse(g) }
        reverse()
    }

    /// Grapheme ranges (foreach_grapheme: a glyph and its continuations).
    func graphemes() -> [Range<Int>] {
        var out: [Range<Int>] = []
        var start = 0
        while start < items.count {
            var end = start + 1
            while end < items.count && items[end].continuation { end += 1 }
            out.append(start..<end)
            start = end
        }
        return out
    }

    /// Syllable ranges (foreach_syllable).
    func syllables() -> [Range<Int>] {
        var out: [Range<Int>] = []
        var start = 0
        while start < items.count {
            var end = start + 1
            while end < items.count && items[end].syllable == items[start].syllable { end += 1 }
            out.append(start..<end)
            start = end
        }
        return out
    }

    // MARK: skipping (hb skipping_iterator_t)

    enum Skip { case no, maybe, yes }

    /// check_glyph_property.
    func keeps(_ item: GlyphInfo, flag: Lookup.Flag, markFilteringSet: Int) -> Bool {
        switch item.glyphClass {
        case .mark:
            if flag.contains(.ignoreMarks) { return false }
            if flag.contains(.useMarkFilteringSet) { return font.gdef.inMarkSet(markFilteringSet, item.glyph) }
            if flag.markAttachmentType != 0 { return font.gdef.markAttachClass(item.glyph) == flag.markAttachmentType }
            return true
        case .base: return !flag.contains(.ignoreBaseGlyphs)
        case .ligature: return !flag.contains(.ignoreLigatures)
        default: return true
        }
    }

    struct Matcher {
        var flag: Lookup.Flag
        var markFilteringSet: Int
        var ignoreZWNJ: Bool
        var ignoreZWJ: Bool
        var ignoreHidden: Bool
        var mask: UInt32
        var syllable: UInt8

        init(_ c: LookupContext, context: Bool, syllable: UInt8) {
            flag = c.lookup.flag
            markFilteringSet = c.lookup.markFilteringSet
            ignoreZWNJ = c.positioning || (context && c.autoZWNJ)
            ignoreZWJ = context || c.autoZWJ
            ignoreHidden = c.positioning
            mask = context ? .max : c.mask
            self.syllable = c.perSyllable && !c.positioning ? syllable : 0
        }
    }

    enum MatchResult { case match, notMatch, skip }

    func maySkip(_ it: GlyphInfo, _ m: Matcher) -> Skip {
        if !keeps(it, flag: m.flag, markFilteringSet: m.markFilteringSet) { return .yes }
        if it.isDefaultIgnorable && (m.ignoreZWNJ || !it.isZWNJ) && (m.ignoreZWJ || !it.isZWJ) && (m.ignoreHidden || !it.isHidden) {
            return .maybe
        }
        return .no
    }

    /// skipping_iterator_t::match. `matches` nil: any glyph (MATCH_MAYBE).
    func match(_ it: GlyphInfo, _ m: Matcher, _ matches: ((UInt16) -> Bool)?) -> MatchResult {
        if m.syllable != 0 && m.syllable != it.syllable { return .notMatch }
        let skip = maySkip(it, m)
        if skip == .yes { return .skip }
        var result: Bool?
        if it.mask & m.mask == 0 {
            result = false
        } else if let matches {
            result = matches(it.glyph)
        }
        if result == true || (result == nil && skip == .no) { return .match }
        if skip == .no { return .notMatch }
        return .skip
    }

    func next(after from: Int, _ c: LookupContext, start: Int, context: Bool = false, _ matches: ((UInt16) -> Bool)?) -> Int? {
        let m = Matcher(c, context: context, syllable: items[start].syllable)
        var j = from + 1
        while j < items.count {
            switch match(items[j], m, matches) {
            case .match: return j
            case .notMatch: return nil
            case .skip: j += 1
            }
        }
        return nil
    }

    func previous(before from: Int, _ c: LookupContext, start: Int, context: Bool = true, _ matches: ((UInt16) -> Bool)?) -> Int? {
        let m = Matcher(c, context: context, syllable: items[start].syllable)
        var j = from - 1
        while j >= 0 {
            switch match(items[j], m, matches) {
            case .match: return j
            case .notMatch: return nil
            case .skip: j -= 1
            }
        }
        return nil
    }

    // MARK: GSUB

    mutating func applySubstitution(_ c: LookupContext) {
        let lookup = c.lookup
        if let d = glyphDigest, !lookup.digest.mayIntersect(d) { return }
        if lookup.type == 8 {
            var i = items.count - 1
            while i >= 0, opsLeft > 0 {
                opsLeft -= 1
                if items[i].mask & c.mask != 0, lookup.digest.mayHave(items[i].glyph), keeps(items[i], flag: lookup.flag, markFilteringSet: lookup.markFilteringSet) {
                    _ = substituteReverse(c, at: i)
                }
                i -= 1
            }
            return
        }
        var i = 0
        while i < items.count, opsLeft > 0 {
            opsLeft -= 1
            if items[i].mask & c.mask != 0, lookup.digest.mayHave(items[i].glyph), keeps(items[i], flag: lookup.flag, markFilteringSet: lookup.markFilteringSet),
               let next = substitute(c, at: i, depth: 0) {
                i = next
            } else {
                i += 1
            }
        }
    }

    /// Applies the first subtable that matches at `i`; returns the position to continue at.
    mutating func substitute(_ c: LookupContext, at i: Int, depth: Int) -> Int? {
        let g = items[i].glyph
        for k in c.lookup.coverages.indices {
            guard c.lookup.subtableDigests[k].mayHave(g), let ci = c.lookup.coverages[k]?.index(g) else { continue }
            switch c.lookup.subtables[k] {
            case .singleDelta(_, let delta):
                replace(i, with: UInt16(truncatingIfNeeded: Int(g) + delta))
                return i + 1
            case .singleList(_, let list):
                guard ci < list.count else { continue }
                replace(i, with: list[ci])
                return i + 1
            case .multiple(_, let sequences):
                guard ci < sequences.count else { continue }
                return expand(i, into: sequences[ci])
            case .alternate(_, let sets):
                guard ci < sets.count, !sets[ci].isEmpty else { continue }
                // The feature value (from the glyph's mask) selects the alternate, 1-based.
                let shift = UInt32(c.mask.trailingZeroBitCount)
                var alt = c.mask == 0 ? 1 : Int((items[i].mask & c.mask) >> shift)
                if alt == 255 && c.random {
                    randomState = (randomState &* 48271) % 2147483647  // uint32 arithmetic, as HarfBuzz
                    alt = Int(randomState) % sets[ci].count + 1
                }
                guard alt >= 1, alt <= sets[ci].count else { continue }
                replace(i, with: sets[ci][alt - 1])
                return i + 1
            case .ligature(_, let sets):
                guard ci < sets.count else { continue }
                for lig in sets[ci] {
                    var matched = [i]
                    var ok = true
                    for comp in lig.components {
                        guard let j = next(after: matched[matched.count - 1], c, start: i, { $0 == comp }) else {
                            ok = false
                            break
                        }
                        matched.append(j)
                    }
                    if ok { return ligate(matched, glyph: lig.glyph) }
                }
                continue
            case .context(let ctx):
                guard depth < Self.maxContextNesting, let match = matchContext(ctx, c, at: i, coverageIndex: ci) else { continue }
                return applyRecords(match.positions, match.records, c, depth: depth)
            default:
                continue
            }
        }
        return nil
    }

    mutating func substituteReverse(_ c: LookupContext, at i: Int) -> Bool {
        for sub in c.lookup.subtables {
            guard case .reverseChain(let back, let cov, let ahead, let substitutes) = sub, let ci = cov.index(items[i].glyph),
                  ci < substitutes.count else { continue }
            var j = i
            var ok = true
            for set in back {
                guard let p = previous(before: j, c, start: i, { set.contains($0) }) else { ok = false; break }
                j = p
            }
            j = i
            if ok {
                for set in ahead {
                    guard let p = next(after: j, c, start: i, context: true, { set.contains($0) }) else { ok = false; break }
                    j = p
                }
            }
            if ok {
                replace(i, with: substitutes[ci])
                return true
            }
        }
        return false
    }

    /// _set_glyph_class: marks the glyph substituted and takes its class from GDEF (or the
    /// guess when the font has no glyph classes).
    mutating func setGlyphClass(_ i: Int, guess: GlyphDefinitions.GlyphClass? = nil, ligature: Bool = false, component: Bool = false) {
        items[i].substituted = true
        if ligature {
            items[i].ligated = true
            items[i].multiplied = false
        }
        if component { items[i].multiplied = true }
        if font.gdef.hasGlyphClasses {
            items[i].glyphClass = GlyphInfo.layoutClass(font.gdef.glyphClass(items[i].glyph))
        } else if let guess {
            items[i].glyphClass = guess
        }
    }

    mutating func replace(_ i: Int, with glyph: UInt16) {
        items[i].glyph = glyph
        glyphDigest?.insert(glyph)
        setGlyphClass(i)
    }

    /// MultipleSubst (Sequence::apply).
    mutating func expand(_ i: Int, into glyphs: [UInt16]) -> Int {
        if glyphs.count == 1 {
            replace(i, with: glyphs[0])
            return i + 1
        }
        if glyphs.isEmpty {
            deleteGlyph(at: i)
            return i
        }
        guard items.count - 1 + glyphs.count <= maxLength else { return i + 1 }
        let base = items[i]
        let guess: GlyphDefinitions.GlyphClass? = base.isLigature ? .base : nil
        var out: [GlyphInfo] = []
        out.reserveCapacity(glyphs.count)
        for (k, g) in glyphs.enumerated() {
            var it = base
            if base.ligatureID == 0 { it.setMarkLigatureProperties(id: 0, component: k) }
            it.glyph = g
            glyphDigest?.insert(g)
            out.append(it)
        }
        items.replaceSubrange(i...i, with: out)
        for k in 0..<glyphs.count { setGlyphClass(i + k, guess: guess, component: true) }
        return i + glyphs.count
    }

    /// ligate_input: the matched glyphs become the ligature; marks skipped between them stay
    /// and are tagged with the ligature id and the component they follow.
    mutating func ligate(_ matched: [Int], glyph: UInt16) -> Int {
        let first = matched[0], last = matched[matched.count - 1]
        let totalComponents = matched.reduce(0) { $0 + items[$1].ligatureComponentCount }
        mergeClusters(first..<(last + 1))
        var isBaseLigature = items[first].isBaseGlyph
        var isMarkLigature = items[first].isMark
        for k in matched.dropFirst() where !items[k].isMark {
            isBaseLigature = false
            isMarkLigature = false
            break
        }
        let isLigature = !isBaseLigature && !isMarkLigature
        let guess: GlyphDefinitions.GlyphClass? = isLigature ? .ligature : nil
        let id = isLigature ? allocateLigatureID() : 0
        var lastLigatureID = items[first].ligatureID
        var lastComponentCount = items[first].ligatureComponentCount
        var componentsSoFar = lastComponentCount
        if isLigature {
            items[first].setLigatureProperties(id: id, components: totalComponents)
            if items[first].generalCategory == .nonspacingMark { items[first].generalCategory = .otherLetter }
        }
        items[first].glyph = glyph
        glyphDigest?.insert(glyph)
        setGlyphClass(first, guess: guess, ligature: true)

        var idx = first + 1
        for m in matched.dropFirst() {
            while idx < m {
                if isLigature {
                    var thisComponent = items[idx].ligatureComponent
                    if thisComponent == 0 { thisComponent = lastComponentCount }
                    let newComponent = componentsSoFar - lastComponentCount + min(thisComponent, lastComponentCount)
                    items[idx].setMarkLigatureProperties(id: id, component: newComponent)
                }
                idx += 1
            }
            lastLigatureID = items[m].ligatureID
            lastComponentCount = items[m].componentsInLigation
            componentsSoFar += lastComponentCount
            idx = m + 1
        }
        if !isMarkLigature && lastLigatureID != 0 {
            // Marks after the ligature that belonged to its last component.
            var k = idx
            while k < items.count, items[k].ligatureID == lastLigatureID {
                let thisComponent = items[k].ligatureComponent
                if thisComponent == 0 { break }
                let newComponent = componentsSoFar - lastComponentCount + min(thisComponent, lastComponentCount)
                items[k].setMarkLigatureProperties(id: id, component: newComponent)
                k += 1
            }
        }
        for k in matched.dropFirst().reversed() { items.remove(at: k) }
        return last - (matched.count - 1) + 1
    }

    // MARK: contexts

    struct ContextMatch {
        var positions: [Int]
        var records: [LookupRecord]
    }

    func matchContext(_ ctx: ContextSubtable, _ c: LookupContext, at i: Int, coverageIndex ci: Int) -> ContextMatch? {
        func run(_ input: [UInt16], _ back: [UInt16], _ ahead: [UInt16],
                 inputMatch: @escaping (UInt16, UInt16) -> Bool, backMatch: @escaping (UInt16, UInt16) -> Bool,
                 aheadMatch: @escaping (UInt16, UInt16) -> Bool) -> [Int]? {
            var positions = [i]
            for v in input {
                guard let j = next(after: positions[positions.count - 1], c, start: i, { inputMatch($0, v) }) else { return nil }
                positions.append(j)
            }
            var j = i
            for v in back {
                guard let p = previous(before: j, c, start: i, { backMatch($0, v) }) else { return nil }
                j = p
            }
            j = positions[positions.count - 1]
            for v in ahead {
                guard let p = next(after: j, c, start: i, context: true, { aheadMatch($0, v) }) else { return nil }
                j = p
            }
            return positions
        }
        switch ctx.kind {
        case .glyphs(let sets):
            guard ci < sets.count else { return nil }
            for rule in sets[ci] {
                if let p = run(rule.input, rule.backtrack, rule.lookahead, inputMatch: ==, backMatch: ==, aheadMatch: ==) {
                    return ContextMatch(positions: p, records: rule.records)
                }
            }
        case .classes(let backCD, let inputCD, let aheadCD, let sets):
            let cls = Int(inputCD(items[i].glyph))
            guard cls < sets.count else { return nil }
            for rule in sets[cls] {
                if let p = run(rule.input, rule.backtrack, rule.lookahead,
                               inputMatch: { inputCD($0) == $1 }, backMatch: { backCD($0) == $1 }, aheadMatch: { aheadCD($0) == $1 }) {
                    return ContextMatch(positions: p, records: rule.records)
                }
            }
        case .coverages(let back, let input, let ahead, let records):
            var positions = [i]
            for set in input {
                guard let j = next(after: positions[positions.count - 1], c, start: i, { set.contains($0) }) else { return nil }
                positions.append(j)
            }
            var j = i
            for set in back {
                guard let p = previous(before: j, c, start: i, { set.contains($0) }) else { return nil }
                j = p
            }
            j = positions[positions.count - 1]
            for set in ahead {
                guard let p = next(after: j, c, start: i, context: true, { set.contains($0) }) else { return nil }
                j = p
            }
            return ContextMatch(positions: positions, records: records)
        }
        return nil
    }

    /// Applies a context's nested lookups at the matched positions, keeping later positions
    /// valid as nested substitutions grow or shrink the buffer. Returns the position after
    /// the (adjusted) input match. Nested lookups keep the outer lookup's mask and joiner
    /// settings (hb recurse()).
    mutating func applyRecords(_ matched: [Int], _ records: [LookupRecord], _ c: LookupContext, depth: Int) -> Int {
        var positions = matched
        var end = matched[matched.count - 1] + 1
        for r in records {
            guard r.sequenceIndex < positions.count, r.lookupIndex < c.table.lookups.count, opsLeft > 0 else { continue }
            opsLeft -= 1
            let at = positions[r.sequenceIndex]
            guard at < items.count else { continue }
            let nested = c.with(c.table.lookups[r.lookupIndex])
            guard keeps(items[at], flag: nested.lookup.flag, markFilteringSet: nested.lookup.markFilteringSet) else { continue }
            let before = items.count
            if c.positioning {
                _ = position(nested, at: at, depth: depth + 1)
            } else {
                _ = substitute(nested, at: at, depth: depth + 1)
            }
            let delta = items.count - before
            guard delta != 0 else { continue }
            end += delta
            if delta > 0 {
                for k in positions.indices where positions[k] > at { positions[k] += delta }
            } else {
                // A ligature consumed glyphs after `at`: later positions that pointed into the
                // removed range collapse onto the glyph after the ligature.
                for k in positions.indices where positions[k] > at { positions[k] = max(at + 1, positions[k] + delta) }
            }
        }
        return max(end, matched[0] + 1)
    }

    // MARK: GPOS

    mutating func setAdvances() {
        positions = items.map { GlyphPosition(xAdvance: font.advance($0.glyph)) }
    }

    mutating func applyPositioning(_ c: LookupContext) {
        let lookup = c.lookup
        if let d = glyphDigest, !lookup.digest.mayIntersect(d) { return }
        var i = 0
        while i < items.count, opsLeft > 0 {
            opsLeft -= 1
            if items[i].mask & c.mask != 0, lookup.digest.mayHave(items[i].glyph), keeps(items[i], flag: lookup.flag, markFilteringSet: lookup.markFilteringSet),
               let next = position(c, at: i, depth: 0) {
                i = max(next, i + 1)
            } else {
                i += 1
            }
        }
    }

    /// MarkBasePos accept(): attach only to the first glyph of a MultipleSubst sequence.
    func acceptsMarks(_ k: Int) -> Bool {
        let it = items[k]
        if !it.multiplied || it.ligatureComponent == 0 || k == 0 { return true }
        let p = items[k - 1]
        return p.isMark || !p.multiplied || it.ligatureID != p.ligatureID || it.ligatureComponent != p.ligatureComponent + 1
    }

    /// MarkLigPos accept(): later pieces of a multiple substitution may have been ligated into
    /// a preceding ligature; marks attach to that.
    func acceptsLigatureMarks(_ k: Int) -> Bool {
        !items[k].multiplied || items[k].ligatureComponent == 0
    }

    /// The glyph a mark at `i` attaches to: the previous non-mark (by the lookup's mask and
    /// joiner rules), skipping later pieces of a multiple substitution not in `coverage`.
    func markBase(_ c: LookupContext, before i: Int, coverage: Coverage, ligature: Bool = false) -> Int? {
        var m = Matcher(c, context: false, syllable: 0)
        m.flag = .ignoreMarks
        m.markFilteringSet = 0
        var j = i
        while j > 0 {
            var r = match(items[j - 1], m, nil)
            if r == .match, !(ligature ? acceptsLigatureMarks(j - 1) : acceptsMarks(j - 1)),
               coverage.index(items[j - 1].glyph) == nil { r = .skip }
            if r != .skip { return r == .match ? j - 1 : nil }
            j -= 1
        }
        return nil
    }

    mutating func position(_ c: LookupContext, at i: Int, depth: Int) -> Int? {
        let lookup = c.lookup
        let g = items[i].glyph
        for k in lookup.coverages.indices {
            guard lookup.subtableDigests[k].mayHave(g), let ci = lookup.coverages[k]?.index(g) else { continue }
            let sub = lookup.subtables[k]
            switch sub {
            case .singlePosOne(_, let v):
                add(v, to: i)
                return i + 1
            case .singlePosList(_, let list):
                guard ci < list.count else { continue }
                add(list[ci], to: i)
                return i + 1
            case .pairGlyphs(_, let sets, let secondHasValue):
                guard ci < sets.count, let j = next(after: i, c, start: i, nil),
                      let (v1, v2) = sets[ci][items[j].glyph] else { continue }
                add(v1, to: i)
                add(v2, to: j)
                return secondHasValue ? j + 1 : j
            case .pairClasses(_, let cd1, let cd2, let values, let class2Count, let secondHasValue):
                guard let j = next(after: i, c, start: i, nil) else { continue }
                let c1 = Int(cd1(g)), c2 = Int(cd2(items[j].glyph))
                guard c1 < values.count, c2 < class2Count else { continue }
                let (v1, v2) = values[c1][c2]
                add(v1, to: i)
                add(v2, to: j)
                return secondHasValue ? j + 1 : j
            case .cursive(_, let records):
                // At the glyph with the entry anchor, join the previous glyph's exit anchor.
                guard ci < records.count, let entry = records[ci].entry,
                      let j = previous(before: i, c, start: i, context: false, nil),
                      let pj = lookup.coverages[k]?.index(items[j].glyph), pj < records.count, let exit = records[pj].exit else { continue }
                attachCursive(exit: exit, at: j, entry: entry, at: i, rightToLeft: lookup.flag.contains(.rightToLeft))
                return i + 1
            case .markToBase(_, let bases, let marks, let anchors):
                guard ci < marks.count, let k = markBase(c, before: i, coverage: bases),
                      let bi = bases.index(items[k].glyph), bi < anchors.count else { continue }
                let cls = marks[ci].markClass
                guard cls < anchors[bi].count, let a = anchors[bi][cls] else { continue }
                attachMark(i, to: k, base: a, mark: marks[ci].anchor)
                return i + 1
            case .markToLigature(_, let ligatures, let marks, let anchors):
                guard ci < marks.count, let k = markBase(c, before: i, coverage: ligatures, ligature: true),
                      let li = ligatures.index(items[k].glyph), li < anchors.count, !anchors[li].isEmpty else { continue }
                let components = anchors[li].count
                let mark = items[i], lig = items[k]
                let comp = (lig.ligatureID != 0 && lig.ligatureID == mark.ligatureID && mark.ligatureComponent > 0)
                    ? min(components, mark.ligatureComponent) - 1 : components - 1
                let cls = marks[ci].markClass
                guard cls < anchors[li][comp].count, let a = anchors[li][comp][cls] else { continue }
                attachMark(i, to: k, base: a, mark: marks[ci].anchor)
                return i + 1
            case .markToMark(_, let marks2, let marks, let anchors):
                guard ci < marks.count else { continue }
                var m = Matcher(c, context: false, syllable: 0)
                m.flag = Lookup.Flag(rawValue: lookup.flag.rawValue & ~0x000E)
                var k = i - 1
                var found: Int?
                while k >= 0 {
                    let r = match(items[k], m, nil)
                    if r == .skip { k -= 1; continue }
                    if r == .match { found = k }
                    break
                }
                guard let k = found, items[k].isMark else { continue }
                let a1 = items[i], a2 = items[k]
                // Marks on the same base, or the same ligature component; or one of them is itself a ligature.
                let same = a1.ligatureID == a2.ligatureID ? (a1.ligatureID == 0 || a1.ligatureComponent == a2.ligatureComponent)
                    : ((a1.ligatureID > 0 && a1.ligatureComponent == 0) || (a2.ligatureID > 0 && a2.ligatureComponent == 0))
                guard same, let mi = marks2.index(items[k].glyph), mi < anchors.count else { continue }
                let cls = marks[ci].markClass
                guard cls < anchors[mi].count, let a = anchors[mi][cls] else { continue }
                attachMark(i, to: k, base: a, mark: marks[ci].anchor)
                return i + 1
            case .context(let ctx):
                guard depth < Self.maxContextNesting, let match = matchContext(ctx, c, at: i, coverageIndex: ci) else { continue }
                return applyRecords(match.positions, match.records, c, depth: depth)
            default:
                continue
            }
        }
        return nil
    }

    mutating func add(_ v: ValueRecord, to i: Int) {
        positions[i].xOffset += v.xPlacement
        positions[i].yOffset += v.yPlacement
        positions[i].xAdvance += v.xAdvance
        positions[i].yAdvance += v.yAdvance
        if let lv = layoutVariations {
            positions[i].xOffset += lv.delta(v.xPlacementVariation)
            positions[i].yOffset += lv.delta(v.yPlacementVariation)
            positions[i].xAdvance += lv.delta(v.xAdvanceVariation)
        }
    }

    /// resolve_cross_offset: the base's offset across the line, through its cursive chain.
    /// `reversed`: the buffer is reversed, and the chains (AAT's) are in the original order.
    func crossOffset(_ base: Int, reversed: Bool = false) -> Int {
        var k = base
        var offset = positions[k].yOffset
        var steps = 1
        while steps < positions.count, positions[k].attachIsCursive, positions[k].attachChain != 0 {
            let parent = k + (reversed ? -positions[k].attachChain : positions[k].attachChain)
            guard parent >= 0, parent < positions.count else { break }
            k = parent
            offset += positions[k].yOffset
            steps += 1
        }
        return offset
    }

    mutating func attachMark(_ i: Int, to base: Int, base a: Anchor, mark m: Anchor) {
        if let lv = layoutVariations {
            let (ax, ay) = lv.point(a), (mx, my) = lv.point(m)
            positions[i].xOffset = Int((ax - mx).rounded())
            positions[i].yOffset = Int((ay - my).rounded()) + crossOffset(base)
        } else {
            positions[i].xOffset = a.x - m.x
            positions[i].yOffset = a.y - m.y + crossOffset(base)
        }
        positions[i].attachChain = base - i
        positions[i].attachIsCursive = false
    }

    /// apply_cursive_attachment: glyph `i` (exit anchor) joins glyph `j` (entry anchor).
    mutating func attachCursive(exit: Anchor, at i: Int, entry: Anchor, at j: Int, rightToLeft: Bool) {
        var exitX = exit.x, entryX = entry.x, rise = entry.y - exit.y
        if let lv = layoutVariations {
            let e = lv.point(exit), n = lv.point(entry)
            exitX = Int(e.x.rounded())
            entryX = Int(n.x.rounded())
            rise = Int((n.y - e.y).rounded())
        }
        if direction == .leftToRight {
            positions[i].xAdvance = exitX + positions[i].xOffset
            let d = entryX + positions[j].xOffset
            positions[j].xAdvance -= d
            positions[j].xOffset -= d
        } else {
            let d = exitX + positions[i].xOffset
            positions[i].xAdvance -= d
            positions[i].xOffset -= d
            positions[j].xAdvance = entryX + positions[j].xOffset
        }
        // The child aligns itself to its parent across the line.
        var child = i, parent = j
        var y = rise
        if !rightToLeft {
            swap(&child, &parent)
            y = -y
        }
        reverseCursiveMinorOffset(child, newParent: parent, depth: 0)
        positions[child].attachChain = parent - child
        positions[child].attachIsCursive = true
        positions[child].yOffset = y
        // If the parent was attached to the child, separate them (HarfBuzz #2469).
        if positions[parent].attachChain == -positions[child].attachChain {
            positions[parent].attachChain = 0
            positions[parent].yOffset = 0
        }
    }

    /// reverse_cursive_minor_offset: if `i` was already attached, reverse its old chain so
    /// that tree hangs off the new parent.
    mutating func reverseCursiveMinorOffset(_ i: Int, newParent: Int, depth: Int) {
        guard depth <= Self.maxNesting else { return }
        let chain = positions[i].attachChain
        guard chain != 0, positions[i].attachIsCursive else { return }
        positions[i].attachChain = 0
        let j = i + chain
        guard j >= 0, j < positions.count, j != newParent else { return }
        reverseCursiveMinorOffset(j, newParent: newParent, depth: depth + 1)
        positions[j].yOffset = -positions[i].yOffset
        positions[j].attachChain = -chain
        positions[j].attachIsCursive = true
    }

    // MARK: finishing

    mutating func zeroMarkWidths(adjustOffsets: Bool) {
        for i in items.indices where items[i].isMark {
            if adjustOffsets {
                positions[i].xOffset -= positions[i].xAdvance
                positions[i].yOffset -= positions[i].yAdvance
            }
            positions[i].xAdvance = 0
            positions[i].yAdvance = 0
        }
    }

    mutating func zeroDefaultIgnorableWidths() {
        for i in items.indices where items[i].isDefaultIgnorable {
            positions[i].xAdvance = 0
            positions[i].yAdvance = 0
            positions[i].xOffset = 0
            positions[i].yOffset = 0
        }
    }

    /// position_finish_offsets: attached glyphs take the offsets of their parents.
    mutating func propagateAttachments() {
        for i in items.indices where positions[i].attachChain != 0 { propagate(i, depth: Self.maxNesting) }
    }

    mutating func propagate(_ i: Int, depth: Int) {
        let chain = positions[i].attachChain
        let cursive = positions[i].attachIsCursive
        positions[i].attachChain = 0
        let j = i + chain
        guard j >= 0, j < positions.count, depth > 0 else { return }
        if positions[j].attachChain != 0 { propagate(j, depth: depth - 1) }
        if cursive {
            positions[i].yOffset += positions[j].yOffset
            return
        }
        positions[i].xOffset += positions[j].xOffset  // y was resolved when the mark attached
        opsLeft -= abs(i - j)
        if j < i {
            if direction == .leftToRight {
                for k in j..<i {
                    positions[i].xOffset -= positions[k].xAdvance
                    positions[i].yOffset -= positions[k].yAdvance
                }
            } else {
                for k in (j + 1)...i {
                    positions[i].xOffset += positions[k].xAdvance
                    positions[i].yOffset += positions[k].yAdvance
                }
            }
        } else {
            if direction == .leftToRight {
                for k in i..<j {
                    positions[i].xOffset += positions[k].xAdvance
                    positions[i].yOffset += positions[k].yAdvance
                }
            } else {
                for k in (i + 1)...j {
                    positions[i].xOffset -= positions[k].xAdvance
                    positions[i].yOffset -= positions[k].yAdvance
                }
            }
        }
    }

    /// hb_ot_hide_default_ignorables: the space glyph with zero advance, or removed when the
    /// font has no space.
    mutating func hideDefaultIgnorables() {
        guard items.contains(where: \.isDefaultIgnorable) else { return }
        let invisible = font.glyph(for: " ")
        if invisible != 0 {
            for i in items.indices where items[i].isDefaultIgnorable { items[i].glyph = invisible }
            return
        }
        var i = 0
        while i < items.count {
            if items[i].isDefaultIgnorable { deleteGlyph(at: i) } else { i += 1 }
        }
    }

    func output() -> [ShapedGlyph] {
        var out: [ShapedGlyph] = []
        out.reserveCapacity(items.count)
        for (it, p) in zip(items, positions) {
            out.append(ShapedGlyph(glyph: it.glyph, cluster: it.cluster, xAdvance: p.xAdvance, yAdvance: p.yAdvance,
                                   xOffset: p.xOffset, yOffset: p.yOffset))
        }
        return out
    }
}
