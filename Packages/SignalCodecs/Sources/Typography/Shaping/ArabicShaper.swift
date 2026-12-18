// Arabic, Syriac, N'Ko, Mongolian and other joining scripts: a port of HarfBuzz 15.2's
// hb-ot-shaper-arabic.cc (MIT, https://github.com/harfbuzz/harfbuzz).
//
// Each letter gets one of isol/fina/fin2/fin3/medi/med2/init from the joining state machine
// over Unicode joining types (transparent marks skipped), as a mask bit, and each form
// feature runs in its own GSUB stage. 'stch' (Syriac abbreviation marks) is stretched with
// repeated tiles after positioning.
//
// Fonts without GSUB forms get the presentation-form fallback (ArabicFallback.swift).

final class ArabicShaper: ComplexShaper {
    enum Action: UInt8 {
        case isol = 0, fina, fin2, fin3, medi, med2, initial, none
        case stchFixed = 8, stchRepeating = 9
    }

    static let formFeatures = ["isol", "fina", "fin2", "fin3", "medi", "med2", "init"]

    let masks: [UInt32]
    let hasStch: Bool
    let fallback: ArabicFallbackPlan?

    init(masks: [UInt32] = [UInt32](repeating: 0, count: 8), hasStch: Bool = false, fallback: ArabicFallbackPlan? = nil) {
        self.masks = masks
        self.hasStch = hasStch
        self.fallback = fallback
    }

    var zeroWidthMarks: ZeroWidthMarks { .byGDEFLate }

    func collectFeatures(_ map: inout MapBuilder, _ props: PlanProperties) {
        // Each form feature in its own stage, so later forms see earlier substitutions.
        map.enableFeature("stch")
        map.addGSUBPause { plan, buffer in (plan.shaper as? ArabicShaper)?.recordStch(&buffer) }
        map.enableFeature("ccmp", .manualZWJ)
        map.enableFeature("locl", .manualZWJ)
        map.addGSUBPause(nil)
        for tag in Self.formFeatures {
            let syriac = tag.hasSuffix("2") || tag.hasSuffix("3")
            let fallback = props.script == .arab && !syriac
            map.addFeature(tag, fallback ? [.manualZWJ, .hasFallback] : .manualZWJ)
            map.addGSUBPause(nil)
        }
        map.addGSUBPause(nil)
        map.enableFeature("rlig", [.manualZWJ, .hasFallback])
        if props.script == .arab {
            map.addGSUBPause { plan, buffer in (plan.shaper as? ArabicShaper)?.fallback?.shape(&buffer) }
        }
        // calt in its own stage so it sees rlig's ligatures (HarfBuzz #1573).
        map.enableFeature("calt", .manualZWJ)
        if !props.fontHasFeature("rclt") { map.addGSUBPause(nil) }
        map.enableFeature("liga", .manualZWJ)
        map.enableFeature("clig", .manualZWJ)
        map.enableFeature("mset", .manualZWJ)
    }

    func compiled(_ info: PlanInfo) -> any ComplexShaper { Self.compile(info) }

    static func compile(_ info: PlanInfo) -> ArabicShaper {
        var masks = [UInt32](repeating: 0, count: 8)
        for (i, tag) in formFeatures.enumerated() { masks[i] = info.map.oneMask(tag) }
        // Only when the font has none of the (non-Syriac) form features.
        let needsFallback = info.props.script == .arab
            && formFeatures.allSatisfy { $0.hasSuffix("2") || $0.hasSuffix("3") || info.map.needsFallback($0) }
        return ArabicShaper(masks: masks, hasStch: info.map.oneMask("stch") != 0,
                            fallback: needsFallback ? ArabicFallbackPlan.make(info) : nil)
    }

