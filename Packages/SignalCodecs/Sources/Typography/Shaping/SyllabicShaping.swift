// Helpers shared by the syllable-based shapers (Indic, Khmer, Myanmar, USE).
//
// Ported from HarfBuzz 15.2 (hb-ot-shaper-syllabic.cc, hb-ot-shaper-vowel-constraints.cc,
// hb_ot_layout_lookup_would_substitute; MIT licence, Copyright © 2011–2015 Google, Inc. and
// others).

/// A node of the vowel-constraint trie (gen-vowel-constraints.py ConstraintSet): either the
/// rest of one prohibited sequence, or a branch on the next code point.
indirect enum VowelConstraint: Sendable {
    case list([UInt32])
    case map([UInt32: VowelConstraint])
}

enum SyllabicData {
    /// The Indic category and position of a code point (hb_indic_get_categories).
    static func indic(_ u: UInt32) -> (category: UInt8, position: UInt8) {
        let v = lookup(ComplexShapingTables.indic, u) ?? (14 << 8)
        return (UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8))
    }

    /// The USE category of a code point (hb_use_get_category).
    static func use(_ u: UInt32) -> UInt8 {
        UInt8(truncatingIfNeeded: lookup(ComplexShapingTables.use, u) ?? 0)
    }

    private static func lookup(_ table: [UInt64], _ u: UInt32) -> UInt64? {
        let key = UInt64(u)
        var lo = 0, hi = table.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let e = table[mid]
            if (e >> 21) & 0x1FFFFF < key {
                lo = mid + 1
            } else if e & 0x1FFFFF > key {
                hi = mid
            } else {
                return e >> 42
            }
        }
        return nil
    }
}

extension ShapingBuffer {
    static let maxSyllableLength = 64

    /// _hb_next_syllable: the end of the syllable starting at `start`, at most 64 glyphs on.
    func nextSyllable(_ start: Int) -> Int {
        let limit = start + min(items.count - start, Self.maxSyllableLength)
        let s = items[start].syllable
        var end = start + 1
        while end < limit && items[end].syllable == s { end += 1 }
        return end
    }

    /// hb_syllabic_record_cut: a syllable longer than 64 glyphs is split into pieces whose
    /// serials differ, so walks before and after substitution see the same pieces; the pieces
    /// share one cluster.
    mutating func recordCut(_ start: Int, _ end: Int) {
        guard end - start >= Self.maxSyllableLength else { return }
        let syllable = items[start].syllable
        guard end < items.count, items[end].syllable == syllable else { return }
        var syllableEnd = end
        while syllableEnd < items.count && items[syllableEnd].syllable == syllable { syllableEnd += 1 }
        mergeClusters(start..<syllableEnd)
        let previousSerial = start > 0 ? items[start - 1].syllable >> 4 : 0
        let lastSerial = syllable >> 4
        var serials: [UInt8] = []
        var serial: UInt8 = 1
        for _ in 0..<2 {
            while serial == previousSerial || serial == lastSerial { serial += 1 }
            serials.append(serial)
            serial += 1
        }
        var s = start, j = 0
        while syllableEnd - s > Self.maxSyllableLength {
            let e = s + Self.maxSyllableLength
            for i in s..<e { items[i].syllable = serials[j] << 4 | (syllable & 0x0F) }
            s = e
            j ^= 1
        }
    }

    /// hb_syllabic_insert_dotted_circles: a dotted circle starts each broken syllable (after a
    /// leading repha, if `repha` is given). Returns whether any went in.
    @discardableResult
    mutating func insertDottedCircles(brokenType: UInt8, category: UInt8, repha: UInt8?, position: UInt8?) -> Bool {
        guard items.contains(where: { $0.syllable & 0x0F == brokenType }), let glyph = nominalGlyph(0x25CC) else { return false }
        var out: [GlyphInfo] = []
        out.reserveCapacity(items.count + 8)
        var lastSyllable: UInt8 = 0
        var i = 0
        while i < items.count {
            let syllable = items[i].syllable
            if lastSyllable != syllable && syllable & 0x0F == brokenType && out.count < maxLength {
                lastSyllable = syllable
                // HarfBuzz zero-fills the inserted glyph's properties.
                var dc = GlyphInfo(codepoint: 0x25CC, cluster: items[i].cluster)
                dc.generalCategory = .control
                dc.continuation = false
                dc.combiningClass = 0
                dc.glyph = glyph
                dc.mask = items[i].mask
                dc.syllable = syllable
                dc.shaperCategory = category
                if let position { dc.shaperPosition = position }
                if let repha {
                    while i < items.count && items[i].syllable == lastSyllable && items[i].shaperCategory == repha {
                        out.append(items[i])
                        i += 1
                    }
                }
                out.append(dc)
            } else {
                out.append(items[i])
                i += 1
            }
        }
        items = out
        return true
    }

