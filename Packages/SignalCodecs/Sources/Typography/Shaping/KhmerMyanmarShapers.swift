// The Khmer and Myanmar shapers.
//
// Ported from HarfBuzz 15.2 (hb-ot-shaper-khmer.cc, hb-ot-shaper-myanmar.cc and their
// machines; MIT licence, Copyright © 2011–2012 Google, Inc.). Both take their categories
// from the Indic table.

final class KhmerShaper: ComplexShaper {
    enum Cat {
        static let C: UInt8 = 1, V: UInt8 = 2, H: UInt8 = 4, ZWNJ: UInt8 = 5, ZWJ: UInt8 = 6,
                   PLACEHOLDER: UInt8 = 10, DOTTEDCIRCLE: UInt8 = 11, Ra: UInt8 = 15, VAbv: UInt8 = 20,
                   VBlw: UInt8 = 21, VPre: UInt8 = 22, VPst: UInt8 = 23, Robatic: UInt8 = 25, Xgroup: UInt8 = 26,
                   Ygroup: UInt8 = 27
    }
    enum SyllableType: UInt8 { case consonant = 0, broken, nonKhmer }

    static let machine: SyllableMachine = {
        typealias P = SyllablePattern
        func a(_ c: UInt8...) -> P { .cats(c.reduce(UInt64(0)) { $0 | 1 << UInt64($1) }) }
        let c = a(Cat.C, Cat.Ra, Cat.V)
        let cn = c + (a(Cat.ZWJ, Cat.ZWNJ).opt + a(Cat.Robatic)).opt
        let joiner = a(Cat.ZWJ, Cat.ZWNJ)
        let xgroup = P.star(P.star(joiner) + a(Cat.Xgroup))
        let ygroup = P.star(a(Cat.Ygroup))
        let matraGroup = a(Cat.VPre).opt + xgroup + a(Cat.VBlw).opt + xgroup + (joiner.opt + a(Cat.VAbv)).opt + xgroup + a(Cat.VPst).opt
        let syllableTail = xgroup + matraGroup + xgroup + (a(Cat.H) + c).opt + ygroup
        let broken = a(Cat.Robatic).opt + P.star(a(Cat.H) + cn) + (a(Cat.H) | syllableTail)
        let consonant = P.alt([cn, a(Cat.PLACEHOLDER), a(Cat.DOTTEDCIRCLE)]) + broken
        return SyllableMachine([
            (consonant, SyllableType.consonant.rawValue),
            (broken, SyllableType.broken.rawValue),
            (.anything, SyllableType.nonKhmer.rawValue),
        ])
    }()

    static let features: [(tag: String, flags: FeatureFlags)] = [
        ("pref", [.manualJoiners, .perSyllable]),
        ("blwf", [.manualJoiners, .perSyllable]),
        ("abvf", [.manualJoiners, .perSyllable]),
        ("pstf", [.manualJoiners, .perSyllable]),
        ("cfar", [.manualJoiners, .perSyllable]),
        ("pres", .globalManualJoiners),
        ("abvs", .globalManualJoiners),
        ("blws", .globalManualJoiners),
        ("psts", .globalManualJoiners),
    ]
    let masks: [UInt32]

    init(masks: [UInt32] = [UInt32](repeating: 0, count: 9)) { self.masks = masks }

    var normalizationMode: NormalizationMode { .composedDiacriticsNoShortCircuit }
    var zeroWidthMarks: ZeroWidthMarks { .none }
    var fallbackPosition: Bool { false }

    func collectFeatures(_ map: inout MapBuilder, _ props: PlanProperties) {
        map.addGSUBPause { _, buffer in
            Self.machine.find(&buffer)
            var start = 0
            while start < buffer.items.count {
                let end = buffer.nextSyllable(start)
                buffer.recordCut(start, end)
                start = end
            }
        }
        map.addGSUBPause { plan, buffer in (plan.shaper as? KhmerShaper)?.reorder(&buffer) }
        map.enableFeature("locl", .perSyllable)
        map.enableFeature("ccmp", .perSyllable)
        for (i, f) in Self.features.enumerated() {
            if i == 5 { map.addGSUBPause(nil) }  // hb_syllabic_clear_var
            map.addFeature(FontTag(f.tag), f.flags)
        }
    }

    func overrideFeatures(_ map: inout MapBuilder, _ props: PlanProperties) {
        map.enableFeature("clig")
        map.disableFeature("liga")
    }

    func compiled(_ info: PlanInfo) -> any ComplexShaper {
        KhmerShaper(masks: Self.features.map { $0.flags.contains(.global) ? 0 : info.map.oneMask($0.tag) })
    }

    func decompose(_ ab: UInt32) -> (UInt32, UInt32)? {
        switch ab {
        case 0x17BE, 0x17BF, 0x17C0, 0x17C4, 0x17C5: return (0x17C1, ab)
        default: return Normalizer.decomposition(ab)
        }
    }

    func compose(_ a: UInt32, _ b: UInt32) -> UInt32? {
        if let s = Unicode.Scalar(a), [.nonspacingMark, .spacingMark, .enclosingMark].contains(s.properties.generalCategory) { return nil }
        return Normalizer.compose(a, b)
    }

