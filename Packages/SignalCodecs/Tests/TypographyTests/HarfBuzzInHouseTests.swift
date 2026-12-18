// HarfBuzz's own in-house shaping tests (Tools/gen-hb-inhouse-fixtures.py) against the
// pure-Swift shaper. The fonts are HarfBuzz's test fonts in .cache (not committed): without
// the cache the test does nothing. Cases using options the shaper does not take (variations,
// cluster levels, text context, font scaling) are skipped; files in `required` must match
// exactly, the rest are reported.

import Foundation
import Testing
@testable import Typography

struct InHouseFixtures: Decodable {
    struct Case: Decodable {
        let file: String
        let font: String
        let options: [String: OptionValue]
        let unicodes: String
        let glyphs: [[Int]]
    }

    enum OptionValue: Decodable {
        case flag(Bool), value(String)
        init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let b = try? c.decode(Bool.self) { self = .flag(b) } else { self = .value(try c.decode(String.self)) }
        }
        var string: String? { if case .value(let s) = self { s } else { nil } }
    }

    let cases: [Case]

    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func load() -> [Case]? {
        let url = root.appendingPathComponent(".cache/hb-inhouse.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(InHouseFixtures.self, from: data).cases
    }
}

@Suite struct HarfBuzzInHouseTests {
    /// Test files every supported case of which must match HarfBuzz.
    static let required: Set<String> = [
        "aat-kern-cross-stream.tests",
        "aat-kerx.tests",
        "aat-morx.tests",
        "aat-trak.tests",
        "anchor-variations.tests",
        "arabic-fallback-shaping.tests",
        "arabic-feature-order.tests",
        "arabic-like-joining.tests",
        "arabic-mark-order.tests",
        "arabic-normalization.tests",
        "arabic-phags-pa.tests",
        "arabic-stch.tests",
        "automatic-fractions.tests",
        "cluster.tests",
        "color-fonts.tests",
        "context-matching.tests",
        "cursive-positioning.tests",
        "default-ignorables.tests",
        "digits.tests",
        "emoji.tests",
        "fallback-positioning.tests",
        "glyph-props-no-gdef.tests",
        "hangul-calt.tests",
        "hangul-jamo.tests",
        "hebrew-diacritics.tests",
        "hyphens.tests",
        "indic-consonant-with-stacker.tests",
        "indic-decompose.tests",
        "indic-feature-order.tests",
        "indic-init.tests",
        "indic-joiner-candrabindu.tests",
        "indic-joiners.tests",
        "indic-malayalam-dot-reph.tests",
        "indic-misc.tests",
        "indic-old-spec.tests",
        "indic-pref-blocking.tests",
        "indic-script-extensions.tests",
        "indic-special-cases.tests",
        "indic-syllable.tests",
        "indic-vowel-letter-spoofing.tests",
        "indic-zero-context.tests",
        "item-context.tests",
        "kern-format1.tests",
        "kern-format2.tests",
        "language-tags.tests",
        "khmer-mark-order.tests",
        "khmer-misc.tests",
        "ligature-id.tests",
        "mark-attachment.tests",
        "mark-filtering-sets.tests",
        "mongolian-variation-selector.tests",
        "myanmar-misc.tests",
        "myanmar-syllable.tests",
        "nested-mark-filtering-sets.tests",
        "none-directional.tests",
        "per-script-kern-fallback.tests",
        "positioning-features.tests",
        "rand.tests",
        "reverse-sub.tests",
        "rotation.tests",
        "sara-am.tests",
        "simple.tests",
        "sinhala.tests",
        "spaces.tests",
        "tibetan-contractions-1.tests",
        "tibetan-contractions-2.tests",
        "tibetan-vowels.tests",
        "tt-kern-gpos.tests",
        "uniscribe.tests",
        "unsafe-to-concat.tests",
        "use-indic3.tests",
        "use-javanese.tests",
        "use-marchen.tests",
        "use-spaces.tests",
        "use-syllable.tests",
        "use-vowel-letter-spoofing.tests",
        "use.tests",
        "variation-selectors.tests",
        "vowel-constraint-joiners.tests",
        "zero-width-marks.tests",
    ]

    /// Fonts whose cases deliberately differ. kerx-attachment-overflow doubles a glyph to
    /// 32768 copies, past this shaper's smaller buffer cap (ShapingBuffer.maxLength), so the
    /// attachment it tests never overflows here.
    static let exempt: Set<String> = ["kerx-attachment-overflow.ttf"]

    static let supportedOptions: Set<String> = ["direction", "script", "features", "bot", "eot", "unicodes-before", "unicodes-after",
                                                "variations", "cluster-level", "language", "font-ptem"]

    /// --variations=TAG=value,…: user coordinates for the font's instance.
    static func variations(_ c: InHouseFixtures.Case) -> [FontTag: Double]? {
        guard let spec = c.options["variations"]?.string else { return [:] }
        var out: [FontTag: Double] = [:]
        for item in spec.split(separator: ",") {
            let parts = item.split(separator: "=")
            guard parts.count == 2, let v = Double(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }
            out[FontTag(parts[0].trimmingCharacters(in: .whitespaces))] = v
        }
        return out
    }

