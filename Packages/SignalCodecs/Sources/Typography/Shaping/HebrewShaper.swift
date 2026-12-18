// Hebrew: a port of HarfBuzz 15.2's hb-ot-shaper-hebrew.cc (MIT,
// https://github.com/harfbuzz/harfbuzz). Fonts without GPOS mark positioning get the
// Alphabetic Presentation Forms (dagesh, shin/sin dot and vowel combinations) when they
// have them; patah/qamats + sheva/hiriq + meteg reorder as fonts expect. GPOS applies only
// when the font's GPOS has the 'hebr' script (as Uniscribe does).

final class HebrewShaper: ComplexShaper {
    let hasGPOSMark: Bool

    init(hasGPOSMark: Bool = false) { self.hasGPOSMark = hasGPOSMark }

    var gposTag: FontTag? { FontTag("hebr") }

    func compiled(_ info: PlanInfo) -> any ComplexShaper { HebrewShaper(hasGPOSMark: info.hasGPOSMark) }

    static let dageshForms: [UInt32] = [
        0xFB30, 0xFB31, 0xFB32, 0xFB33, 0xFB34, 0xFB35, 0xFB36, 0, 0xFB38, 0xFB39, 0xFB3A, 0xFB3B, 0xFB3C, 0,
        0xFB3E, 0, 0xFB40, 0xFB41, 0, 0xFB43, 0xFB44, 0, 0xFB46, 0xFB47, 0xFB48, 0xFB49, 0xFB4A,
    ]

    func compose(_ a: UInt32, _ b: UInt32) -> UInt32? {
        if let c = Normalizer.compose(a, b) { return c }
        guard !hasGPOSMark else { return nil }
        switch b {
        case 0x05B4: return a == 0x05D9 ? 0xFB1D : nil
        case 0x05B7: return a == 0x05F2 ? 0xFB1F : a == 0x05D0 ? 0xFB2E : nil
        case 0x05B8: return a == 0x05D0 ? 0xFB2F : nil
        case 0x05B9: return a == 0x05D5 ? 0xFB4B : nil
        case 0x05BC:
            if (0x05D0...0x05EA).contains(a) {
                let f = Self.dageshForms[Int(a - 0x05D0)]
                return f == 0 ? nil : f
            }
            return a == 0xFB2A ? 0xFB2C : a == 0xFB2B ? 0xFB2D : nil
        case 0x05BF:
            switch a {
            case 0x05D1: return 0xFB4C
            case 0x05DB: return 0xFB4D
            case 0x05E4: return 0xFB4E
            default: return nil
            }
        case 0x05C1: return a == 0x05E9 ? 0xFB2A : a == 0xFB49 ? 0xFB2C : nil
        case 0x05C2: return a == 0x05E9 ? 0xFB2B : a == 0xFB49 ? 0xFB2D : nil
        default: return nil
        }
    }

    func reorderMarks(_ plan: ShapePlan, _ buffer: inout ShapingBuffer, _ range: Range<Int>) {
        guard range.count >= 3 else { return }
        for i in (range.lowerBound + 2)..<range.upperBound {
            let c0 = buffer.items[i - 2].combiningClass, c1 = buffer.items[i - 1].combiningClass, c2 = buffer.items[i].combiningClass
            // patah or qamats, then sheva or hiriq, then meteg or a below mark.
            if (c0 == 20 || c0 == 21) && (c1 == 22 || c1 == 23) && (c2 == 25 || c2 == 220) {
                buffer.mergeClusters((i - 1)..<(i + 1))
                buffer.items.swapAt(i - 1, i)
                break
            }
        }
    }
}
