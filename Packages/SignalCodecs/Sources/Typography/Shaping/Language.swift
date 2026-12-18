// BCP 47 language tags for shaping: OpenType language systems (and `locl` forms) and AAT
// `ltag` language features.
//
// Ported from HarfBuzz 15.2 (hb-common.cc hb_language_from_string and
// hb_language_matches_string; hb-ot-tag.cc hb_ot_tags_from_script_and_language and
// hb_ot_tags_from_language; hb-ot-tag-table.hh, generated into LanguageTagTables.swift by
// Tools/gen-ot-language-tags.py; MIT licence).

/// A language, canonicalized as HarfBuzz does: lower case, `_` read as `-`, cut at the
/// first character that is not a letter, digit or dash.
public struct Language: Sendable, Hashable, CustomStringConvertible {
    /// The canonical tag, such as "sr-latn-rs".
    public let tag: String
    /// hb_ot_tags_from_script_and_language: the OpenType language system tags to try, best
    /// first (at most three; none for a language OpenType has no tag for).
    public let openTypeTags: [FontTag]
    /// A script tag forced by a private-use "-hbsc" subtag (x-hbsc-…), else nil.
    public let openTypeScriptOverride: FontTag?
    let bytes: [UInt8]

    public var description: String { tag }

    /// Nil for an empty tag or one starting with an unusable character.
    public init?(_ string: String) {
        var b: [UInt8] = []
        for c in string.utf8 {
            guard let m = Self.canonical(c) else { break }
            b.append(m)
        }
        guard !b.isEmpty else { return nil }
        bytes = b
        tag = String(decoding: b, as: UTF8.self)
        (openTypeScriptOverride, openTypeTags) = Self.openTypeTags(b)
    }

    /// canon_map.
    static func canonical(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "-"), UInt8(ascii: "_"): UInt8(ascii: "-")
        case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "z"): c
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): c + 0x20
        default: nil
        }
    }

    /// hb_language_matches_string: whether `raw` (an `ltag` string, canonicalized as read)
    /// is this language or a prefix of it ending at a subtag boundary.
    func isMatched(by raw: [UInt8]) -> Bool {
        guard let first = raw.first, first != 0 else { return false }
        var l = 0
        while l < min(raw.count, 63), let c = Self.canonical(raw[l]) {
            guard l < bytes.count, c == bytes[l] else { return false }
            l += 1
        }
        return l == bytes.count || bytes[l] == UInt8(ascii: "-")
    }

    static let maxTags = 3  // HB_OT_MAX_TAGS_PER_LANGUAGE
}

// MARK: OpenType tags

extension Language {
    /// hb_ot_tags_from_script_and_language's language half (and the -hbsc script override).
    private static func openTypeTags(_ s: [UInt8]) -> (FontTag?, [FontTag]) {
        let n = s.count
        func at(_ i: Int) -> UInt8 { i >= 0 && i < n ? s[i] : 0 }
        var limit: Int?
        var privateUse: Int?
        if at(0) == UInt8(ascii: "x") && at(1) == UInt8(ascii: "-") {
            privateUse = 0
        } else {
            var i = 1
            while i < n {
                if at(i - 1) == UInt8(ascii: "-") && at(i + 1) == UInt8(ascii: "-") {
                    if at(i) == UInt8(ascii: "x") {
                        privateUse = i
                        if limit == nil { limit = i - 1 }
                        break
                    } else if limit == nil {
                        limit = i - 1
                    }
                }
                i += 1
            }
            if limit == nil { limit = i }
        }
        let script = privateUse.flatMap { privateUseTag(s, from: $0, prefix: "-hbsc", upper: false) }
        if let language = privateUse.flatMap({ privateUseTag(s, from: $0, prefix: "-hbot", upper: true) }) {
            return (script, [language])
        }
        // A tag that starts with x- has no language part.
        guard let limit else { return (script, []) }
        return (script, fromLanguage(s, limit: limit).map(FontTag.init))
    }

