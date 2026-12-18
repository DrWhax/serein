// Fallback mark positioning for fonts without GPOS: marks are placed around their base by
// combining class, using glyph extents.
//
// Ported from HarfBuzz 15.2 (hb-ot-shape-fallback.cc; MIT licence, Copyright © 2011,2012
// Google, Inc.).

extension ShapingBuffer {
    /// Unicode combining classes the fallback positions by.
    enum CombiningClass {
        static let attachedBelowLeft: UInt8 = 200, attachedBelow: UInt8 = 202, attachedAbove: UInt8 = 214,
                   attachedAboveRight: UInt8 = 216, belowLeft: UInt8 = 218, below: UInt8 = 220,
                   belowRight: UInt8 = 222, left: UInt8 = 224, right: UInt8 = 226, aboveLeft: UInt8 = 228,
                   above: UInt8 = 230, aboveRight: UInt8 = 232, doubleBelow: UInt8 = 233, doubleAbove: UInt8 = 234
    }

    /// recategorize_combining_class: script-specific classes become positional ones.
    static func recategorize(_ u: UInt32, _ klass: UInt8) -> UInt8 {
        typealias C = CombiningClass
        if klass >= 200 { return klass }
        var k = klass
        if u & ~0xFF == 0x0E00 {
            if k == 0 {
                switch u {
                case 0x0E31, 0x0E34, 0x0E35, 0x0E36, 0x0E37, 0x0E47, 0x0E4C, 0x0E4D, 0x0E4E: k = C.aboveRight
                case 0x0EB1, 0x0EB4, 0x0EB5, 0x0EB6, 0x0EB7, 0x0EBB, 0x0ECC, 0x0ECD: k = C.above
                case 0x0EBC: k = C.below
                default: break
                }
            } else if u == 0x0E3A {
                k = C.belowRight
            }
        }
        // The classes are HarfBuzz's modified ones (HB_MODIFIED_COMBINING_CLASS_CCCn).
        func m(_ unicodeClass: UInt8) -> UInt8 { GlyphInfo.modifiedClass(unicodeClass) }
        switch k {
        case m(10), m(11), m(12), m(13), m(14), m(15), m(16), m(17), m(18), m(20), m(22): return C.below  // Hebrew
        case m(23): return C.attachedAbove
        case m(24): return C.aboveRight
        case m(25), m(19): return C.aboveLeft
        case m(26): return C.above
        case m(21): return k
        case m(27), m(28), m(30), m(31), m(33), m(34), m(35), m(36): return C.above  // Arabic, Syriac
        case m(29), m(32): return C.below
        case m(103): return C.belowRight  // Thai
        case m(107): return C.aboveRight
        case m(118): return C.below  // Lao
        case m(122): return C.above
        case m(129): return C.below  // Tibetan
        case m(130): return C.above
        case m(132): return C.below
        default: return k
        }
    }

    /// _hb_ot_shape_fallback_mark_position_recategorize_marks.
    mutating func recategorizeMarks() {
        for i in items.indices where items[i].generalCategory == .nonspacingMark {
            items[i].combiningClass = Self.recategorize(items[i].codepoint, items[i].combiningClass)
        }
    }

    /// _hb_ot_shape_fallback_mark_position.
    mutating func fallbackMarkPosition(_ plan: ShapePlan, adjustOffsets: Bool) {
        func separates(_ it: GlyphInfo) -> Bool { !it.isUnicodeMark && !it.isHidden && !it.isDefaultIgnorable }
        var start = 0
        let count = items.count
        if count > 1 {
            for i in 1..<count where separates(items[i]) {
                positionCluster(plan, start, i, adjustOffsets: adjustOffsets)
                start = i
            }
        }
        positionCluster(plan, start, count, adjustOffsets: adjustOffsets)
    }

    private mutating func positionCluster(_ plan: ShapePlan, _ start: Int, _ end: Int, adjustOffsets: Bool) {
        guard end - start >= 2 else { return }
        var i = start
        while i < end {
            if !items[i].isUnicodeMark {
                var j = i + 1
                while j < end {
                    if items[j].isHidden || items[j].isDefaultIgnorable {
                        j += 1
                        continue
                    }
                    if !items[j].isUnicodeMark { break }
                    j += 1
                }
                positionAroundBase(plan, i, j, adjustOffsets: adjustOffsets)
                i = j
            } else {
                i += 1
            }
        }
    }

    private mutating func zeroMarkAdvances(_ range: Range<Int>, adjustOffsets: Bool) {
        for i in range where items[i].generalCategory == .nonspacingMark {
            if adjustOffsets {
                positions[i].xOffset -= positions[i].xAdvance
                positions[i].yOffset -= positions[i].yAdvance
            }
            positions[i].xAdvance = 0
            positions[i].yAdvance = 0
        }
    }

