// Hostile strings through the whole Typography path (itemize, bidi, shape, break, lines,
// carets, truncation): random scalars, long combining-mark runs, deep bidi nesting, ZWJ chains
// and Indic/Southeast Asian cluster soup. Each must lay out without trapping, keep the
// layout invariants and stay within a time bound. Deterministic (fixed seeds), small by design.

import Foundation
import Testing
@testable import Typography

@Suite struct MalformedTextTests {
    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Bundled fonts plus the system faces the app falls back to, when present.
    static let fonts: [OpenTypeFont] = {
        var out: [OpenTypeFont] = []
        for name in ["Inter-Regular.ttf", "SignalEmojiLarge.ttf"] { if let f = try? Fonts.load(name) { out.append(f) } }
        for path in ["/System/Library/Fonts/Supplemental/Arial.ttf", "/System/Library/Fonts/Kohinoor.ttc",
                     "/System/Library/Fonts/NotoSansMyanmar.ttc", "/System/Library/Fonts/Supplemental/Khmer Sangam MN.ttf",
                     "/System/Library/Fonts/ThonburiUI.ttc", "/System/Library/Fonts/AppleSDGothicNeo.ttc"] {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)), let f = try? OpenTypeFont(bytes: [UInt8](data), index: 0) {
                out.append(f)
            }
        }
        return out
    }()

    static let fallback = FontFallback { scalars, _, _ in
        fonts.first { f in scalars.allSatisfy { Typesetter.isIgnorable($0) || f.hasGlyph(for: $0) } }
    }

    static func scalar(_ v: UInt32) -> Unicode.Scalar { Unicode.Scalar(v) ?? "?" }

    static func string(_ values: [UInt32]) -> String {
        var s = ""
        s.unicodeScalars.append(contentsOf: values.map(scalar))
        return s
    }

    enum Family: String, CaseIterable, CustomTestStringConvertible {
        case randomScalars, combiningRuns, bidiNesting, zwjChains, clusterSoup, separators
        var testDescription: String { rawValue }
    }

    static func generate(_ family: Family, _ rng: inout SplitMix) -> String {
        func pick(_ pool: [UInt32]) -> UInt32 { pool[Int.random(in: 0..<pool.count, using: &rng)] }
        switch family {
        case .randomScalars:
            // Anywhere in Unicode except surrogates, weighted towards the BMP.
            return string((0..<Int.random(in: 0...160, using: &rng)).map { _ in
                var v = Bool.random(using: &rng) ? UInt32.random(in: 0...0xFFFF, using: &rng) : UInt32.random(in: 0...0x10FFFF, using: &rng)
                if (0xD800...0xDFFF).contains(v) { v = 0x41 }
                return v
            })
        case .combiningRuns:
            let bases: [UInt32] = [0x61, 0x928, 0x1000, 0x1780, 0xE01, 0x627, 0x5D0, 0x20, 0x25CC, 0x1F600]
            let marks: [UInt32] = [0x301, 0x308, 0x93F, 0x94D, 0x903, 0x102D, 0x1039, 0x17D2, 0x17C1, 0xE48, 0xE31, 0x64B, 0x5B4, 0x20DD, 0xFE0F, 0x200D]
            var v: [UInt32] = []
            for _ in 0..<Int.random(in: 1...4, using: &rng) {
                v.append(pick(bases))
                v += (0..<Int.random(in: 0...400, using: &rng)).map { _ in pick(marks) }
            }
            return string(v)
        case .bidiNesting:
            let controls: [UInt32] = [0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069, 0x200E, 0x200F, 0x61C]
            let text: [UInt32] = [0x61, 0x5D0, 0x627, 0x31, 0x661, 0x20, 0x2E, 0x28, 0x29, 0xA]
            return string((0..<Int.random(in: 0...300, using: &rng)).map { _ in
                Int.random(in: 0..<3, using: &rng) == 0 ? pick(text) : pick(controls)
            })
        case .zwjChains:
            let emoji: [UInt32] = [0x1F468, 0x1F469, 0x1F467, 0x1F466, 0x2764, 0x1F3FB, 0x1F3FF, 0xFE0F, 0x1F1F3, 0x1F1F1, 0xE0067, 0xE007F, 0x1F3F4]
            var v: [UInt32] = []
            for _ in 0..<Int.random(in: 1...200, using: &rng) {
                v.append(pick(emoji))
                if Bool.random(using: &rng) { v.append(0x200D) }
            }
            return string(v)
        case .clusterSoup:
            let blocks: [ClosedRange<UInt32>] = [0x900...0x97F, 0x1000...0x109F, 0x1780...0x17FF, 0xE00...0xE7F, 0x1100...0x11FF, 0xAC00...0xAC40, 0x600...0x6FF]
            return string((0..<Int.random(in: 0...200, using: &rng)).map { _ in
                let b = blocks[Int.random(in: 0..<blocks.count, using: &rng)]
                return Bool.random(using: &rng) ? UInt32.random(in: b, using: &rng) : pick([0x200C, 0x200D, 0x25CC, 0x20])
            })
        case .separators:
            let pool: [UInt32] = [0xA, 0xD, 0x2028, 0x2029, 0x85, 0x9, 0x20, 0xA0, 0x200B, 0x2060, 0xAD, 0x61, 0x5D0]
            return string((0..<Int.random(in: 0...120, using: &rng)).map { _ in pick(pool) })
        }
    }

    /// Lays `text` out every way the app does and checks the invariants.
    static func exercise(_ text: String) {
        let n = text.utf16.count
        let spans = [TextSpan(range: 0..<(n / 2), fonts: [fonts[0]], size: 13, tracking: 0.3),
                     TextSpan(range: (n / 2)..<n, fonts: fonts, size: 17, kern: -0.2, baselineOffset: 1)]
        let t = Typesetter(text: text, spans: spans, fallback: fallback)
        #expect(t.width(0..<n).isFinite)
        for limit in [0.0, 1.0, 40.0, 300.0] {
            var start = 0, lines = 0
            while start < n {
                // Counts from `start`, as CTTypesetterSuggestLineBreak.
                let next = start + t.suggestLineBreak(start, width: limit)
                let cluster = start + t.suggestClusterBreak(start, width: limit)
                #expect(next > start && next <= n, "line break \(next) from \(start)")
                #expect(cluster > start && cluster <= n, "cluster break \(cluster) from \(start)")
                guard next > start, next <= n else { return }
                let line = t.line(start..<next)
                #expect(line.range == start..<next)
                #expect(line.width.isFinite && line.ascent.isFinite && line.descent.isFinite)
                for i in stride(from: start, through: next, by: max(1, (next - start) / 16)) {
                    #expect(line.offset(for: i).isFinite)
                }
                for x in [-5.0, 0, line.width / 2, line.width + 5] {
                    #expect(line.range.contains(line.index(at: x)) || line.index(at: x) == next)
                }
                start = next
                lines += 1
            }
            #expect(lines <= n)
        }
        let ellipsis = Typesetter(text: "\u{2026}", spans: [TextSpan(range: 0..<1, fonts: [fonts[0]], size: 13)]).line(0..<1)
        let truncated = t.truncatedLine(0..<n, width: 30, ellipsis: ellipsis)
        #expect(truncated.width.isFinite)
    }

    @Test(arguments: Family.allCases)
    func hostileStringsLayOut(_ family: Family) {
        var rng = SplitMix(state: 0x5EED_0000 + UInt64(Family.allCases.firstIndex(of: family)!))
        let clock = ContinuousClock()
        var slowest = Duration.zero
        for _ in 0..<40 {
            let text = Self.generate(family, &rng)
            let elapsed = clock.measure { Self.exercise(text) }
            slowest = max(slowest, elapsed)
        }
        // Generous for debug builds: a pathological case would take seconds to minutes.
        #expect(slowest < .seconds(2), "slowest \(family.rawValue) case took \(slowest)")
    }

    enum LongInput: String, CaseIterable, CustomTestStringConvertible {
        case marks, indicMarks, isolates, embeddings, zwj, words
        var testDescription: String { rawValue }
        var scalars: [UInt32] {
            switch self {
            case .marks: [0x61] + [UInt32](repeating: 0x301, count: 20_000)
            case .indicMarks: [0x915] + [UInt32](repeating: 0x94D, count: 20_000)
            case .isolates: [UInt32](repeating: 0x2067, count: 5_000) + [0x61] + [UInt32](repeating: 0x2069, count: 5_000)
            case .embeddings: [UInt32](repeating: 0x202B, count: 5_000) + [0x5D0, 0x61]
            case .zwj: (0..<5_000).flatMap { _ in [UInt32(0x1F468), 0x200D] }
            case .words: (0..<4_000).flatMap { _ in [UInt32(0x61), 0x62, 0x20, 0x5D0, 0x5D1, 0x20] }
            }
        }
    }

    /// Long inputs: anything quadratic in a cluster, an isolate depth or a ZWJ chain shows here.
    @Test(arguments: LongInput.allCases)
    func longInputsStayLinear(_ input: LongInput) {
        let text = Self.string(input.scalars)
        let n = text.utf16.count
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            let t = Typesetter(text: text, spans: [TextSpan(range: 0..<n, fonts: Self.fonts, size: 13)], fallback: Self.fallback)
            var start = 0
            while start < n {
                let next = start + max(1, t.suggestLineBreak(start, width: 400))
                _ = t.line(start..<min(next, n))
                start = next
            }
        }
        print("LONGINPUT", input.rawValue, elapsed)
        #expect(elapsed < .seconds(3), "\(input.rawValue): \(elapsed)")
    }
}
