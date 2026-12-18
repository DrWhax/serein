// Arabic shaping for fonts without GSUB forms: a port of HarfBuzz 15.2's
// hb-ot-shaper-arabic-fallback.hh and hb-ot-shaper-arabic-win1256.hh (MIT,
// https://github.com/harfbuzz/harfbuzz).
//
// When none of a font's form features are found, GSUB lookups are synthesised from the
// Unicode Arabic Presentation Forms the font maps in its cmap (init/medi/fina/isol singles,
// then three-part, two-part and shadda-mark ligatures as rlig), or, for a font that looks
// Windows-1256 encoded, taken from HarfBuzz's hand-written lookups. They run in the GSUB pause
// after rlig, each with its feature's mask.

struct ArabicFallbackPlan: Sendable {
    let table: LayoutTable
    let masks: [UInt32]

    static func make(_ plan: ShapePlan) -> ArabicFallbackPlan? {
        unicode(plan) ?? win1256(plan)
    }

    /// arabic_fallback_plan_init_unicode.
    static func unicode(_ plan: ShapePlan) -> ArabicFallbackPlan? {
        let tags = ["init", "medi", "fina", "isol", "rlig", "rlig", "rlig"]
        var lookups: [Lookup] = [], masks: [UInt32] = []
        for (i, tag) in tags.enumerated() {
            let mask = plan.map.oneMask(tag)
            guard mask != 0 else { continue }
            let lookup: Lookup? = switch i {
            case 0..<4: single(plan.font, form: i)
            case 4: ligature(plan.font, ArabicFallbackTables.ligatures3, flag: .ignoreMarks)
            case 5: ligature(plan.font, ArabicFallbackTables.ligatures, flag: .ignoreMarks)
            default: ligature(plan.font, ArabicFallbackTables.markLigatures, flag: [])
            }
            if let lookup {
                lookups.append(lookup)
                masks.append(mask)
            }
        }
        return lookups.isEmpty ? nil : ArabicFallbackPlan(table: LayoutTable(kind: .substitution, lookups: lookups), masks: masks)
    }

    static func glyph(_ font: OpenTypeFont, _ u: UInt32) -> UInt16? {
        guard let s = Unicode.Scalar(u) else { return nil }
        let g = font.glyph(for: s)
        return g == 0 ? nil : g
    }

    /// arabic_fallback_synthesize_lookup_single: letter → its presentation form.
    static func single(_ font: OpenTypeFont, form: Int) -> Lookup? {
        var pairs: [(UInt16, UInt16)] = []
        for (k, row) in ArabicFallbackTables.shaping.enumerated() {
            let s = row[form]
            guard s != 0, let ug = glyph(font, ArabicFallbackTables.shapingFirst + UInt32(k)), let sg = glyph(font, s), ug != sg else { continue }
            pairs.append((ug, sg))
        }
        guard !pairs.isEmpty else { return nil }
        let sorted = pairs.enumerated().sorted { ($0.element.0, $0.offset) < ($1.element.0, $1.offset) }.map(\.element)
        return Lookup(type: 1, flag: .ignoreMarks, markFilteringSet: -1,
                      subtables: [.singleList(Coverage(glyphs: sorted.map(\.0)), sorted.map(\.1))])
    }

    /// arabic_fallback_synthesize_lookup_ligature.
    static func ligature(_ font: OpenTypeFont, _ table: [(UInt32, [([UInt32], UInt32)])], flag: Lookup.Flag) -> Lookup? {
        var firsts: [(glyph: UInt16, index: Int)] = []
        for (i, entry) in table.enumerated() {
            if let g = glyph(font, entry.0) { firsts.append((g, i)) }
        }
        firsts = firsts.enumerated().sorted { ($0.element.glyph, $0.offset) < ($1.element.glyph, $1.offset) }.map(\.element)
        var sets: [[Ligature]] = []
        var count = 0
        for first in firsts {
            var set: [Ligature] = []
            for (components, ligature) in table[first.index].1 {
                guard let lg = glyph(font, ligature) else { continue }
                let cs = components.map { $0 == 0 ? nil : glyph(font, $0) }
                guard cs.allSatisfy({ $0 != nil }) else { continue }
                set.append(Ligature(components: cs.compactMap { $0 }, glyph: lg))
            }
            count += set.count
            sets.append(set)
        }
        guard count > 0 else { return nil }
        return Lookup(type: 4, flag: flag, markFilteringSet: -1, subtables: [.ligature(Coverage(glyphs: firsts.map(\.glyph)), sets)])
    }

