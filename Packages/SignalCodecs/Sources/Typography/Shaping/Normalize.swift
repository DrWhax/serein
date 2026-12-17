// Shaping normalisation: HarfBuzz's hb-ot-shape-normalize.cc (MIT). Not plain NFC/NFD, but
// what the font can render:
//   1. decompose: a lone character the font has stays; otherwise (and for every character of
//      a base+marks cluster) it is decomposed as far as the font has the pieces; clusters with
//      variation selectors take the cmap-14 variant;
//   2. reorder runs of marks by (modified) combining class, runs of at most 32;
//   3. recompose a mark with its starter when unblocked and the font has the composite.
// Shapers may override decomposition and composition, and reorder marks further.

enum NormalizationMode: Sendable {
    case none, decomposed, composedDiacritics, composedDiacriticsNoShortCircuit, auto
}

extension ShapingBuffer {
    static let maxCombiningMarks = 32

    func nominalGlyph(_ u: UInt32) -> UInt16? {
        guard let s = Unicode.Scalar(u) else { return nil }
        let g = font.glyph(for: s)
        return g == 0 ? nil : g
    }

    static func isVariationSelector(_ u: UInt32) -> Bool {
        (0x180B...0x180D).contains(u) || u == 0x180F || (0xFE00...0xFE0F).contains(u) || (0xE0100...0xE01EF).contains(u)
    }

    mutating func normalize(_ plan: ShapePlan) {
        guard !items.isEmpty else { return }
        var mode = plan.shaper.normalizationMode
        if mode == .auto { mode = .composedDiacritics }
        let alwaysShortCircuit = mode == .none
        let mightShortCircuit = alwaysShortCircuit || (mode != .decomposed && mode != .composedDiacriticsNoShortCircuit)
        let shaper = plan.shaper

        // Round 1: decompose.
        var state = DecomposeState(input: items)
        let count = items.count
        var allSimple = true
        while state.idx < count {
            var end = state.idx + 1
            while end < count && !items[end].isUnicodeMark { end += 1 }
            if end < count { end -= 1 }  // leave one base for the marks to cluster with
            if mightShortCircuit {
                while state.idx < end, let g = nominalGlyph(items[state.idx].codepoint) {
                    state.next(glyph: g)
                }
            }
            while state.idx < end { decomposeCurrent(&state, shortest: mightShortCircuit, shaper) }
            if state.idx == count { break }
            allSimple = false
            end = state.idx + 1
            while end < count && items[end].isUnicodeMark { end += 1 }
            decomposeCluster(&state, end: end, shortCircuit: alwaysShortCircuit, shaper)
        }
        if state.out.count != count { allSimple = false }
        items = state.out
        opsLeft -= items.count

        // Round 2: reorder marks.
        if !allSimple {
            var i = 0
            while i < items.count {
                guard items[i].combiningClass != 0 else { i += 1; continue }
                var end = i + 1
                while end < items.count && items[end].combiningClass != 0 { end += 1 }
                if end - i <= Self.maxCombiningMarks {
                    sort(i..<end) { Int($0.combiningClass) }
                    shaper.reorderMarks(plan, &self, i..<end)
                }
                i = end + 1
            }
        }
        // A combining grapheme joiner between marks that need not reorder is not hidden.
        if items.count > 2 {
            for i in 1..<(items.count - 1) where items[i].codepoint == 0x034F {
                if items[i + 1].combiningClass == 0 || items[i - 1].combiningClass <= items[i + 1].combiningClass {
                    items[i].isHidden = false
                }
            }
        }

        // Round 3: recompose.
        guard !allSimple, mode == .composedDiacritics || mode == .composedDiacriticsNoShortCircuit else { return }
        var out: [GlyphInfo] = [items[0]]
        out.reserveCapacity(items.count)
        var starter = 0
        var i = 1
        while i < items.count {
            let cur = items[i]
            if cur.isUnicodeMark, starter == out.count - 1 || out[out.count - 1].combiningClass < cur.combiningClass,
               let composed = shaper.compose(out[starter].codepoint, cur.codepoint), let g = nominalGlyph(composed) {
                out.append(cur)
                Self.mergeOutClusters(&out, starter..<out.count, rest: &items, from: i + 1)
                out.removeLast()
                out[starter].codepoint = composed
                out[starter].glyph = g
                out[starter].setUnicodeProperties()
                i += 1
                continue
            }
            out.append(cur)
            i += 1
            if out[out.count - 1].combiningClass == 0 { starter = out.count - 1 }
        }
        items = out
    }

