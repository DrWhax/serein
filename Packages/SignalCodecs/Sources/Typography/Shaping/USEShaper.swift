// The Universal Shaping Engine: Brahmi-derived and other complex scripts without a shaper
// of their own (Sinhala, Tibetan, Javanese, Balinese, Tai Tham, Chakma, Mongolian, N'Ko,
// Adlam, ...), and the Indic scripts under their '*3' tags.
//
// Ported from HarfBuzz 15.2 (hb-ot-shaper-use.cc, hb-ot-shaper-use-machine.rl; MIT licence,
// Copyright © 2015 Mozilla Foundation, © 2015 Google, Inc.). Joining scripts get Arabic
// joining masks; other scripts get topographical (isol/init/medi/fina) masks per cluster.

enum USECategory {
    static let O: UInt8 = 0, B: UInt8 = 1, N: UInt8 = 4, GB: UInt8 = 5, CGJ: UInt8 = 6, SUB: UInt8 = 11,
               H: UInt8 = 12, HN: UInt8 = 13, ZWNJ: UInt8 = 14, WJ: UInt8 = 16, R: UInt8 = 18,
               VPre: UInt8 = 22, VMPre: UInt8 = 23, FAbv: UInt8 = 24, FBlw: UInt8 = 25, FPst: UInt8 = 26,
               MAbv: UInt8 = 27, MBlw: UInt8 = 28, MPst: UInt8 = 29, MPre: UInt8 = 30, CMAbv: UInt8 = 31,
               CMBlw: UInt8 = 32, VAbv: UInt8 = 33, VBlw: UInt8 = 34, VPst: UInt8 = 35, VMAbv: UInt8 = 37,
               VMBlw: UInt8 = 38, VMPst: UInt8 = 39, SMAbv: UInt8 = 41, SMBlw: UInt8 = 42, CS: UInt8 = 43,
               IS: UInt8 = 44, FMAbv: UInt8 = 45, FMBlw: UInt8 = 46, FMPst: UInt8 = 47, Sk: UInt8 = 48,
               G: UInt8 = 49, J: UInt8 = 50, SB: UInt8 = 51, SE: UInt8 = 52, HVM: UInt8 = 53, HM: UInt8 = 54,
               HR: UInt8 = 55, RK: UInt8 = 56
}

final class USEShaper: ComplexShaper {
    typealias Cat = USECategory

    enum SyllableType: UInt8 {
        case viramaTerminated = 0, sakotTerminated, standard, numberJoinerTerminated, numeral, symbol,
             hieroglyph, broken, nonCluster
    }