    static func request(_ c: InHouseFixtures.Case) -> ShapingRequest? {
        guard Set(c.options.keys).isSubset(of: supportedOptions) else { return nil }
        // Only the default cluster level (0, monotone graphemes) is implemented.
        if let level = c.options["cluster-level"], level.string != "0" { return nil }
        func parse(_ list: String) -> [Unicode.Scalar]? {
            var out: [Unicode.Scalar] = []
            for item in list.split(separator: ",") {
                guard let v = UInt32(item.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "U+", with: ""), radix: 16),
                      let s = Unicode.Scalar(v) else { return nil }
                out.append(s)
            }
            return out
        }
        guard let scalars = parse(c.unicodes) else { return nil }
        var features: [FontTag: Int] = [:]
        if let spec = c.options["features"]?.string {
            for item in spec.split(separator: ",") {
                var f = item.trimmingCharacters(in: .whitespaces)
                if f.contains("[") { return nil }
                var value = 1
                if f.hasPrefix("-") { value = 0; f.removeFirst() } else if f.hasPrefix("+") { f.removeFirst() }
                if let eq = f.firstIndex(of: "=") {
                    let v = f[f.index(after: eq)...]
                    value = v == "true" ? 1 : v == "false" ? 0 : Int(v) ?? 1
                    f = String(f[..<eq])
                }
                guard f.utf8.count <= 4 else { return nil }
                features[FontTag(f.padding(toLength: 4, withPad: " ", startingAt: 0))] = value
            }
        }
        // hb_buffer_guess_segment_properties.
        var script = Script.zzzz
        if let code = c.options["script"]?.string {
            guard let s = Script.allCases.first(where: { "\($0)" == code.lowercased() }) else { return nil }
            script = s
        } else {
            for s in scalars {
                let sc = CharacterProperties(s.value).script
                if sc != .zyyy && sc != .zinh && sc != .zzzz { script = sc; break }
            }
        }
        var direction: TextDirection = script.isRightToLeft ? .rightToLeft : .leftToRight
        if let d = c.options["direction"]?.string?.lowercased() {
            if d.hasPrefix("r") { direction = .rightToLeft } else if d.hasPrefix("l") { direction = .leftToRight } else { return nil }
        }
        var r = ShapingRequest(scalars: scalars, clusters: Array(scalars.indices), script: script, direction: direction, features: features)
        if c.options["bot"] != nil { r.beginningOfText = true }
        if let language = c.options["language"]?.string { r.language = Language(language) }
        if let ptem = c.options["font-ptem"]?.string {
            guard let p = Double(ptem) else { return nil }
            r.pointSize = p
        }
        // hb-shape's context: before is stored nearest first.
        if let before = c.options["unicodes-before"]?.string {
            guard let b = parse(before) else { return nil }
            r.preContext = b.reversed()
        }
        if let after = c.options["unicodes-after"]?.string {
            guard let a = parse(after) else { return nil }
            r.postContext = a
        }
        return r
    }

    @Test func matchesHarfBuzz() throws {
        guard let cases = InHouseFixtures.load() else { return }
        var fonts: [String: OpenTypeFont?] = [:]
        var stats: [String: (pass: Int, fail: Int, skip: Int)] = [:]
        var failures: [String: [String]] = [:]
        for c in cases {
            var s = stats[c.file] ?? (0, 0, 0)
            defer { stats[c.file] = s }
            guard let request = Self.request(c), !Self.exempt.contains(where: c.font.hasSuffix) else { s.skip += 1; continue }
            if fonts[c.font] == nil {
                let bytes = (try? Data(contentsOf: InHouseFixtures.root.appendingPathComponent(c.font))).map { [UInt8]($0) }
                fonts[c.font] = bytes.flatMap { try? OpenTypeFont(bytes: $0) }
            }
            guard let base = fonts[c.font] ?? nil, let variations = Self.variations(c) else { s.skip += 1; continue }
            let font = variations.isEmpty ? base : base.instance(variations)
            let actual = Shaper.shape(font, request).map { [Int($0.glyph), $0.cluster, $0.xAdvance, $0.yAdvance, $0.xOffset, $0.yOffset] }
            if actual == c.glyphs {
                s.pass += 1
            } else {
                s.fail += 1
                if failures[c.file, default: []].count < 3 {
                    failures[c.file, default: []].append("\(c.unicodes) \(c.options)\n  expected \(c.glyphs)\n  got      \(actual)")
                }
            }
        }
        var report = ["file pass fail skip"]
        for (file, s) in stats.sorted(by: { $0.key < $1.key }) {
            report.append("\(file) \(s.pass) \(s.fail) \(s.skip)")
            if Self.required.contains(file) && s.fail > 0 {
                let lines: [String] = failures[file] ?? []
                Issue.record("\(file): \(s.fail) failing\n\(lines.joined(separator: "\n"))")
            }
        }
        let total = stats.values.reduce((0, 0, 0)) { ($0.0 + $1.pass, $0.1 + $1.fail, $0.2 + $1.skip) }
        report.append("total \(total.0) \(total.1) \(total.2)")
        let out = InHouseFixtures.root.appendingPathComponent(".cache/hb-inhouse-report.txt")
        let detail: [String] = failures.sorted(by: { $0.key < $1.key }).map { (file, lines) in "== " + file + "\n" + lines.joined(separator: "\n") }
        try? (report + detail).joined(separator: "\n").write(to: out, atomically: true, encoding: .utf8)
    }
}
