// The pure-Swift shaper against HarfBuzz (Tools/gen-shaping-fixtures.py): the same glyph ids,
// clusters, advances and offsets, in font units, for every case.

import Foundation
import Testing
@testable import Typography

enum Fonts {
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("SignalUI/Sources/SignalUI/Resources/Fonts")

    nonisolated(unsafe) private static var cache: [String: OpenTypeFont] = [:]
    private static let lock = NSLock()

    static func load(_ name: String) throws -> OpenTypeFont {
        try lock.withLock {
            if let f = unsafe cache[name] { return f }
            let bytes = [UInt8](try Data(contentsOf: directory.appendingPathComponent(name)))
            let font = try OpenTypeFont(bytes: bytes)
            unsafe cache[name] = font
            return font
        }
    }
}

struct ShapingFixtures: Decodable {
    struct Case: Decodable, CustomTestStringConvertible, Sendable {
        let font: String
        let text: String
        let features: String
        let glyphs: [[Int]]
        var testDescription: String { "\(font) \(features.isEmpty ? "" : "[\(features)] ")\(text.debugDescription)" }
    }
    let generator: String
    let cases: [Case]

    static let all: [Case] = {
        let url = Bundle.module.url(forResource: "shaping", withExtension: "json", subdirectory: "Resources")!
        return try! JSONDecoder().decode(ShapingFixtures.self, from: Data(contentsOf: url)).cases
    }()
}

func featureMap(_ spec: String) -> [FontTag: Int] {
    var map: [FontTag: Int] = [:]
    for item in spec.split(separator: ",") where !item.isEmpty {
        let parts = item.split(separator: "=")
        map[FontTag(String(parts[0]))] = parts.count > 1 ? Int(parts[1]) ?? 1 : 1
    }
    return map
}

@Suite struct ShapingOracleTests {
    @Test(arguments: ShapingFixtures.all)
    func matchesHarfBuzz(_ c: ShapingFixtures.Case) throws {
        let font = try Fonts.load(c.font)
        let shaped = Shaper.shape(font, ShapingRequest(c.text, clusterUnit: .scalars, features: featureMap(c.features)))
        let actual = shaped.map { [Int($0.glyph), $0.cluster, $0.xAdvance, $0.yAdvance, $0.xOffset, $0.yOffset] }
        if actual != c.glyphs {
            let n = max(actual.count, c.glyphs.count)
            var diff: [String] = []
            for i in 0..<n {
                let a = i < actual.count ? "\(actual[i])" : "—", e = i < c.glyphs.count ? "\(c.glyphs[i])" : "—"
                if a != e { diff.append("#\(i) expected \(e) got \(a)") }
                if diff.count >= 6 { break }
            }
            let message = "\(c.testDescription): [g, cl, ax, ay, dx, dy]\n" + diff.joined(separator: "\n")
            Issue.record("\(message)")
        }
    }
}
