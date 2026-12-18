// Whether a plan shapes text the same word by word: Blink's word shape cache condition
// (HarfBuzzFace::HasSpaceInLigaturesOrKerning), made exact for this shaper. Text split after
// a run of U+0020 shapes as the whole when
//   - the shaper is the default one, left to right, with no morx, kerx or legacy kern (state
//     machines and AAT contexts are not inspected), and no `rand` lookups (their state runs
//     through the buffer);
//   - no GSUB or GPOS lookup the plan applies, or any lookup those call, can match the space
//     glyph (a coverage, a class its rules use, a pair's second glyph or class row with values,
//     a ligature component) or skip over it (lookup flags against its glyph class).
// Then no match spans a space, so each word sees only its own glyphs. The split itself must
// fall where a new cluster starts (see Typesetter.shapeWords).

extension ShapePlan {
    /// Why words cannot be shaped alone, or nil when they can.
    static func wordSeparationBlocker(font: OpenTypeFont, map: ShapeMap, direction: TextDirection, shaper: any ComplexShaper,
                                      applyMorx: Bool, applyKerx: Bool, applyKern: Bool, fallbackGlyphClasses: Bool) -> String? {
        guard direction == .leftToRight, shaper is DefaultShaper, !applyMorx, !applyKerx, !applyKern else { return "shaper" }
        let space = font.glyph(for: " ")
        let spaceClass: GlyphDefinitions.GlyphClass = fallbackGlyphClasses ? .base : font.gdef.glyphClass(space)
        if spaceClass == .mark || spaceClass == .component { return "space class" }
        for (t, table) in [font.gsub, font.gpos].enumerated() {
            guard let table else { continue }
            if map.lookups[t].contains(where: \.random) { return "rand" }
            var pending = map.lookups[t].map(\.index)
            var seen = Set<Int>()
            while let index = pending.popLast() {
                guard index < table.lookups.count, seen.insert(index).inserted else { continue }
                let lookup = table.lookups[index]
                let flag = lookup.flag
                if spaceClass == .base && flag.contains(.ignoreBaseGlyphs) { return "\(t) lookup \(index) skips bases" }
                if spaceClass == .ligature && flag.contains(.ignoreLigatures) { return "\(t) lookup \(index) skips ligatures" }
                for (k, sub) in lookup.subtables.enumerated() {
                    if sub.mayInvolve(space) { return "\(t) lookup \(index) subtable \(k) type \(lookup.type)" }
                    if case .context(let ctx) = sub { pending += ctx.nestedLookups }
                }
            }
        }
        return nil
    }
}

extension ContextSubtable {
    var nestedLookups: [Int] {
        switch kind {
        case .glyphs(let rules), .classes(_, _, _, let rules): rules.flatMap { $0.flatMap { $0.records.map(\.lookupIndex) } }
        case .coverages(_, _, _, let records): records.map(\.lookupIndex)
        }
    }
}

extension Subtable {
    /// Whether matching this subtable can read glyph `g` at any position.
    func mayInvolve(_ g: UInt16) -> Bool {
        switch self {
        case .singleDelta(let c, _), .singleList(let c, _), .multiple(let c, _), .alternate(let c, _),
             .singlePosOne(let c, _), .singlePosList(let c, _), .cursive(let c, _):
            return c.contains(g)
        case .ligature(let c, let sets):
            return c.contains(g) || sets.contains { $0.contains { $0.components.contains(g) } }
        case .reverseChain(let backtrack, let c, let lookahead, _):
            return c.contains(g) || backtrack.contains { $0.contains(g) } || lookahead.contains { $0.contains(g) }
        case .pairGlyphs(let c, let sets, _):
            return c.contains(g) || sets.contains { $0[g] != nil }
        case .pairClasses(let c, _, let class2, let rows, _, _):
            // Class 0 is every glyph not listed: a row with values there pairs with g too.
            let k = Int(class2(g))
            return c.contains(g) || rows.contains { k < $0.count && ($0[k].0 != .zero || $0[k].1 != .zero) }
        case .markToBase(let marks, let bases, _, _), .markToLigature(let marks, let bases, _, _), .markToMark(let marks, let bases, _, _):
            return marks.contains(g) || bases.contains(g)
        case .context(let ctx):
            if ctx.coverage.contains(g) { return true }
            switch ctx.kind {
            case .glyphs(let rules):
                return rules.contains { $0.contains { $0.backtrack.contains(g) || $0.input.contains(g) || $0.lookahead.contains(g) } }
            case .classes(let backtrack, let input, let lookahead, let rules):
                let b = backtrack(g), i = input(g), l = lookahead(g)
                // The first input position is by coverage; the rule set index is its class.
                return rules.contains { $0.contains { $0.backtrack.contains(b) || $0.input.contains(i) || $0.lookahead.contains(l) } }
            case .coverages(let backtrack, let input, let lookahead, _):
                return (backtrack + input + lookahead).contains { $0.contains(g) }
            }
        case .unsupported:
            return true
        }
    }
}