    /// arabic_fallback_plan_init_win1256: HarfBuzz's lookups for fonts whose glyph ids are
    /// Windows-1256 code points.
    static func win1256(_ plan: ShapePlan) -> ArabicFallbackPlan? {
        let font = plan.font
        guard glyph(font, 0x0627) == 199, glyph(font, 0x0644) == 225, glyph(font, 0x0649) == 236,
              glyph(font, 0x064A) == 237, glyph(font, 0x0652) == 250 else { return nil }
        func single(_ subtables: [([UInt16], [UInt16])]) -> Lookup {
            Lookup(type: 1, flag: .ignoreMarks, markFilteringSet: -1,
                   subtables: subtables.map { .singleList(Coverage(glyphs: $0.0), $0.1) })
        }
        let initMedi: ([UInt16], [UInt16]) = ([198, 200, 201, 202, 203, 204, 205, 206, 211, 212, 213, 214, 223, 225, 227, 228, 236, 237],
                                              [162, 4, 5, 5, 6, 7, 9, 11, 13, 14, 15, 26, 140, 141, 142, 143, 154, 154])
        let initOnly: ([UInt16], [UInt16]) = ([218, 219, 221, 222, 229], [27, 30, 128, 131, 144])
        let mediOnly: ([UInt16], [UInt16]) = ([218, 219, 221, 222, 229], [28, 31, 129, 138, 149])
        let fina: ([UInt16], [UInt16]) = ([194, 195, 197, 198, 199, 201, 204, 205, 206, 218, 219, 229, 236, 237],
                                          [2, 1, 3, 181, 0, 159, 8, 10, 12, 29, 127, 152, 160, 156])
        let lamAlef: ([UInt16], [UInt16]) = ([165, 178, 180, 252], [170, 179, 185, 255])
        let manifest: [(String, Lookup)] = [
            ("rlig", Lookup(type: 4, flag: .ignoreMarks, markFilteringSet: -1, subtables: [
                .ligature(Coverage(glyphs: [225]), [[Ligature(components: [199], glyph: 165), Ligature(components: [195], glyph: 178),
                                                    Ligature(components: [194], glyph: 180), Ligature(components: [197], glyph: 252)]]),
            ])),
            ("init", single([initMedi, initOnly])),
            ("medi", single([initMedi, mediOnly, lamAlef])),
            ("fina", single([fina, lamAlef])),
            ("rlig", Lookup(type: 4, flag: [], markFilteringSet: -1, subtables: [
                .ligature(Coverage(glyphs: [248]), [[Ligature(components: [243], glyph: 172), Ligature(components: [245], glyph: 173),
                                                    Ligature(components: [246], glyph: 175)]]),
            ])),
        ]
        var lookups: [Lookup] = [], masks: [UInt32] = []
        for (tag, lookup) in manifest {
            let mask = plan.map.oneMask(tag)
            guard mask != 0 else { continue }
            lookups.append(lookup)
            masks.append(mask)
        }
        return lookups.isEmpty ? nil : ArabicFallbackPlan(table: LayoutTable(kind: .substitution, lookups: lookups), masks: masks)
    }

    /// arabic_fallback_plan_shape.
    func shape(_ buffer: inout ShapingBuffer) {
        for (lookup, mask) in zip(table.lookups, masks) {
            buffer.applySubstitution(LookupContext(table: table, lookup: lookup, mask: mask, autoZWNJ: true, autoZWJ: true,
                                                   perSyllable: false, positioning: false))
        }
    }
}
