// The Indic shaper: Devanagari, Bengali, Gurmukhi, Gujarati, Oriya, Tamil, Telugu, Kannada
// and Malayalam (old- and new-spec script tags; '*3' tags go to USE).
//
// Ported from HarfBuzz 15.2 (hb-ot-shaper-indic.cc, hb-ot-shaper-indic-machine.rl; MIT
// licence, Copyright © 2011–2012 Google, Inc.). Syllables are found by category, then each
// syllable is reordered before the basic forms (initial reordering) and again after them
// (final reordering: pre-base matras, reph, pre-base-reordering consonants).

enum IndicCategory {
    static let X: UInt8 = 0, C: UInt8 = 1, V: UInt8 = 2, N: UInt8 = 3, H: UInt8 = 4, ZWNJ: UInt8 = 5,
               ZWJ: UInt8 = 6, M: UInt8 = 7, SM: UInt8 = 8, A: UInt8 = 9, VD: UInt8 = 9,
               PLACEHOLDER: UInt8 = 10, DOTTEDCIRCLE: UInt8 = 11, RS: UInt8 = 12, MPst: UInt8 = 13,
               Repha: UInt8 = 14, Ra: UInt8 = 15, CM: UInt8 = 16, Symbol: UInt8 = 17, CS: UInt8 = 18,
               SMPst: UInt8 = 57
}

/// ot_position_t.
enum IndicPosition {
    static let start: UInt8 = 0, raToBecomeReph: UInt8 = 1, preM: UInt8 = 2, preC: UInt8 = 3,
               baseC: UInt8 = 4, afterMain: UInt8 = 5, aboveC: UInt8 = 6, beforeSub: UInt8 = 7,
               belowC: UInt8 = 8, afterSub: UInt8 = 9, beforePost: UInt8 = 10, postC: UInt8 = 11,
               afterPost: UInt8 = 12, smvd: UInt8 = 13, end: UInt8 = 14
}

final class IndicShaper: ComplexShaper {
    typealias Cat = IndicCategory
    typealias Pos = IndicPosition

    enum SyllableType: UInt8 {
        case consonant = 0, vowel, standalone, symbol, broken, nonIndic
    }

    static let machine: SyllableMachine = {
        typealias P = SyllablePattern
        let c = P.any(Cat.C, Cat.Ra)
        let n = (P.any(Cat.ZWNJ).opt + P.any(Cat.RS)).opt + (P.any(Cat.N) + P.any(Cat.N).opt).opt
        let z = P.any(Cat.ZWJ, Cat.ZWNJ)
        let reph = (P.any(Cat.Ra) + P.any(Cat.H)) | P.any(Cat.Repha)
        let sm = P.any(Cat.SM, Cat.SMPst)
        let cn = c + P.any(Cat.ZWJ).opt + n.opt
        let symbol = P.any(Cat.Symbol) + P.any(Cat.N).opt
        let matraGroup = P.star(z) + (P.any(Cat.M) | (sm.opt + P.any(Cat.MPst))) + P.any(Cat.N).opt + P.any(Cat.H).opt
        let syllableTail = (z.opt + sm + sm.opt + P.any(Cat.ZWNJ).opt).opt + P.star(P.any(Cat.A, Cat.VD))
        let halantGroup = z.opt + P.any(Cat.H) + (P.any(Cat.ZWJ) + P.any(Cat.N).opt).opt
        let finalHalantGroup = halantGroup | (P.any(Cat.H) + P.any(Cat.ZWNJ))
        let medialGroup = P.any(Cat.CM).opt
        let halantOrMatraGroup = finalHalantGroup | P.star(matraGroup)
        let complexTail = P.star(halantGroup + cn) + medialGroup + halantOrMatraGroup + syllableTail
        let consonant = P.any(Cat.Repha, Cat.CS).opt + cn + complexTail
        let vowel = reph.opt + P.any(Cat.V) + n.opt + (P.any(Cat.ZWJ) | complexTail)
        let standalone = ((P.any(Cat.Repha, Cat.CS).opt + P.any(Cat.PLACEHOLDER)) | (reph.opt + P.any(Cat.DOTTEDCIRCLE)))
            + n.opt + complexTail
        let symbolCluster = symbol + syllableTail
        let broken = reph.opt + n.opt + complexTail
        return SyllableMachine([
            (consonant, SyllableType.consonant.rawValue),
            (vowel, SyllableType.vowel.rawValue),
            (standalone, SyllableType.standalone.rawValue),
            (symbolCluster, SyllableType.symbol.rawValue),
            (P.any(Cat.SMPst), SyllableType.nonIndic.rawValue),
            (broken, SyllableType.broken.rawValue),
            (.anything, SyllableType.nonIndic.rawValue),
        ])
    }()

