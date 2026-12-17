import Foundation
import Testing
@testable import Typography

@Suite struct SegmentationTests {
    /// Lines of "÷ 0020 × 0308 ÷": the code points and whether each position breaks.
    static func parse(_ line: Substring) -> (text: [UInt32], breaks: [Bool])? {
        let body = line.split(separator: "#", maxSplits: 1)[0]
        var text: [UInt32] = [], breaks: [Bool] = []
        for token in body.split(whereSeparator: \.isWhitespace) {
            switch token {
            case "÷": breaks.append(true)
            case "×": breaks.append(false)
            default:
                guard let v = UInt32(token, radix: 16) else { return nil }
                text.append(v)
            }
        }
        return text.isEmpty || breaks.count != text.count + 1 ? nil : (text, breaks)
    }

    @Test func lineBreakTest() throws {
        var cases = 0, failures = 0
        for line in try UCDTestFile.lines("LineBreakTest.txt") where !line.hasPrefix("#") {
            guard let (text, expected) = Self.parse(line) else { continue }
            cases += 1
            let got = LineBreaker.opportunities(text)
            // The file marks sot as ×; position 0 never breaks.
            let breaks = got.indices.map { $0 == 0 ? false : got[$0] != .prohibited }
            if breaks != expected {
                failures += 1
                if failures <= 8 {
                    let mine = text.indices.map { (breaks[$0] ? "÷ " : "× ") + String(text[$0], radix: 16, uppercase: true) }.joined(separator: " ") + " ÷"
                    Issue.record("\(line)\n  got \(mine)")
                }
            }
        }
        print("SEGMENT LineBreakTest: \(cases - failures)/\(cases)")
        #expect(cases > 15000)
        #expect(failures == 0)
    }

    @Test func graphemeBreakTest() throws {
        var cases = 0, failures = 0
        for line in try UCDTestFile.lines("GraphemeBreakTest.txt") where !line.hasPrefix("#") {
            guard let (text, expected) = Self.parse(line) else { continue }
            cases += 1
            if GraphemeClusters.boundaries(text) != expected {
                failures += 1
                if failures <= 8 { Issue.record("\(line)\n  got \(GraphemeClusters.boundaries(text))") }
            }
        }
        print("SEGMENT GraphemeBreakTest: \(cases - failures)/\(cases)")
        #expect(cases > 700)
        #expect(failures == 0)
    }
}