    func setupMasks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        for i in buffer.items.indices { buffer.items[i].shaperCategory = SyllabicData.indic(buffer.items[i].codepoint).category }
    }

    func reorder(_ buffer: inout ShapingBuffer) {
        buffer.insertDottedCircles(brokenType: SyllableType.broken.rawValue, category: Cat.DOTTEDCIRCLE, repha: nil, position: nil)
        var start = 0
        while start < buffer.items.count {
            let end = buffer.nextSyllable(start)
            let type = SyllableType(rawValue: buffer.items[start].syllable & 0x0F)
            if type == .consonant || type == .broken { reorderConsonantSyllable(&buffer, start, end) }
            start = end
        }
    }

    func reorderConsonantSyllable(_ buffer: inout ShapingBuffer, _ start: Int, _ end: Int) {
        let pref = masks[0], blwf = masks[1], abvf = masks[2], pstf = masks[3], cfar = masks[4]
        if start + 1 < end { for i in (start + 1)..<end { buffer.items[i].mask |= blwf | abvf | pstf } }
        var coengs = 0
        var i = start + 1
        while i < end {
            let cat = buffer.items[i].shaperCategory
            if cat == Cat.H && coengs < 2 && i + 1 < end {
                coengs += 1
                if buffer.items[i + 1].shaperCategory == Cat.Ra {
                    buffer.items[i].mask |= pref
                    buffer.items[i + 1].mask |= pref
                    // Move the Coeng,Ro pair to the start.
                    buffer.mergeClusters(start..<(i + 2))
                    let pair = Array(buffer.items[i...(i + 1)])
                    buffer.items.removeSubrange(i...(i + 1))
                    buffer.items.insert(contentsOf: pair, at: start)
                    if cfar != 0 && i + 2 < end { for j in (i + 2)..<end { buffer.items[j].mask |= cfar } }
                    coengs = 2
                }
            } else if cat == Cat.VPre {
                buffer.mergeClusters(start..<(i + 1))
                let t = buffer.items.remove(at: i)
                buffer.items.insert(t, at: start)
            }
            i += 1
        }
    }
}

final class MyanmarShaper: ComplexShaper {
    enum Cat {
        static let C: UInt8 = 1, IV: UInt8 = 2, DB: UInt8 = 3, H: UInt8 = 4, ZWNJ: UInt8 = 5, ZWJ: UInt8 = 6,
                   SM: UInt8 = 8, A: UInt8 = 9, GB: UInt8 = 10, DOTTEDCIRCLE: UInt8 = 11, Ra: UInt8 = 15, CS: UInt8 = 18,
                   VAbv: UInt8 = 20, VBlw: UInt8 = 21, VPre: UInt8 = 22, VPst: UInt8 = 23, As: UInt8 = 32, MH: UInt8 = 35,
                   MR: UInt8 = 36, MW: UInt8 = 37, MY: UInt8 = 38, PT: UInt8 = 39, VS: UInt8 = 40, ML: UInt8 = 41,
                   SMPst: UInt8 = 57
    }
    typealias Pos = IndicPosition
    enum SyllableType: UInt8 { case consonant = 0, broken, nonMyanmar }

    static let machine: SyllableMachine = {
        typealias P = SyllablePattern
        func a(_ c: UInt8...) -> P { .cats(c.reduce(UInt64(0)) { $0 | 1 << UInt64($1) }) }
        let j = a(Cat.ZWJ, Cat.ZWNJ)
        let k = a(Cat.Ra) + a(Cat.As) + a(Cat.H)
        let sm = a(Cat.SM, Cat.SMPst)
        let c = a(Cat.C, Cat.Ra)
        let medialGroup = a(Cat.MY).opt + a(Cat.As).opt + a(Cat.MR).opt
            + (P.alt([a(Cat.MW) + a(Cat.MH).opt + a(Cat.ML).opt, a(Cat.MH) + a(Cat.ML).opt, a(Cat.ML)]) + a(Cat.As).opt).opt
        let dbAs = (a(Cat.DB) + a(Cat.As).opt).opt
        let mainVowelGroup = P.star(a(Cat.VPre) + a(Cat.VS).opt) + P.star(a(Cat.VAbv)) + P.star(a(Cat.VBlw)) + P.star(a(Cat.A)) + dbAs
        let postVowelGroup = a(Cat.VPst) + a(Cat.MH).opt + a(Cat.ML).opt + P.star(a(Cat.As)) + P.star(a(Cat.VAbv)) + P.star(a(Cat.A)) + dbAs
        let toneGroup = sm | (a(Cat.PT) + P.star(a(Cat.A)) + a(Cat.DB).opt + a(Cat.As).opt)
        let complexTail = P.star(a(Cat.As)) + medialGroup + mainVowelGroup + P.star(postVowelGroup) + P.star(toneGroup) + j.opt
        let syllableTail = P.star(a(Cat.H) + (c | a(Cat.IV)) + a(Cat.VS).opt) + (a(Cat.H) | complexTail)
        let consonant = (k | a(Cat.CS)).opt + P.alt([c, a(Cat.IV), a(Cat.GB), a(Cat.DOTTEDCIRCLE)]) + a(Cat.VS).opt + syllableTail
        let broken = k.opt + a(Cat.VS).opt + syllableTail
        return SyllableMachine([
            (consonant, SyllableType.consonant.rawValue),
            (j | a(Cat.SMPst), SyllableType.nonMyanmar.rawValue),
            (broken, SyllableType.broken.rawValue),
            (.anything, SyllableType.nonMyanmar.rawValue),
        ])
    }()