    /// parse_private_use_subtag: "-hbot-" plus eight hex digits, or up to four alphanumerics.
    private static func privateUseTag(_ s: [UInt8], from start: Int, prefix: String, upper: Bool) -> FontTag? {
        let p = Array(prefix.utf8)
        guard let found = find(p, in: s, from: start) else { return nil }
        var i = found + p.count
        func at(_ k: Int) -> UInt8 { k < s.count ? s[k] : 0 }
        var tag: [UInt8] = []
        if at(i) == UInt8(ascii: "-") {
            i += 1
            var k = 0
            var byte: UInt8 = 0
            while k < 8, let h = hexValue(at(i + k)) {
                if k % 2 == 0 { byte = h << 4 } else { tag.append(byte + h) }
                k += 1
            }
            guard k == 8 else { return nil }
        } else {
            var k = 0
            while k < 4, isAlphanumeric(at(i + k)) {
                let c = at(i + k)
                tag.append(upper ? (c >= 0x61 && c <= 0x7A ? c - 0x20 : c) : (c >= 0x41 && c <= 0x5A ? c + 0x20 : c))
                k += 1
            }
            guard k > 0 else { return nil }
            while tag.count < 4 { tag.append(0x20) }
        }
        var v = tag.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        if v & 0xDFDF_DFDF == 0x4446_4C54 { v ^= ~UInt32(0xDFDF_DFDF) }  // DFLT
        return FontTag(v)
    }

    /// hb_ot_tags_from_language.
    private static func fromLanguage(_ s: [UInt8], limit: Int) -> [UInt32] {
        if let tags = fromComplexLanguage(s, limit: limit) { return tags }
        let dash = UInt8(ascii: "-")
        let firstDash = s.firstIndex(of: dash)
        var start = 0
        if let d = firstDash, limit >= 6 {
            // An extended language subtag (three letters) stands for the language.
            let extEnd = s[(d + 1)...].firstIndex(of: dash)
            let length = (extEnd ?? s.count) - d - 1
            if length == 3 && d + 1 < s.count && isAlpha(s[d + 1]) { start = d + 1 }
        }
        let firstLength = (s[start...].firstIndex(of: dash) ?? limit) - start
        let tag = tagFromString(s, start, firstLength)
        if firstLength == 2 {
            let t = LanguageTagTables.languages2
            if var i = search(t, stride: 2, tag) {
                while i > 0 && t[(i - 1) * 2] == tag { i -= 1 }
                var out: [UInt32] = []
                while out.count < maxTags && i * 2 < t.count && t[i * 2] == tag {
                    out.append(t[i * 2 + 1])
                    i += 1
                }
                return out
            }
        } else if firstLength == 3 {
            if let i = search(LanguageTagTables.languages3, stride: 2, tag) { return [LanguageTagTables.languages3[i * 2 + 1]] }
            let m = LanguageTagTables.languages3Multi
            if let i = search(m, stride: 3, tag) {
                let offset = Int(m[i * 3 + 1]), count = min(Int(m[i * 3 + 2]), maxTags)
                return Array(LanguageTagTables.languages3MultiValues[offset..<(offset + count)])
            }
            if search(LanguageTagTables.languages3Blocked, stride: 1, tag) != nil { return [] }
            // Assume ISO 639-3 and upper-case it.
            return [tag & ~0x2020_2000]
        }
        if (firstDash ?? s.count) == 3 { return [tagFromString(s, 0, 3) & ~0x2020_2000] }
        return []
    }

