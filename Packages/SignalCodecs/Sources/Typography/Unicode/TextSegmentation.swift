// Line breaking (UAX #14) and grapheme clusters (UAX #29), Unicode 16 rules.
//
// Both walk the text once; every look-behind is bounded by the run it inspects (spaces,
// numbers, regional indicators), so the work is linear apart from pathological runs.
// Conformance: LineBreakTest.txt and GraphemeBreakTest.txt (TypographyTests/SegmentationTests).

public enum LineBreakOpportunity: Sendable, Equatable {
    case prohibited
    case allowed
    case mandatory
}

public enum LineBreaker {
    /// Break opportunities before each index of `text` (code points), plus one at the end:
    /// `result[i]` is the opportunity between `text[i - 1]` and `text[i]`; `result[0]` is
    /// `.prohibited` (LB2), `result[text.count]` is `.mandatory` (LB3).
    public static func opportunities(_ text: [UInt32]) -> [LineBreakOpportunity] {
        let n = text.count
        var out = [LineBreakOpportunity](repeating: .prohibited, count: n + 1)
        guard n > 0 else { out[0] = .mandatory; return out }
        out[n] = .mandatory

        let props = text.map { CharacterProperties($0) }
        // LB1
        let raw: [LineBreakClass] = text.indices.map { i in
            switch props[i].lineBreak {
            case .ai, .sg, .xx: return .al
            case .cj: return .ns
            case .sa:
                let gc = Unicode.Scalar(text[i])?.properties.generalCategory
                return gc == .nonspacingMark || gc == .spacingMark ? .cm : .al
            default: return props[i].lineBreak
            }
        }

        // LB9 / LB10: items are a base plus the combining marks and ZWJs attached to it.
        var items: [Item] = []
        var itemOf = [Int](repeating: 0, count: n)
        for i in 0..<n {
            let c = raw[i]
            if (c == .cm || c == .zwj), let last = items.last, ![.bk, .cr, .lf, .nl, .sp, .zw].contains(last.cls) {
                itemOf[i] = items.count - 1
                continue
            }
            let cls: LineBreakClass = c == .cm || c == .zwj ? .al : c
            items.append(Item(start: i, cls: cls, cp: text[i], props: props[i]))
            itemOf[i] = items.count - 1
        }

        for i in 1..<n {
            // LB4, LB5
            switch raw[i - 1] {
            case .bk, .lf, .nl: out[i] = .mandatory; continue
            case .cr: out[i] = raw[i] == .lf ? .prohibited : .mandatory; continue
            default: break
            }
            // LB6, LB7
            if [.bk, .cr, .lf, .nl, .sp, .zw].contains(raw[i]) { out[i] = .prohibited; continue }
            // LB8: ZW SP* ÷
            do {
                var j = itemOf[i - 1]
                while j > 0 && items[j].cls == .sp { j -= 1 }
                if items[j].cls == .zw { out[i] = .allowed; continue }
            }
            // LB8a
            if raw[i - 1] == .zwj { out[i] = .prohibited; continue }
            // LB9: inside an item
            if items[itemOf[i]].start != i { out[i] = .prohibited; continue }
            out[i] = pair(items, itemOf[i]) ? .allowed : .prohibited
        }
        return out
    }

    struct Item {
        let start: Int
        let cls: LineBreakClass
        let cp: UInt32
        let props: CharacterProperties

        var eastAsian: Bool { [.f, .w, .h].contains(props.eastAsianWidth) }
        var generalCategory: Unicode.GeneralCategory? { Unicode.Scalar(cp)?.properties.generalCategory }
        var isInitialQuote: Bool { cls == .qu && generalCategory == .initialPunctuation }
        var isFinalQuote: Bool { cls == .qu && generalCategory == .finalPunctuation }
        var isAksaraBase: Bool { cls == .ak || cls == .as || cp == 0x25CC }
    }