    enum RephMode { case implicit, explicit, logicalRepha }

    struct Config {
        var hasOldSpec = false
        var virama: UInt32 = 0
        var rephPosition = Pos.beforePost
        var rephMode = RephMode.implicit
        var blwfPostOnly = false
    }

    static func config(_ script: Script) -> Config {
        switch script {
        case .deva: return Config(hasOldSpec: true, virama: 0x094D, rephPosition: Pos.beforePost)
        case .beng: return Config(hasOldSpec: true, virama: 0x09CD, rephPosition: Pos.afterSub)
        case .guru: return Config(hasOldSpec: true, virama: 0x0A4D, rephPosition: Pos.beforeSub)
        case .gujr: return Config(hasOldSpec: true, virama: 0x0ACD, rephPosition: Pos.beforePost)
        case .orya: return Config(hasOldSpec: true, virama: 0x0B4D, rephPosition: Pos.afterMain)
        case .taml: return Config(hasOldSpec: true, virama: 0x0BCD, rephPosition: Pos.afterPost)
        case .telu: return Config(hasOldSpec: true, virama: 0x0C4D, rephPosition: Pos.afterPost, rephMode: .explicit, blwfPostOnly: true)
        case .knda: return Config(hasOldSpec: true, virama: 0x0CCD, rephPosition: Pos.afterPost, blwfPostOnly: true)
        case .mlym: return Config(hasOldSpec: true, virama: 0x0D4D, rephPosition: Pos.afterMain, rephMode: .logicalRepha)
        default: return Config()
        }
    }

    /// The basic features (applied one at a time after initial reordering), then the others
    /// (applied together after final reordering).
    static let features: [(tag: String, flags: FeatureFlags)] = [
        ("nukt", [.globalManualJoiners, .perSyllable]),
        ("akhn", [.globalManualJoiners, .perSyllable]),
        ("rphf", [.manualJoiners, .perSyllable]),
        ("rkrf", [.globalManualJoiners, .perSyllable]),
        ("pref", [.manualJoiners, .perSyllable]),
        ("blwf", [.manualJoiners, .perSyllable]),
        ("abvf", [.manualJoiners, .perSyllable]),
        ("half", [.manualJoiners, .perSyllable]),
        ("pstf", [.manualJoiners, .perSyllable]),
        ("vatu", [.globalManualJoiners, .perSyllable]),
        ("cjct", [.globalManualJoiners, .perSyllable]),
        ("init", [.manualJoiners, .perSyllable]),
        ("pres", [.globalManualJoiners, .perSyllable]),
        ("abvs", [.globalManualJoiners, .perSyllable]),
        ("blws", [.globalManualJoiners, .perSyllable]),
        ("psts", [.globalManualJoiners, .perSyllable]),
        ("haln", [.globalManualJoiners, .perSyllable]),
    ]
    static let basicFeatures = 11
    static let rphf = 2, pref = 4, blwf = 5, abvf = 6, half = 7, pstf = 8, initial = 11