    /// hb_ot_tags_from_complex_language: tags decided by more than the first subtag.
    private static func fromComplexLanguage(_ s: [UInt8], limit: Int) -> [UInt32]? {
        func first(_ tags: [UInt32]) -> [UInt32] { Array(tags.prefix(maxTags)) }
        let rest = Array(s.dropFirst())
        if limit >= 7, let p = s.firstIndex(of: UInt8(ascii: "-")), p < limit, limit - p >= 5 {
            for r in LanguageTagTables.complex where r.kind == .variant {
                if subtagMatches(s, from: p, limit: limit, r.args[0]) { return first(r.tags) }
            }
        }
        guard let c = s.first else { return nil }
        for r in LanguageTagTables.complex where r.kind != .variant && r.first == c {
            switch r.kind {
            case .exact:
                if rest == r.args[0] { return first(r.tags) }
            case .prefix:
                let a = r.args[0]
                if limit - 1 >= a.count && rest.starts(with: a) && (rest.count == a.count || rest[a.count] == UInt8(ascii: "-")) {
                    return first(r.tags)
                }
            case .startAndSubtag:
                if rest.starts(with: r.args[0]) && subtagMatches(s, from: 0, limit: limit, r.args[1]) { return first(r.tags) }
            case .variant:
                break
            }
        }
        return nil
    }

    /// subtag_matches: `subtag` occurs at or after `from`, starting before `limit`, and is not
    /// followed by a letter or digit.
    private static func subtagMatches(_ s: [UInt8], from: Int, limit: Int, _ subtag: [UInt8]) -> Bool {
        if limit - from >= 0 && limit - from < subtag.count { return false }
        var from = from
        while let found = find(subtag, in: s, from: from), found < limit {
            let next = found + subtag.count
            if next >= s.count || !isAlphanumeric(s[next]) { return true }
            from = next
        }
        return false
    }

    private static func find(_ needle: [UInt8], in s: [UInt8], from: Int) -> Int? {
        guard !needle.isEmpty, from <= s.count - needle.count else { return nil }
        for i in from...(s.count - needle.count) where s[i] == needle[0] && s[i..<(i + needle.count)].elementsEqual(needle) {
            return i
        }
        return nil
    }

    /// hb_tag_from_string over at most four characters, space-padded.
    private static func tagFromString(_ s: [UInt8], _ start: Int, _ length: Int) -> UInt32 {
        guard length != 0, start < s.count else { return 0 }
        let n = length < 0 || length > 4 ? 4 : length
        var v: UInt32 = 0
        var k = 0
        while k < n && start + k < s.count {
            v = v << 8 | UInt32(s[start + k])
            k += 1
        }
        while k < 4 {
            v = v << 8 | 0x20
            k += 1
        }
        return v
    }

    /// Binary search over `stride`-wide records keyed by their first value; the record index.
    private static func search(_ table: [UInt32], stride: Int, _ key: UInt32) -> Int? {
        var lo = 0, hi = table.count / stride
        while lo < hi {
            let mid = (lo + hi) / 2
            let v = table[mid * stride]
            if key < v { hi = mid } else if key > v { lo = mid + 1 } else { return mid }
        }
        return nil
    }

    private static func isAlpha(_ c: UInt8) -> Bool { (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7A }
    private static func isAlphanumeric(_ c: UInt8) -> Bool { isAlpha(c) || (c >= 0x30 && c <= 0x39) }
    private static func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30...0x39: c - 0x30
        case 0x41...0x46: c - 0x37
        case 0x61...0x66: c - 0x57
        default: nil
        }
    }
}

/// One rule of hb_ot_tags_from_complex_language (see LanguageTagTables.complex).
struct LanguageTagRule: Sendable {
    enum Kind: Sendable { case variant, exact, prefix, startAndSubtag }
    let kind: Kind
    let first: UInt8
    let args: [[UInt8]]
    let tags: [UInt32]

    init(_ kind: Kind, _ first: StaticString, _ args: [StaticString], _ tags: [UInt32]) {
        self.kind = kind
        self.first = first.utf8CodeUnitCount > 0 ? Array(first.description.utf8)[0] : 0
        self.args = args.map { Array($0.description.utf8) }
        self.tags = tags
    }
}