    /// LB11–LB31 for the break before item `k` (k ≥ 1): true where a break is allowed.
    static func pair(_ items: [Item], _ k: Int) -> Bool {
        let a = items[k - 1].cls, b = items[k].cls
        let next: LineBreakClass? = k + 1 < items.count ? items[k + 1].cls : nil
        /// The class before item `k`, skipping spaces back from `k - 1`.
        func beforeSpaces() -> (cls: LineBreakClass, index: Int)? {
            var j = k - 1
            while j >= 0 && items[j].cls == .sp { j -= 1 }
            return j >= 0 ? (items[j].cls, j) : nil
        }

        // LB11
        if b == .wj || a == .wj { return false }
        // LB12, LB12a
        if a == .gl { return false }
        if b == .gl && ![.sp, .ba, .hy].contains(a) { return false }
        // LB13
        if [.cl, .cp, .ex, .sy].contains(b) { return false }
        // LB14
        if beforeSpaces()?.cls == .op { return false }
        // LB15a: (sot | BK CR LF NL OP QU GL SP ZW) [Pi & QU] SP* ×
        if let q = beforeSpaces(), items[q.index].isInitialQuote {
            if q.index == 0 || [.bk, .cr, .lf, .nl, .op, .qu, .gl, .sp, .zw].contains(items[q.index - 1].cls) { return false }
        }
        // LB15b: × [Pf & QU] (SP GL WJ CL QU CP EX IS SY BK CR LF NL ZW | eot)
        if items[k].isFinalQuote {
            if let nx = next {
                if [.sp, .gl, .wj, .cl, .qu, .cp, .ex, .is, .sy, .bk, .cr, .lf, .nl, .zw].contains(nx) { return false }
            } else {
                return false
            }
        }
        // LB15c, LB15d
        if a == .sp && b == .is && next == .nu { return true }
        if b == .is { return false }
        // LB16
        if b == .ns, let p = beforeSpaces(), p.cls == .cl || p.cls == .cp { return false }
        // LB17
        if b == .b2 && beforeSpaces()?.cls == .b2 { return false }
        // LB18
        if a == .sp { return true }
        // LB19
        if b == .qu && !items[k].isInitialQuote { return false }
        if a == .qu && !items[k - 1].isFinalQuote { return false }
        // LB19a
        if b == .qu && !items[k - 1].eastAsian { return false }
        if b == .qu && (k + 1 >= items.count || !items[k + 1].eastAsian) { return false }
        if a == .qu && !items[k].eastAsian { return false }
        if a == .qu && (k < 2 || !items[k - 2].eastAsian) { return false }
        // LB20
        if b == .cb || a == .cb { return true }
        // LB20a: (sot | BK CR LF NL SP ZW CB GL) (HY | U+2010) × AL
        if (a == .hy || items[k - 1].cp == 0x2010) && b == .al {
            if k < 2 || [.bk, .cr, .lf, .nl, .sp, .zw, .cb, .gl].contains(items[k - 2].cls) { return false }
        }
        // LB21
        if [.ba, .hy, .ns].contains(b) || a == .bb { return false }
        // LB21a: HL (HY | [BA - EastAsian]) × [^HL]
        if k >= 2 && items[k - 2].cls == .hl && (a == .hy || (a == .ba && !items[k - 1].eastAsian)) && b != .hl { return false }
        // LB21b
        if a == .sy && b == .hl { return false }
        // LB22
        if b == .in { return false }
        // LB23
        if (a == .al || a == .hl) && b == .nu { return false }
        if a == .nu && (b == .al || b == .hl) { return false }
        // LB23a
        if a == .pr && [.id, .eb, .em].contains(b) { return false }
        if [.id, .eb, .em].contains(a) && b == .po { return false }
        // LB24
        if (a == .pr || a == .po) && (b == .al || b == .hl) { return false }
        if (a == .al || a == .hl) && (b == .pr || b == .po) { return false }
        // LB25
        if b == .po || b == .pr || b == .nu {
            var j = k - 1
            if b != .nu && (items[j].cls == .cl || items[j].cls == .cp) { j -= 1 }
            while j >= 0 && (items[j].cls == .sy || items[j].cls == .is) { j -= 1 }
            if j >= 0 && items[j].cls == .nu { return false }
        }
        if a == .po || a == .pr {
            if b == .nu { return false }
            if b == .op && (next == .nu || (next == .is && k + 2 < items.count && items[k + 2].cls == .nu)) { return false }
        }
        if (a == .hy || a == .is) && b == .nu { return false }
        // LB26
        if a == .jl && [.jl, .jv, .h2, .h3].contains(b) { return false }
        if (a == .jv || a == .h2) && (b == .jv || b == .jt) { return false }
        if (a == .jt || a == .h3) && b == .jt { return false }
        // LB27
        if [.jl, .jv, .jt, .h2, .h3].contains(a) && b == .po { return false }
        if a == .pr && [.jl, .jv, .jt, .h2, .h3].contains(b) { return false }
        // LB28
        if (a == .al || a == .hl) && (b == .al || b == .hl) { return false }
        // LB28a
        let bAksara = items[k].isAksaraBase
        if a == .ap && bAksara { return false }
        if items[k - 1].isAksaraBase && (b == .vf || b == .vi) { return false }
        if a == .vi && k >= 2 && items[k - 2].isAksaraBase && (b == .ak || items[k].cp == 0x25CC) { return false }
        if items[k - 1].isAksaraBase && bAksara && next == .vf { return false }
        // LB29
        if a == .is && (b == .al || b == .hl) { return false }
        // LB30
        if [.al, .hl, .nu].contains(a) && b == .op && !items[k].eastAsian { return false }
        if a == .cp && !items[k - 1].eastAsian && [.al, .hl, .nu].contains(b) { return false }
        // LB30a
        if a == .ri && b == .ri {
            var count = 0, j = k - 1
            while j >= 0 && items[j].cls == .ri { count += 1; j -= 1 }
            if count % 2 == 1 { return false }
        }
        // LB30b
        if b == .em {
            if a == .eb { return false }
            let p = items[k - 1]
            if p.props.isExtendedPictographic && p.generalCategory == .unassigned { return false }
        }
        // LB31
        return true
    }
}

