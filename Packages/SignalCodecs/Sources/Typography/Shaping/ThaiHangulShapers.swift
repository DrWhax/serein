// The Thai/Lao and Hangul shapers.
//
// Ported from HarfBuzz 15.2 (hb-ot-shaper-thai.cc, hb-ot-shaper-hangul.cc; MIT licence,
// Copyright © 2010–2013 Google, Inc.). Thai and Lao split SARA AM into NIKHAHIT + SARA AA
// and move the NIKHAHIT before above-base marks; Thai fonts without Thai GSUB get the legacy
// PUA glyphs. Hangul composes or decomposes syllables to what the font has and tags jamo
// with ljmo/vjmo/tjmo.

final class ThaiShaper: ComplexShaper {
    let foundThaiScript: Bool

    init(foundThaiScript: Bool = true) { self.foundThaiScript = foundThaiScript }
    var zeroWidthMarks: ZeroWidthMarks { .byGDEFLate }
    var fallbackPosition: Bool { false }

    func compiled(_ info: PlanInfo) -> any ComplexShaper { ThaiShaper(foundThaiScript: info.map.foundScript[0]) }

    static func isSaraAm(_ u: UInt32) -> Bool { u & ~0x80 == 0x0E33 }
    static func isAboveBaseMark(_ u: UInt32) -> Bool {
        let x = u & ~0x80
        return (0x0E34...0x0E37).contains(x) || (0x0E47...0x0E4E).contains(x) || x == 0x0E31 || x == 0x0E3B
    }

    func preprocessText(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        var rest = buffer.items
        var out: [GlyphInfo] = []
        out.reserveCapacity(rest.count + 4)
        var idx = 0
        while idx < rest.count {
            let u = rest[idx].codepoint
            guard Self.isSaraAm(u), out.count + 2 <= buffer.maxLength else {
                out.append(rest[idx])
                idx += 1
                continue
            }
            // Decompose to NIKHAHIT, SARA AA; the NIKHAHIT counts as a ccc=0 mark.
            var nikhahit = rest[idx]
            nikhahit.codepoint = u - 0x0E33 + 0x0E4D
            nikhahit.continuation = true
            nikhahit.generalCategory = .nonspacingMark
            var aa = rest[idx]
            aa.codepoint = u - 1
            out.append(nikhahit)
            out.append(aa)
            idx += 1
            let end = out.count
            var start = end - 2
            while start > 0 && Self.isAboveBaseMark(out[start - 1].codepoint) { start -= 1 }
            if start + 2 < end {
                // Move the NIKHAHIT to the start of the above-base marks.
                ShapingBuffer.mergeOutClusters(&out, start..<end, rest: &rest, from: idx)
                let t = out.remove(at: end - 2)
                out.insert(t, at: start)
            }
            if start > 0 { ShapingBuffer.mergeOutClusters(&out, (start - 1)..<end, rest: &rest, from: idx) }
        }
        buffer.items = out
        if plan.props.script == .thai && !foundThaiScript { Self.puaShaping(&buffer) }
    }

    // MARK: PUA fallback

    enum ConsonantType: Int { case nc = 0, ac, rc, dc, notConsonant }
    enum MarkType: Int { case av = 0, bv, t }
    enum Action { case nop, sd, sl, sdl, rd }

    static func consonantType(_ u: UInt32) -> ConsonantType {
        if u == 0x0E1B || u == 0x0E1D || u == 0x0E1F { return .ac }
        if u == 0x0E0D || u == 0x0E10 { return .rc }
        if u == 0x0E0E || u == 0x0E0F { return .dc }
        if (0x0E01...0x0E2E).contains(u) { return .nc }
        return .notConsonant
    }

    static func markType(_ u: UInt32) -> MarkType? {
        if u == 0x0E31 || (0x0E34...0x0E37).contains(u) || u == 0x0E47 || (0x0E4D...0x0E4E).contains(u) { return .av }
        if (0x0E38...0x0E3A).contains(u) { return .bv }
        if (0x0E48...0x0E4C).contains(u) { return .t }
        return nil
    }

