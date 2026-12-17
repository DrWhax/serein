// The glyph buffer and the GSUB / GPOS lookup engine.

struct ShapingBuffer {
    struct Item {
        var glyph: UInt16
        var cluster: Int
        var codepoint: UInt32
        var glyphClass: GlyphDefinitions.GlyphClass
        var defaultIgnorable: Bool
        var isZWJ: Bool
        var isZWNJ: Bool
        var isHidden: Bool
        /// Ligature bookkeeping for mark-to-ligature attachment (HarfBuzz lig_props).
        var ligatureID: Int = 0
        var ligatureComponent: Int = 0
        var ligatureComponents: Int = 0
        var multiplied: Bool = false
    }

    struct Position {
        var xAdvance = 0, yAdvance = 0, xOffset = 0, yOffset = 0
        /// Relative index of the glyph this one attaches to (0: none).
        var attachChain = 0
        var attachIsMark = false
        var attachIsCursive = false
    }

    let font: OpenTypeFont
    let direction: TextDirection
    var items: [Item] = []
    var positions: [Position] = []
    let maxLength: Int
    var opsLeft: Int
    var nextLigatureID = 1
    let scalars: [Unicode.Scalar]
    let clusters: [Int]
    static let maxNesting = 8

    init(font: OpenTypeFont, request: ShapingRequest) {
        self.font = font
        direction = request.direction
        scalars = request.scalars
        clusters = request.clusters.count == request.scalars.count ? request.clusters : Array(0..<request.scalars.count)
        maxLength = max(8192, request.scalars.count * 32)
        opsLeft = max(16384, request.scalars.count * 1024)
    }

    // MARK: 1. clusters and nominal glyphs

    mutating func mapGlyphs() {
        // Grapheme clusters (HarfBuzz cluster level 0): continuation code points join the
        // cluster before them.
        var merged = clusters
        var previousWasZWJ = false
        var regionalRun = 0
        for i in scalars.indices {
            let s = scalars[i]
            let regional = (0x1F1E6...0x1F1FF).contains(s.value)
            regionalRun = regional ? regionalRun + 1 : 0
            if i > 0, Self.isContinuation(s, afterZWJ: previousWasZWJ) || (regional && regionalRun % 2 == 0) {
                merged[i] = min(merged[i - 1], merged[i])
            }
            previousWasZWJ = s.value == 0x200D
        }
        let font = self.font
        let normalized = Normalizer.normalize(zip(scalars, merged).map { Normalizer.Char(scalar: $0.value, cluster: $1) },
                                              has: { Unicode.Scalar($0).map(font.hasGlyph) ?? false })
        let chars = normalized.compactMap { c in Unicode.Scalar(c.scalar).map { ($0, c.cluster) } }
        var i = 0
        while i < chars.count {
            let (s, cluster) = chars[i]
            var glyph = font.glyph(for: s)
            var consumed = 1
            // A variation selector with a cmap-14 variant is consumed by the base (HarfBuzz
            // replace_glyphs(2, 1)); otherwise both pass on and the selector is hidden later.
            if i + 1 < chars.count, Self.isVariationSelector(chars[i + 1].0), let v = font.glyph(for: s, variationSelector: chars[i + 1].0) {
                glyph = v
                consumed = 2
            }
            append(scalar: s, glyph: glyph, cluster: cluster)
            i += consumed
        }
    }

    private mutating func append(scalar s: Unicode.Scalar, glyph: UInt16, cluster: Int) {
        let p = s.properties
        let gdef = font.gdef
        let cls: GlyphDefinitions.GlyphClass
        if gdef.hasGlyphClasses {
            cls = gdef.glyphClass(glyph)
        } else {
            cls = Self.isMarkCategory(p.generalCategory) ? .mark : .base
        }
        items.append(Item(glyph: glyph, cluster: cluster, codepoint: s.value, glyphClass: cls,
                          defaultIgnorable: p.isDefaultIgnorableCodePoint, isZWJ: s.value == 0x200D, isZWNJ: s.value == 0x200C,
                          isHidden: s.value == 0x034F || (0x180B...0x180D).contains(s.value) || s.value == 0x180F || (0xE0020...0xE007F).contains(s.value)))
    }