    static let machine: SyllableMachine = {
        typealias P = SyllablePattern
        func a(_ c: UInt8...) -> P { .cats(c.reduce(UInt64(0)) { $0 | 1 << UInt64($1) }) }
        let h = a(Cat.H, Cat.HVM, Cat.IS, Cat.Sk)
        let consonantModifiers = P.star(a(Cat.CMAbv)) + P.star(a(Cat.CMBlw))
            + P.star(((h + a(Cat.B)) | a(Cat.SUB)) + P.star(a(Cat.CMAbv)) + P.star(a(Cat.CMBlw)))
        let medialConsonants = a(Cat.MPre).opt + a(Cat.MAbv).opt + a(Cat.MBlw).opt + a(Cat.MPst).opt
        let dependentVowels = (P.star(a(Cat.VPre)) + P.star(a(Cat.VAbv)) + P.star(a(Cat.VBlw)) + P.star(a(Cat.VPst))) | a(Cat.H)
        let vowelModifiers = a(Cat.HVM).opt + P.star(a(Cat.VMPre)) + P.star(a(Cat.VMAbv)) + P.star(a(Cat.VMBlw)) + P.star(a(Cat.VMPst))
        let finalConsonants = P.star(a(Cat.FAbv)) + P.star(a(Cat.FBlw)) + P.star(a(Cat.FPst))
        let finalModifiers = (P.star(a(Cat.FMAbv)) + P.star(a(Cat.FMBlw))) | a(Cat.FMPst).opt
        let start = a(Cat.R, Cat.CS).opt + a(Cat.B, Cat.GB)
        let middle = consonantModifiers + medialConsonants + dependentVowels + vowelModifiers + P.star(a(Cat.Sk) + a(Cat.B))
        let complexTail = middle + finalConsonants + finalModifiers
        let numberJoinerTail = P.star(a(Cat.HN) + a(Cat.N)) + a(Cat.HN)
        let numeralTail = (a(Cat.HN) + a(Cat.N)).plus
        let symbolTail = (a(Cat.SMAbv).plus + P.star(a(Cat.SMBlw))) | a(Cat.SMBlw).plus
        let viramaTail = consonantModifiers + a(Cat.IS, Cat.RK)
        let sakotTail = middle + a(Cat.Sk)
        let tail = P.alt([complexTail, sakotTail, symbolTail, viramaTail])
        let zwnj = a(Cat.ZWNJ).opt
        let hieroglyph = P.star(a(Cat.SB)) + a(Cat.G) + a(Cat.HR).opt + a(Cat.HM).opt + P.star(a(Cat.SE))
            + P.star(a(Cat.J) + P.star(a(Cat.SB)) + (a(Cat.G) + a(Cat.HR).opt + a(Cat.HM).opt + P.star(a(Cat.SE))).opt)
        return SyllableMachine([
            (start + viramaTail + zwnj, SyllableType.viramaTerminated.rawValue),
            (start + sakotTail + zwnj, SyllableType.sakotTerminated.rawValue),
            (start + complexTail + zwnj, SyllableType.standard.rawValue),
            (a(Cat.N) + numberJoinerTail + zwnj, SyllableType.numberJoinerTerminated.rawValue),
            (a(Cat.N) + numeralTail.opt + zwnj, SyllableType.numeral.rawValue),
            (a(Cat.O, Cat.GB, Cat.SB) + tail.opt + zwnj, SyllableType.symbol.rawValue),
            (hieroglyph + zwnj, SyllableType.hieroglyph.rawValue),
            (a(Cat.FMPst), SyllableType.nonCluster.rawValue),
            (a(Cat.R).opt + P.alt([tail, numberJoinerTail, numeralTail]) + zwnj, SyllableType.broken.rawValue),
            (.anything, SyllableType.nonCluster.rawValue),
        ])
    }()

    /// HarfBuzz's has_arabic_joining.
    static let joiningScripts: Set<String> = ["adlm", "arab", "chrs", "rohg", "mand", "mani", "mong", "nkoo",
                                               "ougr", "phag", "phlp", "sogd", "syrc"]
    static let basicFeatures = ["rkrf", "abvf", "blwf", "half", "pstf", "vatu", "cjct"]
    static let topographicalFeatures = ["isol", "init", "medi", "fina"]
    static let otherFeatures = ["abvs", "blws", "haln", "pres", "psts"]

    let rphfMask: UInt32
    let arabic: ArabicShaper?
    let topographicalMasks: [UInt32]

    init(rphfMask: UInt32 = 0, arabic: ArabicShaper? = nil, topographicalMasks: [UInt32] = [UInt32](repeating: 0, count: 4)) {
        self.rphfMask = rphfMask
        self.arabic = arabic
        self.topographicalMasks = topographicalMasks
    }

    var normalizationMode: NormalizationMode { .composedDiacriticsNoShortCircuit }
    var zeroWidthMarks: ZeroWidthMarks { .byGDEFEarly }
    var fallbackPosition: Bool { false }