    var normalizationMode: NormalizationMode { .composedDiacriticsNoShortCircuit }
    var zeroWidthMarks: ZeroWidthMarks { .byGDEFEarly }
    var fallbackPosition: Bool { false }

    func collectFeatures(_ map: inout MapBuilder, _ props: PlanProperties) {
        map.addGSUBPause { _, buffer in
            Self.machine.find(&buffer)
            var start = 0
            while start < buffer.items.count {
                let end = buffer.nextSyllable(start)
                buffer.recordCut(start, end)
                start = end
            }
        }
        map.enableFeature("locl", .perSyllable)
        map.enableFeature("ccmp", .perSyllable)
        map.addGSUBPause { _, buffer in Self.reorder(&buffer) }
        for tag in ["rphf", "pref", "blwf", "pstf"] {
            map.enableFeature(tag, [.manualZWJ, .perSyllable])
            map.addGSUBPause(nil)
        }
        map.addGSUBPause(nil)  // hb_syllabic_clear_var
        for tag in ["pres", "abvs", "blws", "psts"] { map.enableFeature(tag, .manualZWJ) }
    }

    func setupMasks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        for i in buffer.items.indices { buffer.items[i].shaperCategory = SyllabicData.indic(buffer.items[i].codepoint).category }
    }

    static func isConsonant(_ it: GlyphInfo) -> Bool {
        !it.ligated && [Cat.C, Cat.CS, Cat.Ra, Cat.IV, Cat.GB, Cat.DOTTEDCIRCLE].contains(it.shaperCategory)
    }

    static func reorder(_ buffer: inout ShapingBuffer) {
        buffer.insertDottedCircles(brokenType: SyllableType.broken.rawValue, category: Cat.DOTTEDCIRCLE, repha: nil, position: nil)
        var start = 0
        while start < buffer.items.count {
            let end = buffer.nextSyllable(start)
            let type = SyllableType(rawValue: buffer.items[start].syllable & 0x0F)
            if type == .consonant || type == .broken { reorderConsonantSyllable(&buffer, start, end) }
            start = end
        }
    }

    static func reorderConsonantSyllable(_ buffer: inout ShapingBuffer, _ start: Int, _ end: Int) {
        var base = end
        var hasReph = false
        var limit = start
        if start + 3 <= end && buffer.items[start].shaperCategory == Cat.Ra && buffer.items[start + 1].shaperCategory == Cat.As
            && buffer.items[start + 2].shaperCategory == Cat.H {
            limit += 3
            base = start
            hasReph = true
        }
        if !hasReph { base = limit }
        for i in limit..<end where isConsonant(buffer.items[i]) {
            base = i
            break
        }

        var i = start
        while i < start + (hasReph ? 3 : 0) {
            buffer.items[i].shaperPosition = Pos.afterMain
            i += 1
        }
        while i < base {
            buffer.items[i].shaperPosition = Pos.preC
            i += 1
        }
        if i < end {
            buffer.items[i].shaperPosition = Pos.baseC
            i += 1
        }
        var position = Pos.afterMain
        while i < end {
            let cat = buffer.items[i].shaperCategory
            defer { i += 1 }
            if cat == Cat.MR {
                buffer.items[i].shaperPosition = Pos.preC
                continue
            }
            if cat == Cat.VPre {
                buffer.items[i].shaperPosition = Pos.preM
                continue
            }
            if cat == Cat.VS {
                buffer.items[i].shaperPosition = buffer.items[i - 1].shaperPosition
                continue
            }
            if position == Pos.afterMain && cat == Cat.VBlw {
                position = Pos.belowC
                buffer.items[i].shaperPosition = position
                continue
            }
            if position == Pos.belowC && cat == Cat.A {
                buffer.items[i].shaperPosition = Pos.beforeSub
                continue
            }
            if position == Pos.belowC && cat == Cat.VBlw {
                buffer.items[i].shaperPosition = position
                continue
            }
            if position == Pos.belowC && cat != Cat.A {
                position = Pos.afterSub
                buffer.items[i].shaperPosition = position
                continue
            }
            buffer.items[i].shaperPosition = position
        }

        buffer.sort(start..<end) { Int($0.shaperPosition) }

        // Flip a left-matra sequence.
        var first = end, last = end
        for i in start..<end where buffer.items[i].shaperPosition == Pos.preM {
            if first == end { first = i }
            last = i
        }
        if first < last {
            buffer.reverse(first..<(last + 1))
            var i = first
            for j in first...last where buffer.items[j].shaperCategory == Cat.VPre {
                buffer.reverse(i..<(j + 1))
                i = j + 1
            }
        }
    }
}