    static let aboveStart = [0, 1, 0, 0, 3]
    static let aboveMachine: [[(Action, Int)]] = [
        [(.nop, 3), (.nop, 0), (.sd, 3)],
        [(.sl, 2), (.nop, 1), (.sdl, 2)],
        [(.nop, 3), (.nop, 2), (.sl, 3)],
        [(.nop, 3), (.nop, 3), (.nop, 3)],
    ]
    static let belowStart = [0, 0, 1, 2, 2]
    static let belowMachine: [[(Action, Int)]] = [
        [(.nop, 0), (.nop, 2), (.nop, 0)],
        [(.nop, 1), (.rd, 2), (.nop, 1)],
        [(.nop, 2), (.sd, 2), (.nop, 2)],
    ]

    /// (character, Windows PUA, Mac PUA) per action.
    static let puaMappings: [Action: [(UInt32, UInt32, UInt32)]] = [
        .sd: [(0x0E48, 0xF70A, 0xF88B), (0x0E49, 0xF70B, 0xF88E), (0x0E4A, 0xF70C, 0xF891), (0x0E4B, 0xF70D, 0xF894),
              (0x0E4C, 0xF70E, 0xF897), (0x0E38, 0xF718, 0xF89B), (0x0E39, 0xF719, 0xF89C), (0x0E3A, 0xF71A, 0xF89D)],
        .sdl: [(0x0E48, 0xF705, 0xF88C), (0x0E49, 0xF706, 0xF88F), (0x0E4A, 0xF707, 0xF892), (0x0E4B, 0xF708, 0xF895),
               (0x0E4C, 0xF709, 0xF898)],
        .sl: [(0x0E48, 0xF713, 0xF88A), (0x0E49, 0xF714, 0xF88D), (0x0E4A, 0xF715, 0xF890), (0x0E4B, 0xF716, 0xF893),
              (0x0E4C, 0xF717, 0xF896), (0x0E31, 0xF710, 0xF884), (0x0E34, 0xF701, 0xF885), (0x0E35, 0xF702, 0xF886),
              (0x0E36, 0xF703, 0xF887), (0x0E37, 0xF704, 0xF888), (0x0E47, 0xF712, 0xF889), (0x0E4D, 0xF711, 0xF899)],
        .rd: [(0x0E0D, 0xF70F, 0xF89A), (0x0E10, 0xF700, 0xF89E)],
    ]

    static func puaShape(_ u: UInt32, _ action: Action, _ buffer: ShapingBuffer) -> UInt32 {
        guard action != .nop, let list = puaMappings[action], let m = list.first(where: { $0.0 == u }) else { return u }
        if buffer.nominalGlyph(m.1) != nil { return m.1 }
        if buffer.nominalGlyph(m.2) != nil { return m.2 }
        return u
    }

    static func puaShaping(_ buffer: inout ShapingBuffer) {
        var above = aboveStart[ConsonantType.notConsonant.rawValue]
        var below = belowStart[ConsonantType.notConsonant.rawValue]
        var base = 0
        for i in buffer.items.indices {
            guard let mt = markType(buffer.items[i].codepoint) else {
                let ct = consonantType(buffer.items[i].codepoint)
                above = aboveStart[ct.rawValue]
                below = belowStart[ct.rawValue]
                base = i
                continue
            }
            let a = aboveMachine[above][mt.rawValue], b = belowMachine[below][mt.rawValue]
            above = a.1
            below = b.1
            let action = a.0 != .nop ? a.0 : b.0
            if action == .rd {
                buffer.items[base].codepoint = puaShape(buffer.items[base].codepoint, action, buffer)
            } else {
                buffer.items[i].codepoint = puaShape(buffer.items[i].codepoint, action, buffer)
            }
        }
    }
}

