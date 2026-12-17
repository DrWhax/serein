// The Swift linkify-it against the real one (Fixtures/linkify-oracle.json, generated with
// linkify-it 5.0.2 and Signal's TLD list), plus the sneaky-link rules.

import Foundation
import Testing
@testable import SignalUI
@testable import SignalText

struct LinkifyOracleCase: Decodable {
    struct M: Decodable, Equatable { let schema: String; let index: Int; let lastIndex: Int; let text: String; let url: String }
    let text: String
    let matches: [M]
}

@Suite(.serialized) struct LinkifyTests {
    @Test func matchesLinkifyIt() throws {
        let dir = try #require(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
        let url = dir.appendingPathComponent("linkify-oracle.json")
        let cases = try JSONDecoder().decode([LinkifyOracleCase].self, from: Data(contentsOf: url))
        for c in cases {
            let ours = LinkifyIt.match(c.text).map {
                LinkifyOracleCase.M(schema: $0.schema, index: $0.index, lastIndex: $0.lastIndex, text: $0.text, url: $0.url)
            }
            #expect(ours == c.matches, "\(c.text)")
        }
    }

    @Test func sneakyLinks() {
        #expect(LinkPreviewRules.isLinkSneaky("https://signal.org/download") == .no)
        #expect(LinkPreviewRules.isLinkSneaky("https://user:pw@signal.org") == .yes)
        #expect(LinkPreviewRules.isLinkSneaky("https://localhost/") == .yes)
        #expect(LinkPreviewRules.isLinkSneaky("https://xn--80ak6aa92e.com/") == .yes)      // Cyrillic + ".com": mixed
        #expect(LinkPreviewRules.isLinkSneaky("https://xn--e1afmkfd.xn--p1ai/") == .no)    // all Cyrillic
        #expect(LinkPreviewRules.isLinkSneaky("https://xn--pple-43d.com/") == .yes)       // mixed ASCII / Cyrillic
        #expect(LinkPreviewRules.isLinkSneaky("https://example.com/aquí") == .maybe)
        #expect(Punycode.toUnicode("xn--e1afmkfd") == "пример")
        #expect(Punycode.toUnicode("xn--p1ai") == "рф")
        #expect(Punycode.toUnicode("xn--pple-43d") == "аpple")
    }

    /// Swift Regex against the ICU port on generated text: links, emails, schemes and hosts
    /// among punctuation, brackets, quotes and non-Latin text.
    @Test func swiftRegexMatchesICU() {
        let pieces = ["https://", "http://", "ftp://", "//", "mailto:", "www.", "signal.org", "example.com", "a.b.co.uk",
                      "xn--p1ai", "пример.рф", "例子.中国", "user@example.com", "x@y.io", "localhost", ":8080", ":99999",
                      "/path", "/p?q=1&r=2", "#frag", "(", ")", "[", "]", "{", "}", "\"", "'", ".", ",", ";", "!", "?", "-", "_",
                      " ", "  ", "\n", "\u{3000}", "\u{FF5C}", "<", ">", "@", "%", "é", "😀", "שלום", "مرحبا", "1.2.3.4", "256.1.1.1",
                      "a", "test", "..", "...", "-.", "user:pw@", "\u{200B}", "\u{0301}"]
        var state: UInt64 = 0x11AA
        func next(_ n: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(n))
        }
        var mismatches = 0
        for _ in 0..<1500 {
            let text = (0..<(1 + next(14))).map { _ in pieces[next(pieces.count)] }.joined()
            let ours = LinkifyIt.match(text).map { "\($0.schema)|\($0.index)|\($0.lastIndex)|\($0.url)" }
            let icu = LinkifyItICU.match(text).map { "\($0.schema)|\($0.index)|\($0.lastIndex)|\($0.url)" }
            if ours != icu {
                mismatches += 1
                if mismatches <= 10 { Issue.record("\(text.debugDescription): \(ours) vs ICU \(icu)") }
            }
        }
        #expect(mismatches == 0)
    }

    @Test func swiftRegexSpeed() {
        let message = String(repeating: "Check https://signal.org/blog/ and mail me at someone@example.com, or see www.example.co.uk/path?x=1 — ok! ", count: 40)
        let clock = ContinuousClock()
        let ours = clock.measure { for _ in 0..<5 { _ = LinkifyIt.match(message) } }
        let icu = clock.measure { for _ in 0..<5 { _ = LinkifyItICU.match(message) } }
        let short = clock.measure { for _ in 0..<50 { _ = LinkifyIt.match("see https://signal.org") } }
        print("LINKIFY long x5 swift \(ours) icu \(icu); short x50 swift \(short)")
    }

    /// Backtracking-heavy shapes, 16k UTF-16 units each: neither engine may blow up.
    @Test(arguments: ["a.", "a", "-a", "a@", "@a.", "http://a", "www.a.", "a-", "\u{0301}", "é.", "(a", "x@y.", "1.1.", "a:1"])
    func hostileInputStaysFast(_ unit: String) {
        let text = String(repeating: unit, count: 16_384 / unit.utf16.count)
        let clock = ContinuousClock()
        let ours = clock.measure { _ = LinkifyIt.match(text) }
        let icu = clock.measure { _ = LinkifyItICU.match(text) }
        print("HOSTILE \(unit.debugDescription) swift \(ours) icu \(icu)")
        #expect(ours < .seconds(1), "\(unit.debugDescription): \(ours)")
    }
}
