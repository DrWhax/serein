// StyledString's one-pass `set` against one `set` per range, and its cost on long text.

#if canImport(CoreText)
import Foundation
import Testing
@testable import SignalUI

@Suite struct StyledStringTests {
    static let key = NSAttributedString.Key("k"), base = NSAttributedString.Key("b")

    func described(_ s: StyledString) -> [String] {
        s.segments.map { "\($0.length) \($0.attributes[Self.base] as? Int ?? -1) \($0.attributes[Self.key] as? Int ?? -1)" }
    }

    @Test func manyRangesInOnePassAreTheSameAsOneByOne() {
        var g = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            var one = StyledString()
            for i in 0..<Int.random(in: 1...5, using: &g) {
                one.append(String(repeating: "a", count: Int.random(in: 1...6, using: &g)), i % 2 == 0 ? [Self.base: i, Self.key: 99] : [Self.base: i])
            }
            var all = one
            var changes: [(range: Range<Int>, value: Any?)] = []
            var at = 0
            while at < one.length + 2 {   // ranges may be empty, touch, cross segments, or pass the end
                let lo = at + Int.random(in: 0...3, using: &g), hi = lo + Int.random(in: 0...5, using: &g)
                changes.append((lo..<hi, Bool.random(using: &g) ? changes.count : nil))
                at = hi
                if lo == hi { at += 1 }
            }
            for c in changes { one.set(Self.key, c.value, c.range) }
            all.set(Self.key, changes)
            // One by one may also split where a change only begins or ends: compare per unit.
            let text = (0..<one.length)
            #expect(text.map { all.attributes(at: $0)[Self.key] as? Int } == text.map { one.attributes(at: $0)[Self.key] as? Int })
            #expect(text.map { all.attributes(at: $0)[Self.base] as? Int } == text.map { one.attributes(at: $0)[Self.base] as? Int })
            #expect(described(all) == described(one))
            #expect(all.segments.reduce(0) { $0 + $1.length } == all.length && all.string == one.string)
        }
    }

    /// Eight times the text takes about eight times as long, not 64: emoji past the 5000 boxes,
    /// runs of cursive script between Latin, and accents Inter lacks.
    @MainActor @Test(arguments: ["💅", "aب", "a\u{0483}"])
    func stylingIsLinearInTheText(unit: String) {
        var style = CSSTextStyle(AxoType.bodyLarge)
        style.letterSpacing = -0.084
        func seconds(_ n: Int) -> Double {
            let run = CSSTextRun(String(repeating: unit, count: n))
            let clock = ContinuousClock()
            return (0..<3).map { _ in
                let d = clock.measure { _ = CSSTextLayout.styledString([run], style, colors: nil) }
                return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
            }.min()!
        }
        let small = seconds(2500), large = seconds(20000)
        #expect(large < 24 * small + 0.05, "2500: \(small) s, 20000: \(large) s")
        print("STYLING \(unit.unicodeScalars.map { String($0.value, radix: 16) }): \(small) s, \(large) s")
    }
}
#endif