final class HangulShaper: ComplexShaper {
    static let features = ["", "ljmo", "vjmo", "tjmo"]
    let masks: [UInt32]
    let caltMask: UInt32

    init(masks: [UInt32] = [0, 0, 0, 0], caltMask: UInt32 = 0) {
        self.masks = masks
        self.caltMask = caltMask
    }

    var normalizationMode: NormalizationMode { .none }
    var zeroWidthMarks: ZeroWidthMarks { .none }
    var fallbackPosition: Bool { true }

    func collectFeatures(_ map: inout MapBuilder, _ props: PlanProperties) {
        for tag in Self.features.dropFirst() { map.addFeature(tag) }
    }

    func overrideFeatures(_ map: inout MapBuilder, _ props: PlanProperties) {
        // Uniscribe does not apply 'calt' for Hangul; keep it off the jamo (setupMasks).
        map.addFeature("calt")
    }

    func compiled(_ info: PlanInfo) -> any ComplexShaper {
        HangulShaper(masks: Self.features.enumerated().map { $0.offset > 0 ? info.map.oneMask($0.element) : 0 }, caltMask: info.map.oneMask("calt"))
    }

    static let lBase: UInt32 = 0x1100, vBase: UInt32 = 0x1161, tBase: UInt32 = 0x11A7, sBase: UInt32 = 0xAC00
    static let lCount: UInt32 = 19, vCount: UInt32 = 21, tCount: UInt32 = 28
    static let nCount = vCount * tCount, sCount = lCount * nCount

    static func isCombiningL(_ u: UInt32) -> Bool { (lBase..<(lBase + lCount)).contains(u) }
    static func isCombiningV(_ u: UInt32) -> Bool { (vBase..<(vBase + vCount)).contains(u) }
    static func isCombiningT(_ u: UInt32) -> Bool { ((tBase + 1)..<(tBase + tCount)).contains(u) }
    static func isCombinedS(_ u: UInt32) -> Bool { (sBase..<(sBase + sCount)).contains(u) }
    static func isL(_ u: UInt32) -> Bool { (0x1100...0x115F).contains(u) || (0xA960...0xA97C).contains(u) }
    static func isV(_ u: UInt32) -> Bool { (0x1160...0x11A7).contains(u) || (0xD7B0...0xD7C6).contains(u) }
    static func isT(_ u: UInt32) -> Bool { (0x11A8...0x11FF).contains(u) || (0xD7CB...0xD7FB).contains(u) }
    static func isTone(_ u: UInt32) -> Bool { u == 0x302E || u == 0x302F }