    let config: Config
    let script: Script
    let isOldSpec: Bool
    let zeroContext: Bool
    let masks: [UInt32]
    let rphfLookups: ArraySlice<ShapeMap.LookupEntry>
    let prefLookups: ArraySlice<ShapeMap.LookupEntry>
    let blwfLookups: ArraySlice<ShapeMap.LookupEntry>
    let pstfLookups: ArraySlice<ShapeMap.LookupEntry>
    let vatuLookups: ArraySlice<ShapeMap.LookupEntry>
    let viramaGlyph: UInt16
    /// For would-substitute checks (nil in the prototype that registers features).
    let font: OpenTypeFont?

    /// The prototype that registers features.
    init() {
        config = Config()
        script = .deva
        isOldSpec = false
        zeroContext = false
        masks = [UInt32](repeating: 0, count: 17)
        rphfLookups = []
        prefLookups = []
        blwfLookups = []
        pstfLookups = []
        vatuLookups = []
        viramaGlyph = 0
        font = nil
    }

    init(_ info: PlanInfo) {
        font = info.font
        script = info.props.script
        config = Self.config(script)
        let chosen = info.map.chosenScript[0]
        isOldSpec = config.hasOldSpec && (chosen.map { $0.value & 0xFF != 0x32 } ?? true)
        zeroContext = !isOldSpec && script != .mlym
        rphfLookups = info.map.stageLookups(of: "rphf")
        prefLookups = info.map.stageLookups(of: "pref")
        blwfLookups = info.map.stageLookups(of: "blwf")
        pstfLookups = info.map.stageLookups(of: "pstf")
        vatuLookups = info.map.stageLookups(of: "vatu")
        masks = Self.features.map { $0.flags.contains(.global) ? 0 : info.map.oneMask($0.tag) }
        if config.virama != 0, let s = Unicode.Scalar(config.virama) { viramaGlyph = info.font.glyph(for: s) } else { viramaGlyph = 0 }
    }

    func compiled(_ info: PlanInfo) -> any ComplexShaper { IndicShaper(info) }

    var normalizationMode: NormalizationMode { .composedDiacriticsNoShortCircuit }
    var zeroWidthMarks: ZeroWidthMarks { .none }
    var fallbackPosition: Bool { false }

    func collectFeatures(_ map: inout MapBuilder, _ props: PlanProperties) {
        map.addGSUBPause { plan, buffer in (plan.shaper as? IndicShaper)?.setupSyllables(&buffer) }
        map.enableFeature("locl", .perSyllable)
        map.enableFeature("ccmp", .perSyllable)
        map.addGSUBPause { plan, buffer in (plan.shaper as? IndicShaper)?.initialReordering(plan, &buffer) }
        for (i, f) in Self.features.enumerated() {
            map.addFeature(FontTag(f.tag), f.flags)
            if i < Self.basicFeatures { map.addGSUBPause(nil) }
            if i == Self.basicFeatures - 1 {
                map.addGSUBPause { plan, buffer in (plan.shaper as? IndicShaper)?.finalReordering(&buffer) }
            }
        }
    }

    func overrideFeatures(_ map: inout MapBuilder, _ props: PlanProperties) {
        map.disableFeature("liga")
        map.addGSUBPause(nil)  // hb_syllabic_clear_var
    }


    func preprocessText(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        buffer.applyVowelConstraints(script: plan.props.script)
    }

    func decompose(_ ab: UInt32) -> (UInt32, UInt32)? {
        switch ab {
        case 0x0931, 0x09DC, 0x09DD, 0x0B94: return nil
        default: return Normalizer.decomposition(ab)
        }
    }

    func compose(_ a: UInt32, _ b: UInt32) -> UInt32? {
        if let s = Unicode.Scalar(a), [.nonspacingMark, .spacingMark, .enclosingMark].contains(s.properties.generalCategory) { return nil }
        if a == 0x09AF && b == 0x09BC { return 0x09DF }
        return Normalizer.compose(a, b)
    }

