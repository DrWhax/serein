// BCP 47 → OpenType language system tags against HarfBuzz's
// hb_ot_tags_from_script_and_language (Tools/gen-language-tag-fixtures.py).

import Foundation
import Testing
@testable import Typography

@Suite struct LanguageTagTests {
    struct Fixtures: Decodable {
        struct Case: Decodable {
            let language: String
            let tags: [String]
            let script: String
        }
        let cases: [Case]
    }

    @Test func matchesHarfBuzz() throws {
        let url = try #require(Bundle.module.url(forResource: "language-tags", withExtension: "json", subdirectory: "Resources"))
        let cases = try JSONDecoder().decode(Fixtures.self, from: Data(contentsOf: url)).cases
        #expect(cases.count > 1000)
        var failures: [String] = []
        for c in cases {
            let language = Language(c.language)
            let tags = (language?.openTypeTags ?? []).map { Self.hex($0) }
            let script = Self.hex(language?.openTypeScriptOverride ?? FontTag("latn"))
            if tags != c.tags || script != c.script {
                failures.append("\(c.language): expected \(c.tags) \(c.script), got \(tags) \(script)")
            }
        }
        #expect(failures.isEmpty, "\(failures.count) of \(cases.count):\n\(failures.prefix(20).joined(separator: "\n"))")
    }

    static func hex(_ t: FontTag) -> String {
        let s = String(t.value, radix: 16, uppercase: true)
        return String(repeating: "0", count: 8 - s.count) + s
    }

    @Test func canonicalizes() {
        #expect(Language("SR_Latn_RS")?.tag == "sr-latn-rs")
        #expect(Language("en US")?.tag == "en")
        #expect(Language("") == nil)
        #expect(Language(" en") == nil)
    }

    @Test func ltagMatchesPrefixesAtSubtagBoundaries() throws {
        let l = try #require(Language("sr-Latn-RS"))
        #expect(l.isMatched(by: Array("sr".utf8)))
        #expect(l.isMatched(by: Array("SR-latn".utf8)))
        #expect(!l.isMatched(by: Array("s".utf8)))
        #expect(!l.isMatched(by: Array("srb".utf8)))
        #expect(!l.isMatched(by: []))
    }
}
