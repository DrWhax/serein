import Testing
@testable import Typography

@Suite struct ScriptItemizerTests {
    func runs(_ s: String) -> [String] {
        let text = s.unicodeScalars.map(\.value)
        return ScriptItemizer.runs(text).map { r in
            String(String.UnicodeScalarView(text[r.range].compactMap(Unicode.Scalar.init))) + ":" + "\(r.script)"
        }
    }

    @Test func itemizes() {
        #expect(runs("Hello world") == ["Hello world:latn"])
        #expect(runs("123 ") == ["123 :zyyy"])
        #expect(runs("abc αβγ") == ["abc :latn", "αβγ:grek"])
        #expect(runs("(שלום) abc") == ["(שלום) :hebr", "abc:latn"])
        #expect(runs("abc (שלום)") == ["abc (:latn", "שלום:hebr", "):latn"])
        #expect(runs("日本語のテキスト") == ["日本語:hani", "の:hira", "テキスト:kana"])
        #expect(runs("é\u{0301}x") == ["é\u{0301}x:latn"])
        #expect(runs("मराठी।") == ["मराठी।:deva"])             // danda: Script_Extensions
        #expect(runs("مرحبا 123") == ["مرحبا 123:arab"])
        #expect(runs("👍🏽 ok") == ["👍🏽 ok:latn"])
    }

    @Test func tags() {
        #expect(Script.deva.openTypeTags.map(\.description) == ["dev3", "dev2", "deva"])
        #expect(Script.hira.openTypeTags.map(\.description) == ["kana"])
        #expect(Script.zyyy.openTypeTags.map(\.description) == ["DFLT"])
        #expect(Script.arab.isRightToLeft && !Script.latn.isRightToLeft)
    }
}