    func setupMasks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        for i in buffer.items.indices {
            let (c, p) = SyllabicData.indic(buffer.items[i].codepoint)
            buffer.items[i].shaperCategory = c
            buffer.items[i].shaperPosition = p
        }
    }

    // MARK: predicates

    static func isOneOf(_ it: GlyphInfo, _ cats: [UInt8]) -> Bool {
        !it.ligated && cats.contains(it.shaperCategory)
    }
    static let consonantCats = [Cat.C, Cat.CS, Cat.Ra, Cat.CM, Cat.V, Cat.PLACEHOLDER, Cat.DOTTEDCIRCLE]
    static func isConsonant(_ it: GlyphInfo) -> Bool { isOneOf(it, consonantCats) }
    static func isJoiner(_ it: GlyphInfo) -> Bool { isOneOf(it, [Cat.ZWJ, Cat.ZWNJ]) }
    static func isHalant(_ it: GlyphInfo) -> Bool { isOneOf(it, [Cat.H]) }

    func wouldSubstitute(_ lookups: ArraySlice<ShapeMap.LookupEntry>, _ glyphs: [UInt16]) -> Bool {
        guard let font else { return false }
        return ShapePlan.wouldSubstitute(font, lookups, glyphs, zeroContext: zeroContext)
    }

    // MARK: pauses

    func setupSyllables(_ buffer: inout ShapingBuffer) {
        _ = Self.machine.find(&buffer)
        var start = 0
        while start < buffer.items.count {
            let end = buffer.nextSyllable(start)
            buffer.recordCut(start, end)
            start = end
        }
    }

    func consonantPosition(_ consonant: UInt16) -> UInt8 {
        let v = viramaGlyph
        if wouldSubstitute(blwfLookups, [v, consonant]) || wouldSubstitute(blwfLookups, [consonant, v])
            || wouldSubstitute(vatuLookups, [v, consonant]) || wouldSubstitute(vatuLookups, [consonant, v]) {
            return Pos.belowC
        }
        if wouldSubstitute(pstfLookups, [v, consonant]) || wouldSubstitute(pstfLookups, [consonant, v]) { return Pos.postC }
        if wouldSubstitute(prefLookups, [v, consonant]) || wouldSubstitute(prefLookups, [consonant, v]) { return Pos.postC }
        return Pos.baseC
    }

    func initialReordering(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        if viramaGlyph != 0 {
            for i in buffer.items.indices where buffer.items[i].shaperPosition == Pos.baseC {
                buffer.items[i].shaperPosition = consonantPosition(buffer.items[i].glyph)
            }
        }
        buffer.insertDottedCircles(brokenType: SyllableType.broken.rawValue, category: Cat.DOTTEDCIRCLE,
                                   repha: Cat.Repha, position: Pos.end)
        var start = 0
        while start < buffer.items.count {
            var end = buffer.nextSyllable(start)
            buffer.recordCut(start, end)
            end = buffer.nextSyllable(start)
            switch SyllableType(rawValue: buffer.items[start].syllable & 0x0F) {
            case .consonant, .vowel, .broken, .standalone:
                initialReorderConsonantSyllable(&buffer, start, end)
            default:
                break
            }
            start = end
        }
    }

    func initialReorderConsonantSyllable(_ buffer: inout ShapingBuffer, _ start: Int, _ end: Int) {
        // Kannada: Ra,H,ZWJ behaves like Ra,ZWJ,H.
        if script == .knda && start + 3 <= end && Self.isOneOf(buffer.items[start], [Cat.Ra])
            && Self.isOneOf(buffer.items[start + 1], [Cat.H]) && Self.isOneOf(buffer.items[start + 2], [Cat.ZWJ]) {
            buffer.mergeClusters((start + 1)..<(start + 3))
            buffer.items.swapAt(start + 1, start + 2)
        }

        // 1. Find the base consonant.
        var base = end
        var hasReph = false
        do {
            var limit = start
            let items = buffer.items
            if masks[Self.rphf] != 0 && start + 3 <= end
                && ((config.rephMode == .implicit && !Self.isJoiner(items[start + 2]))
                    || (config.rephMode == .explicit && items[start + 2].shaperCategory == Cat.ZWJ)) {
                let glyphs = [items[start].glyph, items[start + 1].glyph, config.rephMode == .explicit ? items[start + 2].glyph : 0]
                if wouldSubstitute(rphfLookups, Array(glyphs[0..<2]))
                    || (config.rephMode == .explicit && wouldSubstitute(rphfLookups, glyphs)) {
                    limit += 2
                    while limit < end && Self.isJoiner(items[limit]) { limit += 1 }
                    base = start
                    hasReph = true
                }
            } else if config.rephMode == .logicalRepha && items[start].shaperCategory == Cat.Repha {
                limit += 1
                while limit < end && Self.isJoiner(items[limit]) { limit += 1 }
                base = start
                hasReph = true
            }

            var i = end
            var seenBelow = false
            repeat {
                i -= 1
                if Self.isConsonant(items[i]) {
                    let p = items[i].shaperPosition
                    if p != Pos.belowC && (p != Pos.postC || seenBelow) {
                        base = i
                        break
                    }
                    if p == Pos.belowC { seenBelow = true }
                    base = i
                } else if start < i && items[i].shaperCategory == Cat.ZWJ && items[i - 1].shaperCategory == Cat.H {
                    break
                }
            } while i > limit

            if hasReph && base == start && limit - base <= 2 { hasReph = false }
        }

        // Reorder characters.
        for i in start..<base { buffer.items[i].shaperPosition = min(Pos.preC, buffer.items[i].shaperPosition) }
        if base < end { buffer.items[base].shaperPosition = Pos.baseC }
        if hasReph { buffer.items[start].shaperPosition = Pos.raToBecomeReph }

        // Old spec: move the first post-base halant after the last consonant.
        if isOldSpec {
            let disallowDoubleHalants = script == .knda
            var i = base + 1
            while i < end {
                if buffer.items[i].shaperCategory == Cat.H {
                    var j = end - 1
                    while j > i {
                        if Self.isConsonant(buffer.items[j]) || (disallowDoubleHalants && buffer.items[j].shaperCategory == Cat.H) { break }
                        j -= 1
                    }
                    if buffer.items[j].shaperCategory != Cat.H && j > i {
                        let t = buffer.items.remove(at: i)
                        buffer.items.insert(t, at: j)
                    }
                    break
                }
                i += 1
            }
        }

        // Attach misc marks to the previous character, to move with it.
        do {
            var lastPosition = Pos.start
            for i in start..<end {
                let cat = buffer.items[i].shaperCategory
                if [Cat.ZWJ, Cat.ZWNJ, Cat.N, Cat.RS, Cat.CM, Cat.H].contains(cat) {
                    buffer.items[i].shaperPosition = lastPosition
                    if cat == Cat.H && buffer.items[i].shaperPosition == Pos.preM {
                        // Uniscribe doesn't move the halant with a left matra.
                        var j = i
                        while j > start {
                            if buffer.items[j - 1].shaperPosition != Pos.preM {
                                buffer.items[i].shaperPosition = buffer.items[j - 1].shaperPosition
                                break
                            }
                            j -= 1
                        }
                    }
                } else if buffer.items[i].shaperPosition != Pos.smvd {
                    if cat == Cat.MPst && i > start && buffer.items[i - 1].shaperCategory == Cat.SM {
                        buffer.items[i - 1].shaperPosition = buffer.items[i].shaperPosition
                    }
                    lastPosition = buffer.items[i].shaperPosition
                }
            }
        }

        // Post-base consonants own anything before them since the last consonant or matra.
        do {
            var last = base
            var i = base + 1
            while i < end {
                if Self.isConsonant(buffer.items[i]) {
                    var j = last + 1
                    while j < i {
                        if buffer.items[j].shaperPosition < Pos.smvd { buffer.items[j].shaperPosition = buffer.items[i].shaperPosition }
                        j += 1
                    }
                    last = i
                } else if [Cat.M, Cat.MPst].contains(buffer.items[i].shaperCategory) {
                    last = i
                }
                i += 1
            }
        }

        do {
            // Stable sort by position, remembering where each glyph came from.
            var order = Array(0..<(end - start))
            var slice = Array(buffer.items[start..<end])
            for i in 1..<max(1, slice.count) {
                var j = i
                let t = slice[i], o = order[i]
                while j > 0 && slice[j - 1].shaperPosition > t.shaperPosition {
                    slice[j] = slice[j - 1]
                    order[j] = order[j - 1]
                    j -= 1
                }
                slice[j] = t
                order[j] = o
            }
            buffer.items.replaceSubrange(start..<end, with: slice)

            // Find the base again; flip a left-matra sequence.
            var firstLeftMatra = end, lastLeftMatra = end
            base = end
            for i in start..<end {
                if buffer.items[i].shaperPosition == Pos.baseC {
                    base = i
                    break
                } else if buffer.items[i].shaperPosition == Pos.preM {
                    if firstLeftMatra == end { firstLeftMatra = i }
                    lastLeftMatra = i
                }
            }
            if firstLeftMatra < lastLeftMatra {
                buffer.items[firstLeftMatra...lastLeftMatra].reverse()
                order[(firstLeftMatra - start)...(lastLeftMatra - start)].reverse()
                var i = firstLeftMatra
                for j in i...lastLeftMatra where [Cat.M, Cat.MPst].contains(buffer.items[j].shaperCategory) {
                    buffer.items[i...j].reverse()
                    order[(i - start)...(j - start)].reverse()
                    i = j + 1
                }
            }

            if isOldSpec || end - start > 127 {
                buffer.mergeClusters(base..<end)
            } else {
                var i = base
                while i < end {
                    if order[i - start] != -1 {
                        var lo = i, hi = i
                        var j = start + order[i - start]
                        while j != i {
                            lo = min(lo, j)
                            hi = max(hi, j)
                            let next = start + order[j - start]
                            order[j - start] = -1
                            j = next
                        }
                        buffer.mergeClusters(max(base, lo)..<(hi + 1))
                    }
                    i += 1
                }
            }
        }

        // Masks.
        do {
            var i = start
            while i < end && buffer.items[i].shaperPosition == Pos.raToBecomeReph {
                buffer.items[i].mask |= masks[Self.rphf]
                i += 1
            }
            var mask = masks[Self.half]
            if !isOldSpec && !config.blwfPostOnly { mask |= masks[Self.blwf] }
            for i in start..<base { buffer.items[i].mask |= mask }
            mask = masks[Self.blwf] | masks[Self.abvf] | masks[Self.pstf]
            if base + 1 < end { for i in (base + 1)..<end { buffer.items[i].mask |= mask } }
        }

        if isOldSpec && script == .deva {
            // Old-spec eyelash Ra.
            var i = start
            while i + 1 < base {
                if buffer.items[i].shaperCategory == Cat.Ra && buffer.items[i + 1].shaperCategory == Cat.H
                    && (i + 2 == base || buffer.items[i + 2].shaperCategory != Cat.ZWJ) {
                    buffer.items[i].mask |= masks[Self.blwf]
                    buffer.items[i + 1].mask |= masks[Self.blwf]
                }
                i += 1
            }
        }

        // A Halant,Ra sequence for pre-base reordering.
        if masks[Self.pref] != 0 && base + 2 < end {
            var i = base + 1
            while i + 1 < end {
                if wouldSubstitute(prefLookups, [buffer.items[i].glyph, buffer.items[i + 1].glyph]) {
                    buffer.items[i].mask |= masks[Self.pref]
                    buffer.items[i + 1].mask |= masks[Self.pref]
                    break
                }
                i += 1
            }
        }

        // ZWNJ disables half forms.
        if start + 1 < end {
            for i in (start + 1)..<end where Self.isJoiner(buffer.items[i]) {
                let nonJoiner = buffer.items[i].shaperCategory == Cat.ZWNJ
                var j = i
                repeat {
                    j -= 1
                    if nonJoiner { buffer.items[j].mask &= ~masks[Self.half] }
                } while j > start && !Self.isConsonant(buffer.items[j])
            }
        }
    }

    func finalReordering(_ buffer: inout ShapingBuffer) {
        guard !buffer.items.isEmpty else { return }
        var start = 0
        while start < buffer.items.count {
            let end = buffer.nextSyllable(start)
            finalReorderSyllable(&buffer, start, end)
            start = end
        }
    }

    func finalReorderSyllable(_ buffer: inout ShapingBuffer, _ start: Int, _ end: Int) {
        // Recover halants that lost their category in a ligate-then-multiply.
        if viramaGlyph != 0 {
            for i in start..<end where buffer.items[i].glyph == viramaGlyph && buffer.items[i].ligated && buffer.items[i].multiplied {
                buffer.items[i].shaperCategory = Cat.H
                buffer.items[i].ligated = false
                buffer.items[i].multiplied = false
            }
        }

        var tryPref = masks[Self.pref] != 0
        var base = start
        while base < end {
            if buffer.items[base].shaperPosition >= Pos.baseC {
                if tryPref && base + 1 < end {
                    for i in (base + 1)..<end where buffer.items[i].mask & masks[Self.pref] != 0 {
                        if !(buffer.items[i].substituted && buffer.items[i].ligated && !buffer.items[i].multiplied) {
                            // A pref candidate that didn't form: the base is around here.
                            base = i
                            while base < end && Self.isHalant(buffer.items[base]) { base += 1 }
                            if base < end { buffer.items[base].shaperPosition = Pos.baseC }
                            tryPref = false
                        }
                        break
                    }
                    if base == end { break }
                }
                // Malayalam: skip over unformed below- (but not post-) forms.
                if script == .mlym {
                    var i = base + 1
                    while i < end {
                        while i < end && Self.isJoiner(buffer.items[i]) { i += 1 }
                        if i == end || !Self.isHalant(buffer.items[i]) { break }
                        i += 1
                        while i < end && Self.isJoiner(buffer.items[i]) { i += 1 }
                        if i < end && Self.isConsonant(buffer.items[i]) && buffer.items[i].shaperPosition == Pos.belowC {
                            base = i
                            buffer.items[base].shaperPosition = Pos.baseC
                        }
                        i += 1
                    }
                }
                if start < base && buffer.items[base].shaperPosition > Pos.baseC { base -= 1 }
                break
            }
            base += 1
        }
        if base == end && start < base && Self.isOneOf(buffer.items[base - 1], [Cat.ZWJ]) { base -= 1 }
        if base < end {
            while start < base && Self.isOneOf(buffer.items[base], [Cat.N, Cat.H]) { base -= 1 }
        }

        // Reorder pre-base matras.
        if start + 1 < end && start < base {
            var newPosition = base == end ? base - 2 : base - 1
            if script != .mlym && script != .taml {
                search: while true {
                    while newPosition > start && !Self.isOneOf(buffer.items[newPosition], [Cat.M, Cat.MPst, Cat.H]) { newPosition -= 1 }
                    if Self.isHalant(buffer.items[newPosition]) && buffer.items[newPosition].shaperPosition != Pos.preM {
                        if newPosition + 1 < end && buffer.items[newPosition + 1].shaperCategory == Cat.ZWJ && newPosition > start {
                            newPosition -= 1
                            continue search
                        }
                    } else {
                        newPosition = start
                    }
                    break
                }
            }
            if start < newPosition && buffer.items[newPosition].shaperPosition != Pos.preM {
                var i = newPosition
                while i > start {
                    if buffer.items[i - 1].shaperPosition == Pos.preM {
                        let old = i - 1
                        if old < base && base <= newPosition { base -= 1 }
                        let t = buffer.items.remove(at: old)
                        buffer.items.insert(t, at: newPosition)
                        buffer.mergeClusters(newPosition..<min(end, base + 1))
                        newPosition -= 1
                    }
                    i -= 1
                }
            } else {
                for i in start..<base where buffer.items[i].shaperPosition == Pos.preM {
                    buffer.mergeClusters(i..<min(end, base + 1))
                    break
                }
            }
        }

        // Reorder reph.
        let first = buffer.items[start]
        if start + 1 < end && first.shaperPosition == Pos.raToBecomeReph
            && ((first.shaperCategory == Cat.Repha) != (first.ligated && !first.multiplied)) {
            let newRephPosition = rephTarget(buffer, start, end, base)
            buffer.mergeClusters(start..<(newRephPosition + 1))
            let reph = buffer.items.remove(at: start)
            buffer.items.insert(reph, at: newRephPosition)
            if start < base && base <= newRephPosition { base -= 1 }
        }

        // Reorder pre-base-reordering consonants.
        if tryPref && base + 1 < end {
            for i in (base + 1)..<end where buffer.items[i].mask & masks[Self.pref] != 0 {
                if buffer.items[i].ligated && !buffer.items[i].multiplied {
                    var newPosition = base
                    if script != .mlym && script != .taml {
                        while newPosition > start && !Self.isOneOf(buffer.items[newPosition - 1], [Cat.M, Cat.MPst, Cat.H]) { newPosition -= 1 }
                    }
                    if newPosition > start && Self.isHalant(buffer.items[newPosition - 1]) {
                        if newPosition < end && Self.isJoiner(buffer.items[newPosition]) { newPosition += 1 }
                    }
                    let old = i
                    buffer.mergeClusters(newPosition..<(old + 1))
                    let t = buffer.items.remove(at: old)
                    buffer.items.insert(t, at: newPosition)
                    if newPosition <= base && base < old { base += 1 }
                }
                break
            }
        }

        // 'init' on a left matra at the start of a word.
        if buffer.items[start].shaperPosition == Pos.preM {
            let previous: Unicode.GeneralCategory = start > 0 ? buffer.items[start - 1].generalCategory
                : buffer.preContext.first.flatMap { Unicode.Scalar($0)?.properties.generalCategory } ?? .spaceSeparator
            switch previous {
            case .format, .unassigned, .privateUse, .surrogate, .lowercaseLetter, .modifierLetter, .otherLetter,
                 .titlecaseLetter, .uppercaseLetter, .spacingMark, .enclosingMark, .nonspacingMark:
                break
            default:
                buffer.items[start].mask |= masks[Self.initial]
            }
        }
    }

    /// Where the reph goes (final reordering steps 1–6).
    func rephTarget(_ buffer: ShapingBuffer, _ start: Int, _ end: Int, _ base: Int) -> Int {
        let items = buffer.items
        let position = config.rephPosition
        // Step 2 (and 5): after the first explicit halant between the reph and the main consonant.
        func afterHalant() -> Int? {
            var p = start + 1
            while p < base && !Self.isHalant(items[p]) { p += 1 }
            if p < base && Self.isHalant(items[p]) {
                if p + 1 < base && Self.isJoiner(items[p + 1]) { p += 1 }
                return p
            }
            return nil
        }
        if position != Pos.afterPost {
            if let p = afterHalant() { return p }
            if position == Pos.afterMain {
                var p = base
                while p + 1 < end && items[p + 1].shaperPosition <= Pos.afterMain { p += 1 }
                if p < end { return p }
            }
            if position == Pos.afterSub {
                var p = base
                while p + 1 < end && ![Pos.postC, Pos.afterPost, Pos.smvd].contains(items[p + 1].shaperPosition) { p += 1 }
                if p < end { return p }
            }
        }
        if let p = afterHalant() { return p }
        // Step 6: the end of the syllable.
        var p = end - 1
        while p > start && items[p].shaperPosition == Pos.smvd { p -= 1 }
        if Self.isHalant(items[p]) {
            if base + 1 < p {
                for i in (base + 1)..<p where [Cat.M, Cat.MPst].contains(items[i].shaperCategory) { p -= 1 }
            }
        }
        return p
    }
}
