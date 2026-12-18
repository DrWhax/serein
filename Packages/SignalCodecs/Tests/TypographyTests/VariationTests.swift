// gvar against fontTools' instancer (Tools/gen-gvar-fixtures.py): SignalSymbolsVariable's glyph
// points and advances at five weights. HVAR and MVAR against hb-shape (exact, for this macOS's
// SF Pro) and CoreText (any variable system font, to a unit).

#if canImport(CoreText)
import CoreText
#endif
import CodecCore
import Foundation
import Testing
@testable import Typography

@Suite struct VariationTests {
    struct Fixture: Decodable {
        struct Case: Decodable {
            let wght: Double
            let glyph: UInt16
            let advance: Int
            let points: [[Double]]
        }
        let cases: [Case]
    }

    @Test func symbolsInstancesMatchFontTools() throws {
        let url = try #require(Bundle.module.url(forResource: "gvar-symbols", withExtension: "json", subdirectory: "Resources"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let font = try Fonts.load("SignalSymbolsVariable.ttf")
        #expect(font.axes.map(\.tag) == [FontTag("wght")])
        var failures = 0
        for c in fixture.cases {
            let instance = font.instance([FontTag("wght"): c.wght])
            if instance.advance(c.glyph) != c.advance {
                failures += 1
                Issue.record("wght \(c.wght) glyph \(c.glyph): advance \(instance.advance(c.glyph)) vs \(c.advance)")
            }
            let points = try instance.outline(c.glyph).contours.flatMap { $0 }
            guard points.count == c.points.count else {
                Issue.record("wght \(c.wght) glyph \(c.glyph): \(points.count) points vs \(c.points.count)")
                continue
            }
            // fontTools rounds instanced coordinates to integers.
            for (p, q) in zip(points, c.points) where abs(p.x - q[0]) > 0.5001 || abs(p.y - q[1]) > 0.5001 {
                failures += 1
                Issue.record("wght \(c.wght) glyph \(c.glyph): (\(p.x), \(p.y)) vs \(q)")
                break
            }
        }
        #expect(failures == 0)
    }

    /// hb-shape 15.2.0 --shapers=fallback (no GPOS: advances only) on "Hamburgefonstiv 0123 WAVE".
    static let sfAdvances: [(variations: [String: Double], glyphs: [(UInt16, Int)])] = [
        (["wght": 700], [(112, 1494), (588, 1121), (795, 1768), (651, 1222), (907, 1180), (860, 745), (711, 1215), (676, 1137),
                         (708, 729), (816, 1173), (802, 1180), (878, 1054), (895, 728), (739, 493), (939, 1082), (3, 405),
                         (1308, 1343), (1310, 983), (1312, 1235), (1313, 1290), (304, 1977), (19, 1418), (301, 1389), (72, 1174)]),
        (["wght": 250, "opsz": 28], [(112, 1377), (588, 1011), (795, 1616), (651, 1112), (907, 1058), (860, 612), (711, 1102),
                                     (676, 1038), (708, 572), (816, 1069), (802, 1058), (878, 921), (895, 575), (739, 372),
                                     (939, 937), (3, 418), (1308, 1217), (1310, 854), (1312, 1150), (1313, 1177), (304, 1845),
                                     (19, 1262), (301, 1256), (72, 1098)]),
        ([:], [(112, 1432), (588, 1028), (795, 1645)]),
    ]

    /// New York: hb-shape as above, on "ABab".
    static let newYorkAdvances: [(variations: [String: Double], glyphs: [(UInt16, Int)])] = [
        (["wght": 900], [(4, 1449), (34, 1524), (783, 1208), (816, 1302)]),
        (["opsz": 12], [(4, 1443), (34, 1379), (783, 1105), (816, 1220)]),
    ]

    /// The values are this macOS's fonts, so each is checked only at the file size it was taken from.
    static let harfBuzzCases = [("/System/Library/Fonts/SFNS.ttf", 7_872_432, sfAdvances),
                                ("/System/Library/Fonts/NewYork.ttf", 721_580, newYorkAdvances)]

    @Test func hvarMatchesHarfBuzz() throws {
        for (path, size, cases) in Self.harfBuzzCases {
            guard let data = FileManager.default.contents(atPath: path), data.count == size else { continue }
            let font = try OpenTypeFont(bytes: [UInt8](data))
            #expect(font.variations?.hvar != nil)
            for (variations, glyphs) in cases {
                let instance = font.instance(Dictionary(uniqueKeysWithValues: variations.map { (FontTag($0.key), $0.value) }))
                for (g, advance) in glyphs {
                    #expect(instance.advance(g) == advance, "\(path) \(variations) glyph \(g)")
                }
            }
        }
    }