    func collectFeatures(_ map: inout MapBuilder, _ props: PlanProperties) {
        map.addGSUBPause { plan, buffer in (plan.shaper as? USEShaper)?.setupSyllables(plan, &buffer) }
        map.enableFeature("locl", .perSyllable)
        map.enableFeature("ccmp", .perSyllable)
        map.enableFeature("nukt", .perSyllable)
        map.enableFeature("akhn", [.manualZWJ, .perSyllable])
        map.addGSUBPause { _, buffer in buffer.clearSubstitutionFlags() }
        map.addFeature("rphf", [.manualZWJ, .perSyllable])
        map.addGSUBPause { plan, buffer in (plan.shaper as? USEShaper)?.recordRphf(&buffer) }
        map.addGSUBPause { _, buffer in buffer.clearSubstitutionFlags() }
        map.enableFeature("pref", [.manualZWJ, .perSyllable])
        map.addGSUBPause { _, buffer in Self.recordPref(&buffer) }
        for tag in Self.basicFeatures { map.enableFeature(tag, [.manualZWJ, .perSyllable]) }
        map.addGSUBPause { _, buffer in Self.reorder(&buffer) }
        map.addGSUBPause(nil)  // hb_syllabic_clear_var
        for tag in Self.topographicalFeatures { map.addFeature(tag) }
        map.addGSUBPause(nil)
        for tag in Self.otherFeatures { map.enableFeature(tag, .manualZWJ) }
    }

    func compiled(_ info: PlanInfo) -> any ComplexShaper {
        USEShaper(rphfMask: info.map.oneMask("rphf"),
                  arabic: Self.joiningScripts.contains("\(info.props.script)") ? ArabicShaper.compile(info) : nil,
                  topographicalMasks: Self.topographicalFeatures.map { tag in
                      let m = info.map.oneMask(tag)
                      return m == info.map.globalMask ? 0 : m
                  })
    }

    func preprocessText(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        buffer.applyVowelConstraints(script: plan.props.script)
    }

    func compose(_ a: UInt32, _ b: UInt32) -> UInt32? {
        if let s = Unicode.Scalar(a), [.nonspacingMark, .spacingMark, .enclosingMark].contains(s.properties.generalCategory) { return nil }
        return Normalizer.compose(a, b)
    }

