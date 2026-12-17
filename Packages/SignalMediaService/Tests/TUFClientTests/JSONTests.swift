import Testing
@testable import TUFClient

struct JSONTests {
    func parse(_ s: String) throws -> JSONValue { try JSONText.parse(Array(s.utf8)) }

    @Test func canonicalFormSortsKeysAndEscapesOnlyQuoteAndBackslash() throws {
        let v = try parse(#"{ "b": [1, -2, true, null], "a": "x\"y\\z\n\u00e9", "B": {} }"#)
        #expect(String(decoding: JSONText.canonical(v), as: UTF8.self) == "{\"B\":{},\"a\":\"x\\\"y\\\\z\n\u{e9}\",\"b\":[1,-2,true,null]}")
    }

    @Test func keysSortByCodePointNotByUnicodeEquivalence() throws {
        // "é" precomposed (U+00E9) and decomposed (e + U+0301) are different keys.
        let v = try parse("{\"\u{e9}\": 1, \"e\u{301}\": 2}")
        #expect(v.objectValue?.members.count == 2)
        #expect(String(decoding: JSONText.canonical(v), as: UTF8.self) == "{\"e\u{301}\":2,\"\u{e9}\":1}")
    }

    @Test(arguments: [
        #"{"a": 1, "a": 2}"#,           // duplicate key
        "[1.5]", "[1e3]", "[01]", "[-]",  // numbers other than integers
        "[9223372036854775808]",         // out of Int64
        "\"\u{01}\"",                    // raw control character
        #"["\ud800"]"#, #"["\udc00"]"#,  // lone surrogates
        "[1] x", "", "[", "{\"a\" 1}", "[1,]", "{,}", "tru",
    ])
    func refuses(_ s: String) {
        #expect(throws: JSONError.self) { try parse(s) }
    }

    @Test func refusesInvalidUTF8AndDeepNesting() {
        #expect(throws: JSONError.self) { try JSONText.parse([0x22, 0xC0, 0x80, 0x22]) }   // overlong
        #expect(throws: JSONError.self) { try JSONText.parse([0x22, 0xED, 0xA0, 0x80, 0x22]) }   // encoded surrogate
        #expect(throws: JSONError.self) { try JSONText.parse(Array(String(repeating: "[", count: 40).utf8) + Array(String(repeating: "]", count: 40).utf8)) }
    }

    @Test func extremesAndSurrogatePairs() throws {
        #expect(try parse("[-9223372036854775808, 9223372036854775807]") == .array([.integer(.min), .integer(.max)]))
        #expect(try parse(#""\ud83d\ude00""#) == .string("\u{1F600}"))
    }

    @Test func timeFormatIsExact() {
        #expect(TUFTime.parse("1970-01-01T00:00:00Z") == 0)
        #expect(TUFTime.parse("2030-02-28T12:34:56Z") == 1_898_512_496)
        #expect(TUFTime.parse("2024-02-29T00:00:00Z") == 1_709_164_800)
        for bad in ["2023-02-29T00:00:00Z", "2030-01-01T00:00:00", "2030-01-01T00:00:00.5Z", "2030-01-01 00:00:00Z", "2030-13-01T00:00:00Z"] {
            #expect(TUFTime.parse(bad) == nil)
        }
    }

    @Test func pathPatterns() {
        #expect(TUFPathPattern.matches("a/b.txt", "a/*.txt"))
        #expect(!TUFPathPattern.matches("a/b/c.txt", "a/*.txt"))
        #expect(TUFPathPattern.matches("file-3", "file-[0-9]"))
        #expect(!TUFPathPattern.matches("file-3", "file-[!0-9]"))
        #expect(TUFPathPattern.matches("x", "?"))
        #expect(TUFPathPattern.matches("anything", "*"))
    }
}