    static func isMarkCategory(_ c: Unicode.GeneralCategory) -> Bool {
        c == .nonspacingMark || c == .spacingMark || c == .enclosingMark
    }

    static func isVariationSelector(_ s: Unicode.Scalar) -> Bool {
        (0xFE00...0xFE0F).contains(s.value) || (0xE0100...0xE01EF).contains(s.value) || (0x180B...0x180D).contains(s.value) || s.value == 0x180F
    }

    static func isContinuation(_ s: Unicode.Scalar, afterZWJ: Bool) -> Bool {
        let p = s.properties
        if isMarkCategory(p.generalCategory) { return true }
        if s.value == 0x200D || (0x1F3FB...0x1F3FF).contains(s.value) || (0xE0020...0xE007F).contains(s.value) || (0xFF9E...0xFF9F).contains(s.value) {
            return true
        }
        // Extended_Pictographic is not in the standard library: emoji above ASCII (a generated table replaces this).
        return afterZWJ && p.isEmoji && s.value > 0x7F
    }

    // MARK: skipping (HarfBuzz skippy_iter)

    enum Skip { case no, maybe, yes }

    func skip(_ item: Item, _ lookup: Lookup, positioning: Bool, context: Bool) -> Skip {
        if !keeps(item, flag: lookup.flag, markFilteringSet: lookup.markFilteringSet) { return .yes }
        if item.defaultIgnorable {
            // HarfBuzz: ZWNJ is transparent in GPOS and in GSUB backtrack/lookahead, but blocks
            // GSUB input; ZWJ is always transparent (auto-zwj); hidden glyphs (CGJ, FVS, tags)
            // only in GPOS.
            let ignoreZWNJ = positioning || context
            if (ignoreZWNJ || !item.isZWNJ) && (positioning || !item.isHidden) { return .maybe }
        }
        return .no
    }