    func setupMasks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        arabic?.setupMasks(plan, &buffer)
        for i in buffer.items.indices { buffer.items[i].shaperCategory = SyllabicData.use(buffer.items[i].codepoint) }
    }

    // MARK: pauses

    func setupSyllables(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        // The machine skips CGJ, and ZWNJ before a mark.
        let items = buffer.items
        var included: [Int] = []
        for (i, it) in items.enumerated() where it.shaperCategory != Cat.CGJ {
            if it.shaperCategory == Cat.ZWNJ, let k = items[(i + 1)...].firstIndex(where: { $0.shaperCategory != Cat.CGJ }),
               items[k].isUnicodeMark {
                continue
            }
            included.append(i)
        }
        Self.machine.find(&buffer, included: included)
        var start = 0
        while start < buffer.items.count {
            let end = buffer.nextSyllable(start)
            buffer.recordCut(start, end)
            start = end
        }
        setupRphfMask(&buffer)
        setupTopographicalMasks(&buffer)
    }

    func syllables(_ buffer: ShapingBuffer) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var start = 0
        while start < buffer.items.count {
            let end = buffer.nextSyllable(start)
            out.append(start..<end)
            start = end
        }
        return out
    }

    func setupRphfMask(_ buffer: inout ShapingBuffer) {
        guard rphfMask != 0 else { return }
        for r in syllables(buffer) {
            let limit = buffer.items[r.lowerBound].shaperCategory == Cat.R ? 1 : min(3, r.count)
            for i in r.lowerBound..<(r.lowerBound + limit) { buffer.items[i].mask |= rphfMask }
        }
    }

    func setupTopographicalMasks(_ buffer: inout ShapingBuffer) {
        guard arabic == nil else { return }
        let all = topographicalMasks.reduce(0, |)
        guard all != 0 else { return }
        let others = ~all
        enum Form: Int { case isol = 0, initial, medi, fina }
        var lastStart = 0
        var lastForm: Form?
        for r in syllables(buffer) {
            let start = r.lowerBound, end = r.upperBound
            var type = SyllableType(rawValue: buffer.items[start].syllable & 0x0F) ?? .nonCluster
            var base = start
            if [Cat.R, Cat.CS].contains(buffer.items[base].shaperCategory) { base += 1 }
            if base < end && buffer.items[base].shaperCategory == Cat.GB { type = .nonCluster }
            switch type {
            case .hieroglyph, .nonCluster, .symbol:
                lastForm = nil
            default:
                let join = lastForm == .fina || lastForm == .isol
                if join {
                    let fixed: Form = lastForm == .fina ? .medi : .initial
                    for i in lastStart..<start { buffer.items[i].mask = (buffer.items[i].mask & others) | topographicalMasks[fixed.rawValue] }
                }
                let form: Form = join ? .fina : .isol
                lastForm = form
                for i in start..<end { buffer.items[i].mask = (buffer.items[i].mask & others) | topographicalMasks[form.rawValue] }
            }
            lastStart = start
            // A ZWNJ can sit inside the preceding syllable.
            if buffer.items[start..<end].contains(where: { $0.shaperCategory == Cat.ZWNJ }) { lastForm = nil }
        }
    }

    func recordRphf(_ buffer: inout ShapingBuffer) {
        guard rphfMask != 0 else { return }
        for r in syllables(buffer) {
            var i = r.lowerBound
            while i < r.upperBound && buffer.items[i].mask & rphfMask != 0 {
                if buffer.items[i].substituted {
                    buffer.items[i].shaperCategory = Cat.R
                    break
                }
                i += 1
            }
        }
    }

    static func recordPref(_ buffer: inout ShapingBuffer) {
        var start = 0
        while start < buffer.items.count {
            let end = buffer.nextSyllable(start)
            for i in start..<end where buffer.items[i].substituted {
                buffer.items[i].shaperCategory = Cat.VPre
                break
            }
            start = end
        }
    }

    static func isHalant(_ it: GlyphInfo) -> Bool {
        [Cat.H, Cat.HVM, Cat.IS].contains(it.shaperCategory) && !it.ligated
    }

    static let postBase: Set<UInt8> = [Cat.FAbv, Cat.FBlw, Cat.FPst, Cat.FMAbv, Cat.FMBlw, Cat.FMPst, Cat.MAbv, Cat.MBlw,
                                       Cat.MPst, Cat.MPre, Cat.VAbv, Cat.VBlw, Cat.VPst, Cat.VPre, Cat.VMAbv, Cat.VMBlw,
                                       Cat.VMPst, Cat.VMPre]

    static func reorder(_ buffer: inout ShapingBuffer) {
        buffer.insertDottedCircles(brokenType: SyllableType.broken.rawValue, category: Cat.B, repha: Cat.R, position: nil)
        var start = 0
        while start < buffer.items.count {
            let end = buffer.nextSyllable(start)
            reorderSyllable(&buffer, start, end)
            start = end
        }
    }

    static func reorderSyllable(_ buffer: inout ShapingBuffer, _ start: Int, _ end: Int) {
        guard let type = SyllableType(rawValue: buffer.items[start].syllable & 0x0F),
              [.viramaTerminated, .sakotTerminated, .standard, .symbol, .broken].contains(type) else { return }
        // Move a repha forward, before the first post-base glyph.
        if buffer.items[start].shaperCategory == Cat.R && end - start > 1 {
            for i in (start + 1)..<end {
                let isPostBase = postBase.contains(buffer.items[i].shaperCategory) || isHalant(buffer.items[i])
                if isPostBase || i == end - 1 {
                    let target = isPostBase ? i - 1 : i
                    buffer.mergeClusters(start..<(target + 1))
                    let t = buffer.items.remove(at: start)
                    buffer.items.insert(t, at: target)
                    break
                }
            }
        }
        // Move pre-base vowels and vowel modifiers back, after the last halant.
        var j = start
        for i in start..<end {
            let c = buffer.items[i].shaperCategory
            if isHalant(buffer.items[i]) {
                j = i + 1
            } else if (c == Cat.VPre || c == Cat.VMPre) && buffer.items[i].ligatureComponent == 0 && j < i {
                buffer.mergeClusters(j..<(i + 1))
                let t = buffer.items.remove(at: i)
                buffer.items.insert(t, at: j)
            }
        }
    }
}