    /// hb_buffer_t::merge_out_clusters, with the unprocessed input after the output.
    static func mergeOutClusters(_ out: inout [GlyphInfo], _ range: Range<Int>, rest: inout [GlyphInfo], from: Int) {
        guard range.count > 1 else { return }
        var start = range.lowerBound, end = range.upperBound
        var cluster = out[start].cluster
        for k in (start + 1)..<end { cluster = min(cluster, out[k].cluster) }
        while start > 0 && out[start - 1].cluster == out[start].cluster { start -= 1 }
        while end < out.count && out[end - 1].cluster == out[end].cluster { end += 1 }
        if end == out.count {
            let old = out[end - 1].cluster
            var k = from
            while k < rest.count && rest[k].cluster == old {
                rest[k].cluster = cluster
                k += 1
            }
        }
        for k in start..<end { out[k].cluster = cluster }
    }

    struct DecomposeState {
        var input: [GlyphInfo]
        var out: [GlyphInfo] = []
        var idx = 0

        init(input: [GlyphInfo]) {
            self.input = input
            out.reserveCapacity(input.count)
        }

        mutating func next(glyph: UInt16) {
            var it = input[idx]
            it.glyph = glyph
            out.append(it)
            idx += 1
        }

        /// output_char: a piece of the current character.
        mutating func output(_ u: UInt32, glyph: UInt16) {
            var it = input[idx]
            it.codepoint = u
            it.glyph = glyph
            it.setUnicodeProperties()
            out.append(it)
        }
    }

    private func decomposeCurrent(_ s: inout DecomposeState, shortest: Bool, _ shaper: any ComplexShaper) {
        let u = s.input[s.idx].codepoint
        if shortest, let g = nominalGlyph(u) {
            s.next(glyph: g)
            return
        }
        if decompose(&s, shortest: shortest, u, shaper, depth: 0) > 0 {
            s.idx += 1
            return
        }
        if !shortest, let g = nominalGlyph(u) {
            s.next(glyph: g)
            return
        }
        if s.input[s.idx].generalCategory == .spaceSeparator {
            let type = SpaceFallback(u)
            if type != .none, let space = nominalGlyph(0x20) {
                s.input[s.idx].spaceFallback = type
                s.next(glyph: space)
                return
            }
        }
        if u == 0x2011, let g = nominalGlyph(0x2010) {
            s.next(glyph: g)
            return
        }
        s.next(glyph: 0)
    }

    /// One decomposition step, recursing into the first piece; the number of pieces output.
    private func decompose(_ s: inout DecomposeState, shortest: Bool, _ ab: UInt32, _ shaper: any ComplexShaper, depth: Int) -> Int {
        guard depth < 8, let (a, b) = shaper.decompose(ab) else { return 0 }
        var bGlyph: UInt16 = 0
        if b != 0 {
            guard let g = nominalGlyph(b) else { return 0 }
            bGlyph = g
        }
        let aGlyph = nominalGlyph(a)
        if shortest, let aGlyph {
            s.output(a, glyph: aGlyph)
            if b != 0 {
                s.output(b, glyph: bGlyph)
                return 2
            }
            return 1
        }
        let ret = decompose(&s, shortest: shortest, a, shaper, depth: depth + 1)
        if ret > 0 {
            if b != 0 {
                s.output(b, glyph: bGlyph)
                return ret + 1
            }
            return ret
        }
        if let aGlyph {
            s.output(a, glyph: aGlyph)
            if b != 0 {
                s.output(b, glyph: bGlyph)
                return 2
            }
            return 1
        }
        return 0
    }

    private func decomposeCluster(_ s: inout DecomposeState, end: Int, shortCircuit: Bool, _ shaper: any ComplexShaper) {
        if (s.idx..<end).contains(where: { Self.isVariationSelector(s.input[$0].codepoint) }) {
            variationSelectorCluster(&s, end: end)
            return
        }
        while s.idx < end { decomposeCurrent(&s, shortest: shortCircuit, shaper) }
    }

    /// handle_variation_selector_cluster: a base followed by a selector takes the cmap-14
    /// variant; without one both keep their nominal glyphs and the selector is hidden later.
    private func variationSelectorCluster(_ s: inout DecomposeState, end: Int) {
        while s.idx < end - 1 {
            let base = s.input[s.idx].codepoint
            let selector = s.input[s.idx + 1].codepoint
            if Self.isVariationSelector(selector) {
                if let b = Unicode.Scalar(base), let v = Unicode.Scalar(selector), let g = font.glyph(for: b, variationSelector: v) {
                    var it = s.input[s.idx]
                    it.cluster = min(it.cluster, s.input[s.idx + 1].cluster)
                    it.glyph = g
                    s.out.append(it)
                    s.idx += 2
                } else {
                    s.next(glyph: nominalGlyph(base) ?? 0)
                    s.input[s.idx].isVariationSelector = true
                    s.next(glyph: nominalGlyph(selector) ?? 0)
                }
                while s.idx < end && Self.isVariationSelector(s.input[s.idx].codepoint) {
                    s.next(glyph: nominalGlyph(s.input[s.idx].codepoint) ?? 0)
                }
            } else {
                s.next(glyph: nominalGlyph(base) ?? 0)
            }
        }
        if s.idx < end { s.next(glyph: nominalGlyph(s.input[s.idx].codepoint) ?? 0) }
    }
}
