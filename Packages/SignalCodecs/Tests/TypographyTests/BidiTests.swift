import CodecCore
import Foundation
import Testing
@testable import Typography

/// Unicode conformance files (gzipped by Tools/gen-unicode-properties.py).
enum UCDTestFile {
    static func lines(_ name: String) throws -> [Substring] {
        let url = Bundle.module.url(forResource: name, withExtension: "gz", subdirectory: "Resources/ucd")!
        let bytes = try Gzip.decompress(ByteSlice([UInt8](try Data(contentsOf: url))), maxOutput: 64 << 20)
        return String(decoding: bytes, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
    }

    /// The repository's UCD download (.cache/ucd-16.0.0), for files too large to commit.
    static func cached(_ name: String) -> [Substring]? {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".cache/ucd-\(UnicodeData.version)/\(name)")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
    }
}

@Suite struct BidiTests {
    @Test func bidiCharacterTest() throws {
        var cases = 0, failures = 0
        for line in try UCDTestFile.lines("BidiCharacterTest.txt") where !line.hasPrefix("#") {
            let f = line.split(separator: ";", omittingEmptySubsequences: false)
            guard f.count >= 5 else { continue }
            let text = f[0].split(separator: " ").compactMap { UInt32($0, radix: 16) }
            let direction: BaseDirection = f[1] == "0" ? .leftToRight : f[1] == "1" ? .rightToLeft : .auto
            let expectedLevel = UInt8(f[2])!
            let expectedLevels = f[3].split(separator: " ").map { $0 == "x" ? nil : UInt8($0) }
            let expectedOrder = f[4].split(separator: " ").compactMap { Int($0) }
            cases += 1

            let r = Bidi.resolve(text, direction: direction)
            let levels = r.lineLevels(0..<text.count)
            var ok = r.paragraphs.first?.level == expectedLevel
            for (i, e) in expectedLevels.enumerated() {
                if let e { ok = ok && !r.removed[i] && levels[i] == e } else { ok = ok && r.removed[i] }
            }
            ok = ok && BidiLevels.visualOrder(levels, include: { !r.removed[$0] }) == expectedOrder
            if !ok {
                failures += 1
                if failures <= 5 {
                    Issue.record("\(line)\n  got level \(r.paragraphs.first?.level ?? 99) levels \(levels.enumerated().map { r.removed[$0.offset] ? "x" : String($0.element) }.joined(separator: " ")) order \(BidiLevels.visualOrder(levels, include: { !r.removed[$0] }))")
                }
            }
        }
        print("BIDI BidiCharacterTest: \(cases - failures)/\(cases)")
        #expect(cases > 90000)
        #expect(failures == 0)
    }

    @Test func bidiTest() throws {
        guard let lines = UCDTestFile.cached("BidiTest.txt") else { return }
        var levels: [UInt8?] = [], order: [Int] = []
        var cases = 0, failures = 0
        let names: [String: BidiClass] = Dictionary(uniqueKeysWithValues: BidiClass.allCases.map { ("\($0)".uppercased(), $0) })
        for line in lines where !line.hasPrefix("#") {
            if line.hasPrefix("@Levels:") {
                levels = line.dropFirst(8).split(whereSeparator: \.isWhitespace).map { $0 == "x" ? nil : UInt8($0) }
                continue
            }
            if line.hasPrefix("@Reorder:") {
                order = line.dropFirst(9).split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
                continue
            }
            let f = line.split(separator: ";")
            guard f.count == 2, let bits = Int(f[1].trimmingCharacters(in: .whitespaces)) else { continue }
            let classes = f[0].split(separator: " ").compactMap { names[String($0)] }
            for (bit, direction) in [(1, BaseDirection.auto), (2, .leftToRight), (4, .rightToLeft)] where bits & bit != 0 {
                cases += 1
                let r = Bidi.resolve(classes: classes, text: nil, direction: direction)
                let got = r.lineLevels(0..<classes.count)
                var ok = true
                for (i, e) in levels.enumerated() {
                    if let e { ok = ok && !r.removed[i] && got[i] == e } else { ok = ok && r.removed[i] }
                }
                ok = ok && BidiLevels.visualOrder(got, include: { !r.removed[$0] }) == order
                if !ok {
                    failures += 1
                    if failures <= 5 { Issue.record("\(line) [\(direction)] expected \(levels) got \(got)") }
                }
            }
        }
        print("BIDI BidiTest: \(cases - failures)/\(cases)")
        #expect(failures == 0)
    }

    @Test func properties() {
        let a = CharacterProperties(0x05D0)  // HEBREW LETTER ALEF
        #expect(a.bidiClass == .r && a.script == .hebr && a.lineBreak == .hl)
        let b = CharacterProperties(0x0628)  // ARABIC LETTER BEH
        #expect(b.bidiClass == .al && b.joiningType == .d && b.script == .arab)
        let k = CharacterProperties(0x0915)  // DEVANAGARI LETTER KA
        #expect(k.indicSyllabicCategory == .consonant && k.indicConjunctBreak == .consonant)
        #expect(CharacterProperties(0x093F).indicPositionalCategory == .left)
        #expect(CharacterProperties(0x1F600).isExtendedPictographic)
        #expect(CharacterProperties(0x4E00).eastAsianWidth == .w && CharacterProperties(0x4E00).lineBreak == .id)
        #expect(CharacterProperties(0x10FFFF).script == .zzzz)
        #expect(Unicode.Scalar(0x0028)!.pairedBracket?.pair == 0x29)
        #expect(Unicode.Scalar(0x0028)!.mirrored == 0x29)
        #expect(Unicode.Scalar(0x0964)!.scriptExtensions.count > 5)  // DEVANAGARI DANDA
    }
}