    func preprocessText(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        let font = plan.font
        func has(_ u: UInt32) -> Bool { Unicode.Scalar(u).map { font.hasGlyph(for: $0) } ?? false }
        func isZeroWidth(_ u: UInt32) -> Bool {
            guard let s = Unicode.Scalar(u) else { return false }
            let g = font.glyph(for: s)
            return g != 0 && font.advance(g) == 0
        }
        var input = buffer.items
        let count = input.count
        var out: [GlyphInfo] = []
        out.reserveCapacity(count)
        var idx = 0
        var start = 0, end = 0

        func next() {
            out.append(input[idx])
            idx += 1
        }
        /// hb_buffer_t::replace_glyphs: the input clusters merge; every output copies the
        /// first input glyph.
        func replace(_ numIn: Int, _ codepoints: [UInt32]) {
            var cluster = input[idx].cluster
            for k in idx..<(idx + numIn) { cluster = min(cluster, input[k].cluster) }
            let orig = input[idx]
            for u in codepoints {
                var it = orig
                it.codepoint = u
                it.cluster = cluster
                out.append(it)
            }
            idx += numIn
        }

        while idx < count && out.count < buffer.maxLength {
            let u = input[idx].codepoint
            if Self.isTone(u) {
                if start < end && end == out.count {
                    // A tone mark after a valid syllable moves in front of it, unless zero-width.
                    next()
                    if !isZeroWidth(u) {
                        ShapingBuffer.mergeOutClusters(&out, start..<(end + 1), rest: &input, from: idx)
                        let tone = out.remove(at: end)
                        out.insert(tone, at: start)
                    }
                } else if has(0x25CC) {
                    let chars: [UInt32] = isZeroWidth(u) ? [0x25CC, u] : [u, 0x25CC]
                    replace(1, chars)
                    let dc = out.count - (chars[0] == 0x25CC ? 2 : 1)
                    out[dc].setUnicodeProperties()
                } else {
                    next()
                }
                start = out.count
                end = out.count
                continue
            }
            start = out.count
            if Self.isL(u) && idx + 1 < count {
                let l = u, v = input[idx + 1].codepoint
                if Self.isV(v) {
                    var t: UInt32 = 0
                    var tIndex: UInt32 = 0
                    if idx + 2 < count {
                        t = input[idx + 2].codepoint
                        if Self.isT(t) { tIndex = t &- Self.tBase } else { t = 0 }
                    }
                    if Self.isCombiningL(l) && Self.isCombiningV(v) && (t == 0 || Self.isCombiningT(t)) {
                        let s = Self.sBase + (l - Self.lBase) * Self.nCount + (v - Self.vBase) * Self.tCount + tIndex
                        if has(s) {
                            replace(t != 0 ? 3 : 2, [s])
                            end = start + 1
                            continue
                        }
                    }
                    // Old Hangul, or no precomposed glyph: shape the jamo with features.
                    input[idx].shaperCategory = 1
                    next()
                    input[idx].shaperCategory = 2
                    next()
                    if t != 0 {
                        input[idx].shaperCategory = 3
                        next()
                        end = start + 3
                    } else {
                        end = start + 2
                    }
                    ShapingBuffer.mergeOutClusters(&out, start..<end, rest: &input, from: idx)
                    continue
                }
            } else if Self.isCombinedS(u) {
                let s = u
                let hasGlyph = has(s)
                let lIndex = (s - Self.sBase) / Self.nCount
                let nIndex = (s - Self.sBase) % Self.nCount
                let vIndex = nIndex / Self.tCount
                let tIndex = nIndex % Self.tCount
                if tIndex == 0 && idx + 1 < count && Self.isCombiningT(input[idx + 1].codepoint) {
                    // <LV,T>: try to combine.
                    let newS = s + (input[idx + 1].codepoint - Self.tBase)
                    if has(newS) {
                        replace(2, [newS])
                        end = start + 1
                        continue
                    }
                }
                if !hasGlyph || (tIndex == 0 && idx + 1 < count && Self.isT(input[idx + 1].codepoint)) {
                    let decomposed = [Self.lBase + lIndex, Self.vBase + vIndex, Self.tBase + tIndex]
                    if has(decomposed[0]) && has(decomposed[1]) && (tIndex == 0 || has(decomposed[2])) {
                        var sLength = tIndex != 0 ? 3 : 2
                        replace(1, Array(decomposed[0..<sLength]))
                        if hasGlyph && tIndex == 0 {
                            next()
                            sLength += 1
                        }
                        end = start + sLength
                        var i = start
                        out[i].shaperCategory = 1
                        i += 1
                        out[i].shaperCategory = 2
                        i += 1
                        if i < end { out[i].shaperCategory = 3 }
                        ShapingBuffer.mergeOutClusters(&out, start..<end, rest: &input, from: idx)
                        continue
                    }
                }
                if hasGlyph { end = start + 1 }
            } else if u == 0x25CC {
                end = start + 1
            }
            next()
        }
        while idx < count { next() }
        buffer.items = out
    }

    func setupMasks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer) {
        for i in buffer.items.indices {
            let f = Int(buffer.items[i].shaperCategory)
            if f < masks.count { buffer.items[i].mask |= masks[f] }
            let u = buffer.items[i].codepoint
            if Self.isL(u) || Self.isV(u) || Self.isT(u) { buffer.items[i].mask &= ~caltMask }
        }
    }
}