    func setupMasks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        Self.joining(&buffer)
        if plan.props.script == .mong {
            for i in buffer.items.indices.dropFirst() where (0x180B...0x180D).contains(buffer.items[i].codepoint) || buffer.items[i].codepoint == 0x180F {
                buffer.items[i].shaperCategory = buffer.items[i - 1].shaperCategory
            }
        }
        for i in buffer.items.indices {
            let action = Int(buffer.items[i].shaperCategory)
            if action < masks.count { buffer.items[i].mask |= masks[action] }
        }
    }

    // MARK: joining

    /// Joining type columns of the state machine: U, L, R, D (and C), Alaph, Dalath-Rish.
    enum Column: Int { case u = 0, l, r, d, alaph, dalathRish }

    /// get_joining_type: nil for transparent characters.
    static func joiningColumn(_ u: UInt32) -> Column? {
        switch u {
        case 0x0710: return .alaph
        case 0x0715, 0x0716, 0x072A, 0x072F: return .dalathRish
        default: break
        }
        switch CharacterProperties(u).joiningType {
        case .t: return nil
        case .l: return .l
        case .r: return .r
        case .d, .c: return .d
        case .u: return .u
        }
    }

    /// (previous glyph's action, this glyph's action, next state) per state and column.
    static let table: [[(Action, Action, Int)]] = [
        // State 0: prev was U, not willing to join.
        [(.none, .none, 0), (.none, .isol, 2), (.none, .isol, 1), (.none, .isol, 2), (.none, .isol, 1), (.none, .isol, 6)],
        // State 1: prev was R or isol/alaph, not willing to join.
        [(.none, .none, 0), (.none, .isol, 2), (.none, .isol, 1), (.none, .isol, 2), (.none, .fin2, 5), (.none, .isol, 6)],
        // State 2: prev was D/L in isol form, willing to join.
        [(.none, .none, 0), (.none, .isol, 2), (.initial, .fina, 1), (.initial, .fina, 3), (.initial, .fina, 4), (.initial, .fina, 6)],
        // State 3: prev was D in fina form, willing to join.
        [(.none, .none, 0), (.none, .isol, 2), (.medi, .fina, 1), (.medi, .fina, 3), (.medi, .fina, 4), (.medi, .fina, 6)],
        // State 4: prev was fina alaph, not willing to join.
        [(.none, .none, 0), (.none, .isol, 2), (.med2, .isol, 1), (.med2, .isol, 2), (.med2, .fin2, 5), (.med2, .isol, 6)],
        // State 5: prev was fin2/fin3 alaph, not willing to join.
        [(.none, .none, 0), (.none, .isol, 2), (.isol, .isol, 1), (.isol, .isol, 2), (.isol, .fin2, 5), (.isol, .isol, 6)],
        // State 6: prev was dalath/rish, not willing to join.
        [(.none, .none, 0), (.none, .isol, 2), (.none, .isol, 1), (.none, .isol, 2), (.none, .fin3, 5), (.none, .isol, 6)],
    ]

    static func joining(_ buffer: inout ShapingBuffer) {
        var prev: Int?
        var state = 0
        // The nearest non-transparent character before the buffer sets the starting state.
        for u in buffer.preContext {
            guard let column = joiningColumn(u) else { continue }
            state = table[state][column.rawValue].2
            break
        }
        for i in buffer.items.indices {
            guard let column = joiningColumn(buffer.items[i].codepoint) else {
                buffer.items[i].shaperCategory = Action.none.rawValue
                continue
            }
            let (prevAction, currentAction, next) = table[state][column.rawValue]
            if prevAction != .none, let prev { buffer.items[prev].shaperCategory = prevAction.rawValue }
            buffer.items[i].shaperCategory = currentAction.rawValue
            prev = i
            state = next
        }
        // The nearest non-transparent character after it can change the last letter's form.
        for u in buffer.postContext {
            guard let column = joiningColumn(u) else { continue }
            let prevAction = table[state][column.rawValue].0
            if prevAction != .none, let prev { buffer.items[prev].shaperCategory = prevAction.rawValue }
            break
        }
    }

    // MARK: stch

    /// record_stch (a GSUB pause after 'stch'): the pieces a multiple substitution made of a
    /// stretching mark alternate between fixed and repeating tiles.
    func recordStch(_ buffer: inout ShapingBuffer) {
        guard hasStch else { return }
        for i in buffer.items.indices where buffer.items[i].multiplied {
            let comp = buffer.items[i].ligatureComponent
            buffer.items[i].shaperCategory = (comp % 2 == 1 ? Action.stchRepeating : Action.stchFixed).rawValue
        }
    }

    func postprocessGlyphs(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        Self.applyStch(&buffer)
    }

    static func isStch(_ it: GlyphInfo) -> Bool {
        it.shaperCategory == Action.stchFixed.rawValue || it.shaperCategory == Action.stchRepeating.rawValue
    }

    static func isWord(_ c: Unicode.GeneralCategory) -> Bool {
        switch c {
        case .unassigned, .privateUse, .modifierLetter, .otherLetter, .spacingMark, .enclosingMark, .nonspacingMark,
             .decimalNumber, .letterNumber, .otherNumber, .currencySymbol, .modifierSymbol, .mathSymbol, .otherSymbol:
            return true
        default:
            return false
        }
    }

    /// apply_stch: fill the width of the word the stretching mark sits over with fixed tiles
    /// and as many copies of the repeating tiles as fit.
    static func applyStch(_ buffer: inout ShapingBuffer) {
        guard buffer.items.contains(where: isStch) else { return }
        let rtl = buffer.direction == .rightToLeft
        if !rtl { buffer.reverse() }
        defer { if !rtl { buffer.reverse() } }
        let font = buffer.font
        let maxGlyphs = 256

        struct Run {
            var start: Int, end: Int, copies: Int, overlap: Int, remaining: Int
        }
        // Measure.
        var runs: [Run] = []
        var extra = 0
        var i = buffer.items.count
        while i > 0 {
            guard isStch(buffer.items[i - 1]) else { i -= 1; continue }
            var wFixed = 0, wRepeating = 0, nFixed = 0, nRepeating = 0
            let end = i
            while i > 0 && isStch(buffer.items[i - 1]) {
                i -= 1
                let width = font.advance(buffer.items[i].glyph)
                if buffer.items[i].shaperCategory == Action.stchFixed.rawValue {
                    wFixed += width
                    nFixed += 1
                } else {
                    wRepeating += width
                    nRepeating += 1
                }
            }
            let start = i
            var context = i
            var wTotal = 0
            while context > 0, !isStch(buffer.items[context - 1]),
                  buffer.items[context - 1].isDefaultIgnorable || isWord(buffer.items[context - 1].generalCategory) {
                context -= 1
                wTotal += buffer.positions[context].xAdvance
            }
            var copies = 0
            let remainingSigned = wTotal - wFixed
            var remaining = wTotal - wFixed
            if remainingSigned > wRepeating && wRepeating > 0 { copies = remainingSigned / wRepeating - 1 }
            var overlap = 0
            let shortfall = remainingSigned - wRepeating * (copies + 1)
            if shortfall <= 0 { remaining = -shortfall }
            if shortfall > 0 && nRepeating > 0 {
                copies += 1
                let excess = (copies + 1) * wRepeating - remainingSigned
                if excess > 0 {
                    overlap = excess / (copies * nRepeating)
                    remaining = 0
                }
            }
            var maxCopies = 0
            if nRepeating > 0 && nFixed + nRepeating < maxGlyphs { maxCopies = (maxGlyphs - nFixed - nRepeating) / nRepeating }
            copies = min(copies, maxCopies)
            extra += copies * nRepeating
            runs.append(Run(start: start, end: end, copies: copies, overlap: overlap, remaining: remaining))
        }
        guard buffer.items.count + extra <= buffer.maxLength else { return }

        // Cut, back to front.
        var outItems: [GlyphInfo] = []
        var outPositions: [GlyphPosition] = []
        outItems.reserveCapacity(buffer.items.count + extra)
        outPositions.reserveCapacity(buffer.items.count + extra)
        var k = buffer.items.count
        for run in runs {
            while k > run.end {
                k -= 1
                outItems.append(buffer.items[k])
                outPositions.append(buffer.positions[k])
            }
            var xOffset = run.remaining / 2
            if !rtl { xOffset = -xOffset }
            while k > run.start {
                k -= 1
                let width = font.advance(buffer.items[k].glyph)
                let repeatCount = buffer.items[k].shaperCategory == Action.stchRepeating.rawValue ? 1 + run.copies : 1
                buffer.positions[k].xAdvance = 0
                for n in 0..<repeatCount {
                    if rtl {
                        xOffset -= width
                        if n > 0 { xOffset += run.overlap }
                    }
                    buffer.positions[k].xOffset = xOffset
                    outItems.append(buffer.items[k])
                    outPositions.append(buffer.positions[k])
                    if !rtl {
                        xOffset += width
                        if n > 0 { xOffset -= run.overlap }
                    }
                }
            }
        }
        while k > 0 {
            k -= 1
            outItems.append(buffer.items[k])
            outPositions.append(buffer.positions[k])
        }
        buffer.items = outItems.reversed()
        buffer.positions = outPositions.reversed()
    }

    // MARK: mark order

    /// Modifier combining marks (hamza above/below, small high letters) reorder before other
    /// marks of the same class (Unicode TR53 "Arabic Mark Rendering").
    static let modifierCombiningMarks: Set<UInt32> = [0x0654, 0x0655, 0x0658, 0x06DC, 0x06E3, 0x06E7, 0x06E8, 0x08CA,
                                                      0x08CB, 0x08CD, 0x08CE, 0x08CF, 0x08D3, 0x08F3]

    func reorderMarks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer, _ range: Range<Int>) {
        var start = range.lowerBound
        let end = range.upperBound
        var i = start
        for cc in [220, 230] {
            while i < end && Int(buffer.items[i].combiningClass) < cc { i += 1 }
            if i == end { break }
            if Int(buffer.items[i].combiningClass) > cc { continue }
            var j = i
            while j < end && Int(buffer.items[j].combiningClass) == cc && Self.modifierCombiningMarks.contains(buffer.items[j].codepoint) {
                j += 1
            }
            if i == j { continue }
            buffer.mergeClusters(start..<j)
            let moved = Array(buffer.items[i..<j])
            buffer.items.removeSubrange(i..<j)
            buffer.items.insert(contentsOf: moved, at: start)
            let newStart = start + j - i
            let newClass: UInt8 = cc == 220 ? 25 : 26
            while start < newStart {
                buffer.items[start].combiningClass = newClass
                start += 1
            }
            i = j
        }
    }
}