    /// GDEF/lookup-flag filtering (check_glyph_property).
    func keeps(_ item: Item, flag: Lookup.Flag, markFilteringSet: Int) -> Bool {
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

    /// The next position after `from` that is not skipped, matching `matches` (nil if the
    /// sequence cannot continue). A "maybe" glyph is used if it matches, else skipped.
    /// `anyGlyph`: no match function (HarfBuzz's plain next()): the first glyph not skipped.
    func next(after from: Int, _ lookup: Lookup, positioning: Bool, context: Bool = false, anyGlyph: Bool = false,
              _ matches: (UInt16) -> Bool = { _ in false }) -> Int? {
        var j = from + 1
        while j < items.count {
            let s = skip(items[j], lookup, positioning: positioning, context: context)
            if s == .yes { j += 1; continue }
            if anyGlyph { if s == .no { return j } } else if matches(items[j].glyph) { return j }
            if s == .maybe { j += 1; continue }
            return nil
        }
        return nil
    }

    func previous(before from: Int, _ lookup: Lookup, positioning: Bool, _ matches: (UInt16) -> Bool) -> Int? {
        var j = from - 1
        while j >= 0 {
            let s = skip(items[j], lookup, positioning: positioning, context: true)
            if s == .yes { j -= 1; continue }
            if matches(items[j].glyph) { return j }
            if s == .maybe { j -= 1; continue }
            return nil
        }
        return nil
    }

    // MARK: 3. GSUB

    mutating func applySubstitution(_ table: LayoutTable, lookup index: Int, value: Int) {
        let lookup = table.lookups[index]
        if lookup.type == 8 {
            var i = items.count - 1
            while i >= 0 {
                if keeps(items[i], flag: lookup.flag, markFilteringSet: lookup.markFilteringSet) { _ = substituteReverse(lookup, at: i) }
                i -= 1
            }
            return
        }
        var i = 0
        while i < items.count, opsLeft > 0 {
            opsLeft -= 1
            if keeps(items[i], flag: lookup.flag, markFilteringSet: lookup.markFilteringSet),
               let next = substitute(table, lookup, at: i, value: value, depth: 0) {
                i = next
            } else {
                i += 1
            }
        }
    }

    /// Applies the first subtable that matches at `i`; returns the position to continue at.
    mutating func substitute(_ table: LayoutTable, _ lookup: Lookup, at i: Int, value: Int, depth: Int) -> Int? {
        let g = items[i].glyph
        for sub in lookup.subtables {
            guard let cov = sub.firstCoverage, let ci = cov.index(g) else { continue }
            switch sub {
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
                let alt = max(1, value)
                guard alt <= sets[ci].count else { continue }
                replace(i, with: sets[ci][alt - 1])
                return i + 1
            case .ligature(_, let sets):
                guard ci < sets.count else { continue }
                for lig in sets[ci] {
                    var matched = [i]
                    var ok = true
                    for comp in lig.components {
                        guard let j = next(after: matched[matched.count - 1], lookup, positioning: false, { $0 == comp }) else {
                            ok = false
                            break
                        }
                        matched.append(j)
                    }
                    if ok { return ligate(matched, glyph: lig.glyph) }
                }
                continue
            case .context(let ctx):
                guard depth < Self.maxNesting, let match = matchContext(ctx, lookup, at: i, coverageIndex: ci, positioning: false) else { continue }
                return applyRecords(match.positions, match.records, table, depth: depth, positioning: false)
            default:
                continue
            }
        }
        return nil
    }

    mutating func substituteReverse(_ lookup: Lookup, at i: Int) -> Bool {
        for sub in lookup.subtables {
            guard case .reverseChain(let back, let cov, let ahead, let substitutes) = sub, let ci = cov.index(items[i].glyph), ci < substitutes.count else { continue }
            var j = i
            var ok = true
            for c in back {
                guard let p = previous(before: j, lookup, positioning: false, { c.contains($0) }) else { ok = false; break }
                j = p
            }
            j = i
            if ok {
                for c in ahead {
                    guard let p = next(after: j, lookup, positioning: false, context: true, { c.contains($0) }) else { ok = false; break }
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

    mutating func replace(_ i: Int, with glyph: UInt16) {
        items[i].glyph = glyph
        items[i].defaultIgnorable = false
        if font.gdef.hasGlyphClasses { items[i].glyphClass = font.gdef.glyphClass(glyph) }
    }

    mutating func expand(_ i: Int, into glyphs: [UInt16]) -> Int {
        guard items.count - 1 + glyphs.count <= maxLength else { return i + 1 }
        if glyphs.isEmpty {
            items.remove(at: i)
            return i
        }
        let base = items[i]
        var out: [Item] = []
        for (k, g) in glyphs.enumerated() {
            var it = base
            it.glyph = g
            it.defaultIgnorable = false
            if font.gdef.hasGlyphClasses { it.glyphClass = font.gdef.glyphClass(g) }
            it.multiplied = glyphs.count > 1
            it.ligatureComponent = glyphs.count > 1 ? k + 1 : base.ligatureComponent
            out.append(it)
        }
        items.replaceSubrange(i...i, with: out)
        return i + glyphs.count
    }

    /// Replaces the matched components with the ligature glyph; glyphs skipped between them
    /// (marks) stay, tagged with the component they follow. Clusters merge across the range.
    mutating func ligate(_ matched: [Int], glyph: UInt16) -> Int {
        let first = matched[0], last = matched[matched.count - 1]
        let cluster = items[first...last].map(\.cluster).min() ?? items[first].cluster
        for k in first...last { items[k].cluster = cluster }
        let allMarks = matched.allSatisfy { items[$0].glyphClass == .mark }
        let id = allMarks ? 0 : nextLigatureID
        if !allMarks { nextLigatureID = nextLigatureID % 255 + 1 }
        var component = 0
        var m = 0
        for k in first...last {
            if m < matched.count, matched[m] == k {
                component += 1
                m += 1
            } else if items[k].glyphClass == .mark, id != 0 {
                items[k].ligatureID = id
                items[k].ligatureComponent = component
            }
        }
        items[first].glyph = glyph
        items[first].defaultIgnorable = false
        items[first].glyphClass = font.gdef.hasGlyphClasses ? font.gdef.glyphClass(glyph) : (allMarks ? .mark : .ligature)
        items[first].ligatureID = id
        items[first].ligatureComponent = 0
        items[first].ligatureComponents = matched.count
        for k in matched.dropFirst().reversed() { items.remove(at: k) }
        return last - (matched.count - 1) + 1
    }

    // MARK: contexts

    struct ContextMatch {
        var positions: [Int]
        var records: [LookupRecord]
    }

    func matchContext(_ ctx: ContextSubtable, _ lookup: Lookup, at i: Int, coverageIndex ci: Int, positioning: Bool) -> ContextMatch? {
        func run(_ input: [UInt16], _ back: [UInt16], _ ahead: [UInt16],
                 inputMatch: (UInt16, UInt16) -> Bool, backMatch: (UInt16, UInt16) -> Bool, aheadMatch: (UInt16, UInt16) -> Bool) -> [Int]? {
            var positions = [i]
            for v in input {
                guard let j = next(after: positions[positions.count - 1], lookup, positioning: positioning, { inputMatch($0, v) }) else { return nil }
                positions.append(j)
            }
            var j = i
            for v in back {
                guard let p = previous(before: j, lookup, positioning: positioning, { backMatch($0, v) }) else { return nil }
                j = p
            }
            j = positions[positions.count - 1]
            for v in ahead {
                guard let p = next(after: j, lookup, positioning: positioning, context: true, { aheadMatch($0, v) }) else { return nil }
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
            for c in input {
                guard let j = next(after: positions[positions.count - 1], lookup, positioning: positioning, { c.contains($0) }) else { return nil }
                positions.append(j)
            }
            var j = i
            for c in back {
                guard let p = previous(before: j, lookup, positioning: positioning, { c.contains($0) }) else { return nil }
                j = p
            }
            j = positions[positions.count - 1]
            for c in ahead {
                guard let p = next(after: j, lookup, positioning: positioning, context: true, { c.contains($0) }) else { return nil }
                j = p
            }
            return ContextMatch(positions: positions, records: records)
        }
        return nil
    }

    /// Applies a context's nested lookups at the matched positions, keeping later positions
    /// valid as nested substitutions grow or shrink the buffer. Returns the position after
    /// the (adjusted) input match.
    mutating func applyRecords(_ matched: [Int], _ records: [LookupRecord], _ table: LayoutTable, depth: Int, positioning: Bool) -> Int {
        var positions = matched
        var end = matched[matched.count - 1] + 1
        for r in records {
            guard r.sequenceIndex < positions.count, r.lookupIndex < table.lookups.count, opsLeft > 0 else { continue }
            opsLeft -= 1
            let at = positions[r.sequenceIndex]
            guard at < items.count else { continue }
            let nested = table.lookups[r.lookupIndex]
            guard keeps(items[at], flag: nested.flag, markFilteringSet: nested.markFilteringSet) else { continue }
            let before = items.count
            if positioning {
                _ = position(table, nested, at: at, value: 1, depth: depth + 1)
            } else {
                _ = substitute(table, nested, at: at, value: 1, depth: depth + 1)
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

    // MARK: 4. advances and GPOS

    mutating func setAdvances() {
        positions = items.map { Position(xAdvance: font.advance($0.glyph)) }
    }

    mutating func applyPositioning(_ table: LayoutTable, lookup index: Int, value: Int) {
        let lookup = table.lookups[index]
        var i = 0
        while i < items.count, opsLeft > 0 {
            opsLeft -= 1
            if keeps(items[i], flag: lookup.flag, markFilteringSet: lookup.markFilteringSet),
               let next = position(table, lookup, at: i, value: value, depth: 0) {
                i = max(next, i + 1)
            } else {
                i += 1
            }
        }
    }

    mutating func position(_ table: LayoutTable, _ lookup: Lookup, at i: Int, value: Int, depth: Int) -> Int? {
        let g = items[i].glyph
        for sub in lookup.subtables {
            guard let cov = sub.firstCoverage, let ci = cov.index(g) else { continue }
            switch sub {
            case .singlePosOne(_, let v):
                add(v, to: i)
                return i + 1
            case .singlePosList(_, let list):
                guard ci < list.count else { continue }
                add(list[ci], to: i)
                return i + 1
            case .pairGlyphs(_, let sets, let secondHasValue):
                guard ci < sets.count, let j = next(after: i, lookup, positioning: true, anyGlyph: true),
                      let (v1, v2) = sets[ci][items[j].glyph] else { continue }
                add(v1, to: i)
                add(v2, to: j)
                return secondHasValue ? j + 1 : j
            case .pairClasses(_, let cd1, let cd2, let values, let class2Count, let secondHasValue):
                guard let j = next(after: i, lookup, positioning: true, anyGlyph: true) else { continue }
                let c1 = Int(cd1(g)), c2 = Int(cd2(items[j].glyph))
                guard c1 < values.count, c2 < class2Count else { continue }
                let (v1, v2) = values[c1][c2]
                add(v1, to: i)
                add(v2, to: j)
                return secondHasValue ? j + 1 : j
            case .cursive(_, let records):
                guard ci < records.count, let exit = records[ci].exit,
                      let j = next(after: i, lookup, positioning: true, anyGlyph: true),
                      let cj = sub.firstCoverage?.index(items[j].glyph), cj < records.count, let entry = records[cj].entry else { continue }
                attachCursive(from: i, exit: exit, to: j, entry: entry, rightToLeft: lookup.flag.contains(.rightToLeft))
                return j
            case .markToBase(_, let bases, let marks, let anchors):
                guard ci < marks.count else { continue }
                // The base: the previous glyph that is not a mark (and not the tail of a multiple substitution).
                var k = i - 1
                while k >= 0 {
                    let it = items[k]
                    if it.glyphClass != .mark && !(it.multiplied && it.ligatureComponent > 1) && keeps(it, flag: lookup.flag, markFilteringSet: lookup.markFilteringSet) { break }
                    k -= 1
                }
                guard k >= 0, let bi = bases.index(items[k].glyph), bi < anchors.count else { continue }
                let cls = marks[ci].markClass
                guard cls < anchors[bi].count, let a = anchors[bi][cls] else { continue }
                attachMark(i, to: k, base: a, mark: marks[ci].anchor)
                return i + 1
            case .markToLigature(_, let ligatures, let marks, let anchors):
                guard ci < marks.count else { continue }
                var k = i - 1
                while k >= 0, items[k].glyphClass == .mark || !keeps(items[k], flag: lookup.flag, markFilteringSet: lookup.markFilteringSet) { k -= 1 }
                guard k >= 0, let li = ligatures.index(items[k].glyph), li < anchors.count, !anchors[li].isEmpty else { continue }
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
                var k = i - 1
                let filter = Lookup.Flag(rawValue: lookup.flag.rawValue & ~0x000E)
                while k >= 0, !keeps(items[k], flag: filter, markFilteringSet: lookup.markFilteringSet) { k -= 1 }
                guard k >= 0, items[k].glyphClass == .mark else { continue }
                let a1 = items[i], a2 = items[k]
                // Marks on the same base, or the same ligature component; or one of them is itself a ligature.
                let same = a1.ligatureID == a2.ligatureID ? (a1.ligatureID == 0 || a1.ligatureComponent == a2.ligatureComponent)
                    : ((a1.ligatureID > 0 && a1.ligatureComponent == 0) || (a2.ligatureID > 0 && a2.ligatureComponent == 0))
                guard same else { continue }
                guard let mi = marks2.index(items[k].glyph), mi < anchors.count else { continue }
                let cls = marks[ci].markClass
                guard cls < anchors[mi].count, let a = anchors[mi][cls] else { continue }
                attachMark(i, to: k, base: a, mark: marks[ci].anchor)
                return i + 1
            case .context(let ctx):
                guard depth < Self.maxNesting, let match = matchContext(ctx, lookup, at: i, coverageIndex: ci, positioning: true) else { continue }
                return applyRecords(match.positions, match.records, table, depth: depth, positioning: true)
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
    }

    mutating func attachMark(_ i: Int, to base: Int, base a: Anchor, mark m: Anchor) {
        positions[i].xOffset = a.x - m.x
        positions[i].yOffset = a.y - m.y
        positions[i].attachChain = base - i
        positions[i].attachIsMark = true
        positions[i].attachIsCursive = false
    }

    mutating func attachCursive(from i: Int, exit: Anchor, to j: Int, entry: Anchor, rightToLeft: Bool) {
        // Horizontal: the advance of the first glyph ends at its exit anchor (LTR).
        if direction == .leftToRight {
            positions[i].xAdvance = exit.x + positions[i].xOffset
            let d = entry.x + positions[j].xOffset
            positions[j].xAdvance -= d
            positions[j].xOffset -= d
        } else {
            let d = exit.x + positions[i].xOffset
            positions[i].xAdvance -= d
            positions[i].xOffset -= d
            positions[j].xAdvance = entry.x + positions[j].xOffset
        }
        // The child (by the lookup's RightToLeft flag) moves vertically to meet its parent.
        let (child, parent, y) = rightToLeft ? (i, j, exit.y - entry.y) : (j, i, entry.y - exit.y)
        positions[child].attachChain = parent - child
        positions[child].attachIsCursive = true
        positions[child].attachIsMark = false
        positions[child].yOffset = -y
    }

    // MARK: finishing

    mutating func finishPositions() {
        // Zero mark widths by GDEF (late), and default ignorables.
        for i in items.indices {
            if items[i].glyphClass == .mark {
                positions[i].xAdvance = 0
                positions[i].yAdvance = 0
            }
            if items[i].defaultIgnorable {
                positions[i].xAdvance = 0
                positions[i].yAdvance = 0
                positions[i].xOffset = 0
                positions[i].yOffset = 0
            }
        }
        // Propagate attachment offsets (parents first).
        var done = [Bool](repeating: false, count: items.count)
        for i in items.indices { propagate(i, &done, depth: 0) }
        // Hide default ignorables: the space glyph with zero advance (or removed when the font has none).
        let invisible = font.glyph(for: " ")
        if invisible != 0 {
            for i in items.indices where items[i].defaultIgnorable { items[i].glyph = invisible }
        } else {
            var k = 0
            for i in items.indices where !items[i].defaultIgnorable {
                items[k] = items[i]
                positions[k] = positions[i]
                k += 1
            }
            items.removeSubrange(k...)
            positions.removeSubrange(k...)
        }
    }

    mutating func propagate(_ i: Int, _ done: inout [Bool], depth: Int) {
        guard !done[i] else { return }
        done[i] = true
        let chain = positions[i].attachChain
        let j = i + chain
        guard chain != 0, j >= 0, j < positions.count, depth < 64 else { return }
        propagate(j, &done, depth: depth + 1)
        if positions[i].attachIsCursive {
            positions[i].yOffset += positions[j].yOffset
            return
        }
        positions[i].xOffset += positions[j].xOffset
        positions[i].yOffset += positions[j].yOffset
        if direction == .leftToRight {
            if j < i { for k in j..<i { positions[i].xOffset -= positions[k].xAdvance; positions[i].yOffset -= positions[k].yAdvance } }
        } else {
            if j < i { for k in (j + 1)...i { positions[i].xOffset += positions[k].xAdvance; positions[i].yOffset += positions[k].yAdvance } }
        }
    }

    func output() -> [ShapedGlyph] {
        var out: [ShapedGlyph] = []
        out.reserveCapacity(items.count)
        for (it, p) in zip(items, positions) {
            out.append(ShapedGlyph(glyph: it.glyph, cluster: it.cluster, xAdvance: p.xAdvance, yAdvance: p.yAdvance, xOffset: p.xOffset, yOffset: p.yOffset))
        }
        return direction == .rightToLeft ? out.reversed() : out
    }
}