    private mutating func positionAroundBase(_ plan: ShapePlan, _ base: Int, _ end: Int, adjustOffsets: Bool) {
        guard var baseExtents = font.extents(items[base].glyph) else {
            zeroMarkAdvances((base + 1)..<end, adjustOffsets: adjustOffsets)
            return
        }
        baseExtents.yBearing += positions[base].yOffset
        // Horizontal advance for horizontal positioning.
        baseExtents.xBearing = positions[base].xOffset
        baseExtents.width = font.advance(items[base].glyph)

        let ligatureID = items[base].ligatureID
        let components = items[base].ligatureComponentCount
        var xOffset = 0, yOffset = 0
        let forward = direction == .leftToRight
        if forward {
            xOffset = -positions[base].xAdvance
            yOffset = -positions[base].yAdvance
        }
        var componentExtents = baseExtents
        var lastComponent = -1
        var lastClass = 255
        var clusterExtents = baseExtents
        if base + 1 < end {
            for i in (base + 1)..<end {
                guard items[i].combiningClass != 0 else {
                    if forward {
                        xOffset -= positions[i].xAdvance
                        yOffset -= positions[i].yAdvance
                    } else {
                        xOffset += positions[i].xAdvance
                        yOffset += positions[i].yAdvance
                    }
                    continue
                }
                if components > 1 {
                    var component = items[i].ligatureComponent - 1
                    if ligatureID == 0 || ligatureID != items[i].ligatureID || component >= components { component = components - 1 }
                    if lastComponent != component {
                        lastComponent = component
                        lastClass = 255
                        componentExtents = baseExtents
                        if plan.props.direction == .leftToRight {
                            componentExtents.xBearing += component * componentExtents.width / components
                        } else {
                            componentExtents.xBearing += (components - 1 - component) * componentExtents.width / components
                        }
                        componentExtents.width /= components
                    }
                }
                let klass = Int(items[i].combiningClass)
                if lastClass != klass {
                    lastClass = klass
                    clusterExtents = componentExtents
                }
                positionMark(plan, &clusterExtents, i, UInt8(klass))
                positions[i].xAdvance = 0
                positions[i].yAdvance = 0
                positions[i].xOffset += xOffset
                positions[i].yOffset += yOffset
            }
        }
    }

    private mutating func positionMark(_ plan: ShapePlan, _ base: inout GlyphExtents, _ i: Int, _ klass: UInt8) {
        typealias C = CombiningClass
        guard let mark = font.extents(items[i].glyph) else { return }
        let yGap = font.unitsPerEm / 16
        positions[i].xOffset = 0
        positions[i].yOffset = 0

        // X: centred unless the class says otherwise.
        switch klass {
        case C.doubleBelow where direction == .leftToRight, C.doubleAbove where direction == .leftToRight:
            positions[i].xOffset = base.xBearing + base.width - mark.width / 2 - mark.xBearing
        case C.doubleBelow where direction == .rightToLeft, C.doubleAbove where direction == .rightToLeft:
            positions[i].xOffset = base.xBearing - mark.width / 2 - mark.xBearing
        case C.attachedBelowLeft, C.belowLeft, C.aboveLeft:
            positions[i].xOffset = base.xBearing - mark.xBearing
        case C.attachedAboveRight, C.belowRight, C.aboveRight:
            positions[i].xOffset = base.xBearing + base.width - mark.width - mark.xBearing
        default:
            positions[i].xOffset = base.xBearing + (base.width - mark.width) / 2 - mark.xBearing
        }

        // Y.
        switch klass {
        case C.doubleBelow, C.belowLeft, C.below, C.belowRight, C.attachedBelowLeft, C.attachedBelow:
            if klass != C.attachedBelowLeft && klass != C.attachedBelow { base.height -= yGap }
            positions[i].yOffset = base.yBearing + base.height - mark.yBearing
            // Never shift "below" marks up.
            if (yGap > 0) == (positions[i].yOffset > 0) {
                base.height -= positions[i].yOffset
                positions[i].yOffset = 0
            }
            base.height += mark.height
        case C.doubleAbove, C.aboveLeft, C.above, C.aboveRight, C.attachedAbove, C.attachedAboveRight:
            if klass != C.attachedAbove && klass != C.attachedAboveRight {
                base.yBearing += yGap
                base.height -= yGap
            }
            positions[i].yOffset = base.yBearing - mark.yBearing - mark.height
            // Don't shift "above" marks down too much.
            if (yGap > 0) != (positions[i].yOffset > 0) {
                let correction = -(positions[i].yOffset / 2)
                base.yBearing += correction
                base.height -= correction
                positions[i].yOffset += correction
            }
            base.yBearing -= mark.height
            base.height += mark.height
        default:
            break
        }
    }
}
