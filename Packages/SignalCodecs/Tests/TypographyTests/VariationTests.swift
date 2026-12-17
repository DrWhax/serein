// gvar against fontTools' instancer (Tools/gen-gvar-fixtures.py): SignalSymbolsVariable's glyph
// points and advances at five weights.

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
}
