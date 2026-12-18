// Complex-script shaping on macOS system fonts against HarfBuzz
// (Tools/gen-system-shaping-fixtures.py). Fonts the machine lacks are skipped; scripts in
// `required` must match exactly. A per-script report goes to .cache/system-shaping-report.txt.

import Foundation
import Testing
@testable import Typography

struct SystemShapingFixtures: Decodable {
    struct Case: Decodable {
        let font: String
        let index: Int
        let script: String
        let direction: String
        let text: String
        let glyphs: [[Int]]
    }
    let cases: [Case]

    static let all: [Case] = {
        let url = Bundle.module.url(forResource: "shaping-system", withExtension: "json", subdirectory: "Resources")!
        return try! JSONDecoder().decode(SystemShapingFixtures.self, from: Data(contentsOf: url)).cases
    }()
}

@Suite struct SystemFontShapingTests {
    static let required: Set<String> = [
        "arab", "hebr", "syrc", "thaa", "ethi", "deva", "beng", "guru", "gujr", "orya", "taml", "telu", "knda",
        "lana", "cakm", "batk", "bali", "sund", "newa", "tfng", "adlm", "rohg", "java", "mong", "nkoo", "mymr", "thai", "hang",
        // AAT morx fonts: Kailasa, Malayalam (Sangam) MN, Sinhala/Lao/Khmer Sangam MN, Apple Color Emoji.
        "tibt", "mlym", "sinh", "laoo", "khmr", "zyyy",
    ]

    @Test func matchesHarfBuzz() throws {
        var fonts: [String: OpenTypeFont?] = [:]
        var stats: [String: (pass: Int, fail: Int)] = [:]
        var failures: [String: [String]] = [:]
        for c in SystemShapingFixtures.all {
            let key = "\(c.font)#\(c.index)"
            if fonts[key] == nil {
                let bytes = (try? Data(contentsOf: URL(fileURLWithPath: c.font))).map { [UInt8]($0) }
                fonts[key] = bytes.flatMap { try? OpenTypeFont(bytes: $0, index: c.index) }
            }
            guard let font = fonts[key] ?? nil,
                  let script = Script.allCases.first(where: { "\($0)" == c.script }) else { continue }
            let request = ShapingRequest(c.text, clusterUnit: .scalars, script: script,
                                         direction: c.direction == "rtl" ? .rightToLeft : .leftToRight)
            let actual = Shaper.shape(font, request).map { [Int($0.glyph), $0.cluster, $0.xAdvance, $0.yAdvance, $0.xOffset, $0.yOffset] }
            let name = "\(c.script) \((c.font as NSString).lastPathComponent)"
            var s = stats[name] ?? (0, 0)
            if actual == c.glyphs {
                s.pass += 1
            } else {
                s.fail += 1
                let first = (0..<min(actual.count, c.glyphs.count)).first(where: { actual[$0] != c.glyphs[$0] }) ?? min(actual.count, c.glyphs.count)
                let line = "\(c.text.debugDescription) first difference at #\(first)\n  expected \(c.glyphs)\n  got      \(actual)"
                failures[name, default: []].append(line)
                if Self.required.contains(c.script) { Issue.record("\(name): \(line)") }
            }
            stats[name] = s
        }
        var report = stats.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value.pass) pass, \($0.value.fail) fail" }
        for (name, lines) in failures.sorted(by: { $0.key < $1.key }) { report.append("== \(name)\n" + lines.prefix(3).joined(separator: "\n")) }
        let out = InHouseFixtures.root.appendingPathComponent(".cache/system-shaping-report.txt")
        try? report.joined(separator: "\n").write(to: out, atomically: true, encoding: .utf8)
    }

    /// morx state machines on hostile runs: they end, keep every cluster, and stay small.
    @Test(arguments: [
        ("/System/Library/Fonts/Supplemental/Kailasa.ttc", Script.tibt, [0x0F40, 0x0F90, 0x0FB2, 0x0F71, 0x0F74, 0x0F7E, 0x0F82, 0x0F39, 0x200D]),
        ("/System/Library/Fonts/Supplemental/Malayalam Sangam MN.ttc", Script.mlym, [0x0D15, 0x0D4D, 0x0D37, 0x200D, 0x200C, 0x0D30, 0x0D4D, 0x0D3F, 0x0D57]),
        ("/System/Library/Fonts/Apple Color Emoji.ttc", Script.zyyy, [0x1F468, 0x200D, 0x1F469, 0x1F3FD, 0xFE0F, 0x1F1F3, 0x1F1F1, 0x20E3]),
    ] as [(String, Script, [UInt32])])
    func morxSurvivesHostileRuns(_ path: String, _ script: Script, _ pool: [UInt32]) throws {
        guard let bytes = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
        let font = try OpenTypeFont(bytes: [UInt8](bytes), index: 0)
        #expect(font.morx != nil)
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        for length in [1, 2, 7, 64, 2000] {
            var scalars: [Unicode.Scalar] = []
            for _ in 0..<length {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                scalars.append(Unicode.Scalar(pool[Int(seed >> 33) % pool.count])!)
            }
            let request = ShapingRequest(scalars: scalars, clusters: Array(scalars.indices), script: script, direction: .leftToRight)
            let glyphs = Shaper.shape(font, request)
            #expect(glyphs.count <= length * 32)
            #expect(Set(glyphs.map(\.cluster)).isSubset(of: Set(0..<length)))
            #expect(!glyphs.contains { $0.glyph == 0xFFFF })
        }
    }
}