    #if canImport(CoreText)
    /// Not New York or SF Compact: their `trak` tables still track at the em size, which CoreText applies.
    static let hvarFonts = ["/System/Library/Fonts/SFNS.ttf", "/System/Library/Fonts/SFArabic.ttf", "/System/Library/Fonts/SFNSMono.ttf",
                            "/System/Library/Fonts/SFHebrew.ttf"]

    /// Advances (HVAR) and line metrics (MVAR) at several instances, against CoreText at the
    /// em size: CoreText keeps fractional deltas, so to a unit.
    @Test(arguments: hvarFonts)
    func hvarAndMVARMatchCoreText(_ path: String) throws {
        guard FileManager.default.fileExists(atPath: path) else { return }
        let url = URL(fileURLWithPath: path)
        let font = try OpenTypeFont(bytes: [UInt8](try Data(contentsOf: url)))
        #expect(font.variations?.hvar != nil)
        let descriptor = (CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as! [CTFontDescriptor])[0]
        let em = CGFloat(font.unitsPerEm)
        for (tag, value) in [("wght", 100.0), ("wght", 700), ("wght", 900), ("wdth", 75), ("opsz", 60)] {
            guard let axis = font.axes.first(where: { $0.tag == FontTag(tag) }) else { continue }
            let v = min(max(value, axis.min), axis.max)
            let instance = font.instance([FontTag(tag): v])
            // Every axis explicitly: CoreText would otherwise pick opsz from the point size.
            var variation: [NSNumber: Double] = [:]
            for a in font.axes { variation[NSNumber(value: a.tag.value)] = a.tag == FontTag(tag) ? v : a.defaultValue }
            let attributes: [CFString: Any] = [kCTFontVariationAttribute: variation]
            let varied = CTFontDescriptorCreateCopyWithAttributes(descriptor, attributes as CFDictionary)
            let ct = CTFontCreateWithFontDescriptor(varied, em, nil)
            // Advances through a CTLine with kerning and ligatures off (glyph-array APIs need pointers).
            let text = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz.,;:!?()[]-/@#%&*+=<>"
            let string = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): ct,
                NSAttributedString.Key(kCTKernAttributeName as String): 0,
                NSAttributedString.Key(kCTLigatureAttributeName as String): 0,
            ])
            let line = CTLineCreateWithAttributedString(string)
            var bad = 0
            for (i, scalar) in text.unicodeScalars.enumerated() {
                let g = instance.glyph(for: scalar)
                guard g != 0 else { continue }
                let width = Double(CTLineGetOffsetForStringIndex(line, i + 1, nil) - CTLineGetOffsetForStringIndex(line, i, nil))
                if abs(Double(instance.advance(g)) - width) > 1 {
                    bad += 1
                    if bad <= 5 { Issue.record("\(path) \(tag)=\(v) \(scalar) (glyph \(g)): \(instance.advance(g)) vs CoreText \(width)") }
                }
            }
            #expect(bad == 0, "\(path) \(tag)=\(v)")
            #expect(abs(Double(instance.ascender) - Double(CTFontGetAscent(ct))) <= 1, "\(path) \(tag)=\(v) ascent")
            #expect(abs(Double(-instance.descender) - Double(CTFontGetDescent(ct))) <= 1, "\(path) \(tag)=\(v) descent")
            if let x = instance.os2?.xHeight, x > 0 {
                #expect(abs(Double(x) - Double(CTFontGetXHeight(ct))) <= 1, "\(path) \(tag)=\(v) x-height \(x) vs \(CTFontGetXHeight(ct))")
            }
        }
    }
    #endif

    /// FeatureVariations conditions are a DAG: 60 'and' nodes, each naming the next 255 times,
    /// parse into 61 nodes and evaluate once each, not 255^60 times.
    @Test func sharedConditionsAreParsedOnce() throws {
        func u16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
        func u32(_ v: Int) -> [UInt8] { u16(v >> 16) + u16(v & 0xFFFF) }
        let depth = 60, node = 3 + 3 * 255
        var fv = u16(1) + u16(0) + u32(1) + u32(16) + u32(0)   // one record, its ConditionSet at 16
        fv += u16(1) + u32(6)                                    // one condition, 6 past the set
        for _ in 0..<depth {
            fv += u16(3) + [255]
            for _ in 0..<255 { fv += [UInt8(node >> 16), UInt8(node >> 8 & 0xFF), UInt8(node & 0xFF)] }
        }
        fv += u16(1) + u16(0) + u16(0xC000) + u16(0x4000)      // axis 0 in [-1, 1]
        let gsub = u16(1) + u16(1) + u16(0) + u16(0) + u16(0) + u32(14) + fv
        let table = try LayoutTable(FontData(ByteSlice(gsub)), kind: .substitution)
        #expect(table.conditions.nodes.count == depth + 1)
        #expect(table.variationState(at: [0.5])?.record == 0)
        #expect(table.variationState(at: [1])?.record == 0)
    }
}