    /// _hb_preprocess_text_vowel_constraints: a dotted circle goes into vowel sequences that
    /// would look like another vowel. Default ignorables between the code points are skipped.
    mutating func applyVowelConstraints(script: Script) {
        guard let root = ComplexShapingTables.vowelConstraints[script] else { return }
        let count = items.count
        var out: [GlyphInfo] = []
        out.reserveCapacity(count + 4)
        var idx = 0

        func glyph(_ k: Int) -> UInt32 {
            var pos = idx
            var j = 0
            while j < k && pos < count {
                pos += 1
                while pos < count && items[pos].isDefaultIgnorable { pos += 1 }
                j += 1
            }
            return pos < count ? items[pos].codepoint : 0
        }
        func advance() {
            repeat {
                out.append(items[idx])
                idx += 1
            } while idx < count && items[idx].isDefaultIgnorable
        }
        /// gen-vowel-constraints.py ConstraintSet.__str__: whether the node matches at `index`,
        /// and how many glyphs to pass before the dotted circle's position.
        func evaluate(_ node: VowelConstraint, _ index: Int) -> (matched: Bool, skip: Int) {
            switch node {
            case .list(let cps):
                if cps.isEmpty { return (true, 0) }
                if cps.count == 1 { return (cps[0] == glyph(index), 0) }
                guard cps[0] == glyph(index), index == 0 || idx + index + 1 < count else { return (false, 0) }
                for (k, cp) in cps.enumerated().dropFirst() where cp != glyph(index + k) { return (false, 0) }
                return (true, index)
            case .map(let branches):
                guard let next = branches[glyph(index)] else { return (false, 0) }
                return evaluate(next, index + 1)
            }
        }

        while idx + 1 < count && out.count < maxLength {
            let (matched, skip) = evaluate(root, 0)
            for _ in 0..<skip where idx < count { advance() }
            if idx < count { advance() }
            if matched && idx < count {
                var dc = items[idx]
                dc.codepoint = 0x25CC
                dc.setUnicodeProperties()
                dc.continuation = false
                out.append(dc)
                advance()
            }
        }
        while idx < count {
            out.append(items[idx])
            idx += 1
        }
        items = out
    }
}

extension ShapeMap {
    /// hb_ot_map_t::get_stage_lookups for the GSUB stage `feature` was added in.
    func stageLookups(of feature: String) -> ArraySlice<ShapeMap.LookupEntry> {
        guard let f = self.feature(FontTag(feature)), f.index[0] != nil else { return [] }
        let stage = f.stage[0]
        let stages = self.stages[0], lookups = self.lookups[0]
        guard stage <= stages.count else { return [] }
        let start = stage > 0 ? stages[stage - 1].lastLookup : 0
        let end = stage < stages.count ? stages[stage].lastLookup : lookups.count
        guard start <= end, end <= lookups.count else { return [] }
        return lookups[start..<end]
    }
}

extension ShapePlan {
    /// hb_ot_layout_lookup_would_substitute: whether one of `lookups` would substitute exactly
    /// `glyphs`. With `zeroContext`, chained rules with backtrack or lookahead do not count.
    static func wouldSubstitute(_ font: OpenTypeFont, _ lookups: ArraySlice<ShapeMap.LookupEntry>, _ glyphs: [UInt16], zeroContext: Bool) -> Bool {
        guard let gsub = font.gsub, let first = glyphs.first else { return false }
        for entry in lookups where entry.index < gsub.lookups.count {
            let lookup = gsub.lookups[entry.index]
            // HarfBuzz first asks the lookup's coverage digest.
            guard lookup.digest.mayHave(first), lookup.subtables.contains(where: { $0.firstCoverage?.index(first) != nil }) else { continue }
            for subtable in lookup.subtables where Self.wouldApply(subtable, glyphs, zeroContext: zeroContext) { return true }
        }
        return false
    }

    static func wouldApply(_ subtable: Subtable, _ glyphs: [UInt16], zeroContext: Bool) -> Bool {
        let first = glyphs[0]
        switch subtable {
        case .singleDelta(let c, _), .singleList(let c, _), .multiple(let c, _), .alternate(let c, _):
            return glyphs.count == 1 && c.index(first) != nil
        case .reverseChain(_, let c, _, _):
            return glyphs.count == 1 && c.index(first) != nil
        case .ligature(let c, let sets):
            guard let i = c.index(first), i < sets.count else { return false }
            return sets[i].contains { $0.components.count + 1 == glyphs.count && Array(glyphs.dropFirst()) == $0.components }
        case .context(let ctx):
            func rulesApply(_ rules: [SequenceRule], _ matches: (UInt16, UInt16) -> Bool) -> Bool {
                rules.contains { rule in
                    (!zeroContext || (rule.backtrack.isEmpty && rule.lookahead.isEmpty))
                        && rule.input.count + 1 == glyphs.count
                        && zip(glyphs.dropFirst(), rule.input).allSatisfy { matches($0, $1) }
                }
            }
            switch ctx.kind {
            case .glyphs(let ruleSets):
                guard let i = ctx.coverage.index(first), i < ruleSets.count else { return false }
                return rulesApply(ruleSets[i]) { $0 == $1 }
            case .classes(_, let input, _, let ruleSets):
                let k = Int(input(first))
                guard k < ruleSets.count else { return false }
                return rulesApply(ruleSets[k]) { input($0) == $1 }
            case .coverages(let back, let input, let ahead, _):
                if zeroContext && (!back.isEmpty || !ahead.isEmpty) { return false }
                guard input.count + 1 == glyphs.count else { return false }
                return zip(glyphs.dropFirst(), input).allSatisfy { $1.index($0) != nil }
            }
        default:
            return false
        }
    }
}