public enum GraphemeClusters {
    /// Whether a grapheme cluster boundary falls before each index of `text`, plus the end
    /// (`result[0]` and `result[text.count]` are true).
    public static func boundaries(_ text: [UInt32]) -> [Bool] {
        let n = text.count
        var out = [Bool](repeating: true, count: n + 1)
        guard n > 1 else { return out }
        let p = text.map { CharacterProperties($0) }
        var riCount = 0  // regional indicators in the current run, before i
        // GB9c state: a consonant followed by extend/linker, with at least one linker.
        var conjunctConsonant = false, conjunctLinker = false
        // GB11: whether the text ending at each index matches ExtPict Extend*.
        var pictographic = [Bool](repeating: false, count: n)
        for j in 0..<n {
            pictographic[j] = p[j].isExtendedPictographic || (j > 0 && p[j].graphemeBreak == .extend && pictographic[j - 1])
        }
        for i in 1..<n {
            let a = p[i - 1].graphemeBreak, b = p[i].graphemeBreak

            // Track state through character i - 1.
            if a == .regionalIndicator { riCount += 1 } else { riCount = 0 }
            switch p[i - 1].indicConjunctBreak {
            case .consonant: conjunctConsonant = true; conjunctLinker = false
            case .linker: if conjunctConsonant { conjunctLinker = true }
            case .extend: break
            case .none: conjunctConsonant = false; conjunctLinker = false
            }

            func boundary() -> Bool {
                if a == .cr && b == .lf { return false }                                   // GB3
                if [.control, .cr, .lf].contains(a) || [.control, .cr, .lf].contains(b) { return true }  // GB4, GB5
                if a == .l && [.l, .v, .lv, .lvt].contains(b) { return false }           // GB6
                if (a == .lv || a == .v) && (b == .v || b == .t) { return false }         // GB7
                if (a == .lvt || a == .t) && b == .t { return false }                     // GB8
                if b == .extend || b == .zwj { return false }                              // GB9
                if b == .spacingMark { return false }                                      // GB9a
                if a == .prepend { return false }                                          // GB9b
                if conjunctLinker && p[i].indicConjunctBreak == .consonant { return false } // GB9c
                if a == .zwj && i >= 2 && pictographic[i - 2] && p[i].isExtendedPictographic { return false } // GB11
                if a == .regionalIndicator && b == .regionalIndicator && riCount % 2 == 1 { return false } // GB12, GB13
                return true                                                                // GB999
            }
            out[i] = boundary()
        }
        return out
    }
}
