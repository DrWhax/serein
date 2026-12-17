// Link detection as upstream does it: linkify-it 5.0.2 (lib/re.mjs + index.mjs) ported to
// Swift Regex with Signal's configuration (2010 IANA TLDs for fuzzy links,
// ts/components/conversation/Linkify.dom.tsx), the sneaky-link rules of
// ts/types/LinkPreview.std.ts, and the Linkify component. Offsets are UTF-16 (JavaScript's).
//
// Message text never reaches ICU: the patterns run on Swift's own regex engine, matching
// Unicode scalars (as JavaScript's `u`-less regexes match code units, and ICU code points).
// JS → regex: uc.micro's Z / P / Cc / Any classes are \p{Z} / \p{P} / \p{Cc} / (?s:.); JS `$`
// (no m flag) is \z; JS \d is ASCII-only, so [0-9].

import Foundation
import Synchronization


public enum LinkifyIt {
    public struct Match: Sendable, Hashable {
        public var schema: String
        public var index: Int
        public var lastIndex: Int
        public var text: String
        public var url: String
    }

    /// Signal's `.tlds([...])` (replacing linkify-it's defaults and its 2-letter list), then xn--.
    static let tlds = "ac|ad|ae|aero|af|ag|ai|al|am|an|ao|aq|ar|arpa|as|asia|at|au|aw|ax|az|ba|bb|bd|be|bf|bg|bh|bi|biz|bj|bl|bm|bn|bo|bq|br|bs|bt|bv|bw|by|bz|ca|cat|cc|cd|cf|cg|ch|ci|ck|cl|cm|cn|co|com|coop|cr|cu|cv|cw|cx|cy|cz|de|dj|dk|dm|do|dz|ec|edu|ee|eg|er|es|et|eu|fi|fj|fk|fm|fo|fr|ga|gb|gd|ge|gf|gg|gh|gi|gl|gm|gn|gov|gp|gq|gr|gs|gt|gu|gw|gy|hk|hm|hn|hr|ht|hu|id|ie|il|im|in|info|int|io|iq|ir|is|it|je|jm|jo|jobs|jp|ke|kg|kh|ki|km|kn|kp|kr|kw|ky|kz|la|lb|lc|li|lk|lr|ls|lt|lu|lv|ly|ma|mc|md|me|mf|mg|mh|mil|mk|ml|mm|mn|mo|mobi|mp|mq|mr|ms|mt|mu|museum|mv|mw|mx|my|mz|na|name|nc|ne|net|nf|ng|ni|nl|no|np|nr|nu|nz|om|org|pa|pe|pf|pg|ph|pk|pl|pm|pn|pr|pro|ps|pt|pw|py|qa|re|ro|rs|ru|rw|sa|sb|sc|sd|se|sg|sh|si|sj|sk|sl|sm|sn|so|sr|st|su|sv|sx|sy|sz|tc|td|tel|tf|tg|th|tj|tk|tl|tm|tn|to|tp|tr|travel|tt|tv|tw|tz|ua|ug|uk|um|us|uy|uz|va|vc|ve|vg|vi|vn|vu|wf|ws|中国|中國|ලංකා|香港|台湾|台灣|امارات|الاردن|السعودية|ไทย|рф|تونس|مصر|قطر|இலங்கை|فلسطين|ye|yt|za|zm|zw"

    // lib/re.mjs
    static let srcZPCc = #"\p{Z}|\p{P}|\p{Cc}"#
    static let srcZCc = #"\p{Z}|\p{Cc}"#
    static let textSeparators = #"[><\x{FF5C}]"#
    static let pseudoLetter = "(?:(?!\(textSeparators)|\(srcZPCc))(?s:.))"
    static let ip4 = #"(?:(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)"#
    static let auth = "(?:(?:(?!\(srcZCc)|[@/\\[\\]()]).){1,50}@)?"
    static let port = #"(?::(?:6(?:[0-4][0-9]{3}|5(?:[0-4][0-9]{2}|5(?:[0-2][0-9]|3[0-5])))|[1-5]?[0-9]{1,4}))?"#
    static let hostTerminator = "(?=\\z|\(textSeparators)|\(srcZPCc))(?!-|_|:[0-9]|\\.-|\\.(?!\\z|\(srcZPCc)))"
    static let path = "(?:[/?#](?:"
        + "(?!\(srcZCc)|\(textSeparators)|[()\\[\\]{}.,\"'?!\\-;])." + "|"
        + "\\[(?:(?!\(srcZCc)|\\]).)*\\]" + "|"
        + "\\((?:(?!\(srcZCc)|[)]).)*\\)" + "|"
        + "\\{(?:(?!\(srcZCc)|[}]).)*\\}" + "|"
        + "\\\"(?:(?!\(srcZCc)|[\"]).)+\\\"" + "|"
        + "\\'(?:(?!\(srcZCc)|[']).)+\\'" + "|"
        + "\\'(?=\(pseudoLetter)|[-])" + "|"
        + "\\.{2,}[a-zA-Z0-9%/&]" + "|"
        + "\\.(?!\(srcZCc)|[.]|\\z)" + "|"
        + "\\-+" + "|"
        + ",(?!\(srcZCc)|\\z)" + "|"
        + ";(?!\(srcZCc)|\\z)" + "|"
        + "\\!+(?!\(srcZCc)|[!]|\\z)" + "|"
        + "\\?(?!\(srcZCc)|[?]|\\z)"
        + ")+|\\/)?"
    static let emailName = #"[\-;:&=\+\$,\.a-zA-Z0-9_][\-;:&=\+\$,\"\.a-zA-Z0-9_]{0,63}"#
    static let xn = #"xn--[a-z0-9\-]{1,59}"#
    static let domainRoot = "(?:\(xn)|\(pseudoLetter){1,63})"
    static let domain = "(?:\(xn)|(?:\(pseudoLetter))|(?:\(pseudoLetter)(?:-|\(pseudoLetter)){0,61}\(pseudoLetter)))"
    static let host = "(?:(?:(?:\(domain))\\.)*\(domain))"
    static let srcTlds = tlds + "|" + xn
    static let hostFuzzy = "(?:\(ip4)|(?:(?:(?:\(domain))\\.)+(?:\(srcTlds))))"
    static let hostNoIPFuzzy = "(?:(?:(?:\(domain))\\.)+(?:\(srcTlds)))"
    static let hostStrict = host + hostTerminator
    static let hostFuzzyStrict = hostFuzzy + hostTerminator
    static let hostPortStrict = host + port + hostTerminator
    static let hostPortNoIPFuzzyStrict = hostNoIPFuzzy + port + hostTerminator
    static let emailFuzzySource = "(^|\(textSeparators)|\"|\\(|\(srcZCc))(\(emailName)@\(hostFuzzyStrict))"
    static let linkNoIPFuzzySource = "(^|(?![.:/\\-_@])(?:[$+<=>^`|\\x{FF5C}]|\(srcZPCc)))((?![$+<=>^`|\\x{FF5C}])\(hostPortNoIPFuzzyStrict)\(path))"
    static let schemaSearchSource = "(^|(?!_)(?:[><\\x{FF5C}]|\(srcZPCc)))(http:|https:|ftp:|//|mailto:)"
    static let httpSource = "^//\(auth)\(hostPortStrict)\(path)"
    static let noHttpSource = "^\(auth)(?:localhost|(?:(?:\(domain))\\.)+\(domainRoot))\(port)\(hostTerminator)\(path)"
    static let mailtoSource = "^\(emailName)@\(hostStrict)"

    static func regex(_ pattern: String) -> Regex<AnyRegexOutput> {
        do { return try Regex(pattern).ignoresCase().matchingSemantics(.unicodeScalar) } catch {
            preconditionFailure("linkify-it pattern: \(error)")
        }
    }

    /// The compiled patterns. Regex is not Sendable (it compiles lazily into shared state): one
    /// set lives behind a mutex and matching runs inside the lock, only Sendable results leaving.
    static let compiled = Mutex(Patterns())

    struct Patterns {
        let schemaSearch = regex(schemaSearchSource)
        let linkNoIPFuzzy = regex(linkNoIPFuzzySource)
        let emailFuzzy = regex(emailFuzzySource)
        let http = regex(httpSource)
        let noHttp = regex(noHttpSource)
        let mailto = regex(mailtoSource)
    }

    /// UTF-16 text with String.Index lookups both ways.
    struct Text {
        let string: String
        let units: [UInt16]

        init(_ string: String) {
            self.string = string
            units = Array(string.utf16)
        }

        func index(_ offset: Int) -> String.Index { string.utf16.index(string.startIndex, offsetBy: offset) }
        func offset(_ index: String.Index) -> Int { string.utf16.distance(from: string.startIndex, to: index) }
        func substring(_ lo: Int, _ hi: Int) -> String { String(decoding: units[lo..<hi], as: UTF16.self) }
    }

    /// Length (UTF-16) of the anchored match of `re` in `text` from `pos` (a schema's `validate`).
    static func anchoredLength(_ re: Regex<AnyRegexOutput>, _ text: Text, from pos: Int) -> Int {
        let start = text.index(pos)
        guard let m = try? re.prefixMatch(in: text.string[start...]) else { return 0 }
        return text.offset(m.range.upperBound) - pos
    }

    static func validate(schema: String, _ text: Text, at pos: Int, _ re: Patterns) -> Int {
        switch schema.lowercased() {
        case "http:", "https:", "ftp:":
            return anchoredLength(re.http, text, from: pos)
        case "//":
            let n = anchoredLength(re.noHttp, text, from: pos)
            guard n > 0 else { return 0 }
            if pos >= 3 {
                let c = text.units[pos - 3]
                if c == 0x3A || c == 0x2F { return 0 }    // ':' or '/'
            }
            return n
        case "mailto:":
            return anchoredLength(re.mailto, text, from: pos)
        default:
            return 0
        }
    }

    /// `LinkifyIt.prototype.match` (fuzzyLink, fuzzyEmail, no fuzzyIP).
    public static func match(_ string: String) -> [Match] {
        guard !string.isEmpty else { return [] }
        return compiled.withLock { match(string, $0) }
    }

    static func match(_ string: String, _ re: borrowing Patterns) -> [Match] {
        let text = Text(string)
        struct Candidate { var schema: String; var index: Int; var lastIndex: Int }
        var schemed: [Candidate] = [], fuzzyLinks: [Candidate] = [], emails: [Candidate] = []
        /// (match start, end, group 1's end, group 2's range) in UTF-16 offsets.
        func spans(_ re: Regex<AnyRegexOutput>) -> [(Int, Int, Int, Range<Int>?)] {
            string.matches(of: re).map { m in
                let g1 = m.output[1].range.map { text.offset($0.upperBound) } ?? text.offset(m.range.lowerBound)
                let g2 = m.output.count > 2 ? m.output[2].range.map { text.offset($0.lowerBound)..<text.offset($0.upperBound) } : nil
                return (text.offset(m.range.lowerBound), text.offset(m.range.upperBound), g1, g2)
            }
        }
        // schema_search: exec loop; each validate starts at the end of the schema match.
        for (_, end, g1, g2) in spans(re.schemaSearch) {
            guard let g2 else { continue }
            let schema = text.substring(g2.lowerBound, g2.upperBound)
            let len = validate(schema: schema, text, at: end, re)
            if len > 0 { schemed.append(Candidate(schema: schema, index: g1, lastIndex: end + len)) }
        }
        for (_, end, g1, _) in spans(re.linkNoIPFuzzy) {
            fuzzyLinks.append(Candidate(schema: "", index: g1, lastIndex: end))
        }
        for (_, end, g1, _) in spans(re.emailFuzzy) {
            emails.append(Candidate(schema: "mailto:", index: g1, lastIndex: end))
        }
        func choose(_ a: Candidate?, _ b: Candidate?) -> Candidate? {
            guard let a else { return b }
            guard let b else { return a }
            if a.index != b.index { return a.index < b.index ? a : b }
            return a.lastIndex >= b.lastIndex ? a : b
        }
        var i = [0, 0, 0]
        var lastIndex = 0
        var result: [Match] = []
        while true {
            let c0 = i[0] < schemed.count ? schemed[i[0]] : nil
            let c1 = i[1] < emails.count ? emails[i[1]] : nil
            let c2 = i[2] < fuzzyLinks.count ? fuzzyLinks[i[2]] : nil
            guard let candidate = choose(choose(c0, c1), c2) else { break }
            if let c0, candidate.index == c0.index, candidate.lastIndex == c0.lastIndex, candidate.schema == c0.schema {
                i[0] += 1
            } else if let c1, candidate.index == c1.index, candidate.lastIndex == c1.lastIndex, candidate.schema == c1.schema {
                i[1] += 1
            } else {
                i[2] += 1
            }
            if candidate.index < lastIndex { continue }
            let raw = text.substring(candidate.index, candidate.lastIndex)
            var url = raw
            let schema = candidate.schema.lowercased()
            if schema.isEmpty { url = "http://" + url }
            if schema == "mailto:", !url.lowercased().hasPrefix("mailto:") { url = "mailto:" + url }
            result.append(Match(schema: schema, index: candidate.index, lastIndex: candidate.lastIndex, text: raw, url: url))
            lastIndex = candidate.lastIndex
        }
        return result
    }
}

/// ts/types/LinkPreview.std.ts
public enum LinkPreviewRules {
    /// `SUPPORTED_PROTOCOLS`: /^(http|https):/i
    public static func isSupportedProtocol(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.hasPrefix("http:") || lower.hasPrefix("https:")
    }

    /// `shouldLinkifyMessage`: no links in text with directional overrides.
    public static func shouldLinkifyMessage(_ message: String?) -> Bool {
        guard let message, !message.isEmpty else { return true }
        return !message.unicodeScalars.contains { (0x202C...0x202E).contains($0.value) }
    }

    public enum Sneaky: Sendable { case yes, maybe, no }

    /// `isLinkSneaky`
    public static func isLinkSneaky(_ href: String) -> Sneaky {
        if (href as NSString).length > 4096 { return .yes }
        if href.unicodeScalars.contains(where: { (0x2500...0x25FF).contains($0.value) }) { return .yes }
        guard let components = URLComponents(string: href), let scheme = components.scheme else { return .yes }
        if components.user != nil || components.password != nil { return .yes }
        guard let hostname = components.host?.lowercased(), !hostname.isEmpty else { return .yes }
        if (hostname as NSString).length > 2048 { return .yes }
        if hostname.contains("%") { return .yes }
        let labels = hostname.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count < 2 || labels.contains(where: \.isEmpty) { return .yes }
        let unicodeDomain = labels.map { Punycode.toUnicode(String($0)) }.joined(separator: ".")
        let withoutPeriods = unicodeDomain.replacingOccurrences(of: ".", with: "")
        let hasASCII = withoutPeriods.unicodeScalars.contains { (0x20...0x7F).contains($0.value) }
        let withoutASCII = withoutPeriods.unicodeScalars.filter { !(0x20...0x7F).contains($0.value) }
        if hasASCII && !withoutASCII.isEmpty { return .yes }
        let ns = href as NSString
        let searchFrom = min(ns.length, scheme.count + 1 + 4)
        let slash = ns.range(of: "/", range: NSRange(location: searchFrom, length: ns.length - searchFrom))
        let pathAndHash = slash.location == NSNotFound ? "" : ns.substring(from: slash.location)
        let valid = Set("%:/?#[]@!$&'()*+,;=ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        if !pathAndHash.allSatisfy({ valid.contains($0) }) { return .maybe }
        return .no
    }
}

/// RFC 3492 decoding of "xn--" labels (`domainToUnicode`).
public enum Punycode {
    static func toUnicode(_ label: String) -> String {
        guard label.lowercased().hasPrefix("xn--") else { return label }
        return decode(String(label.dropFirst(4))) ?? label
    }

    static func decode(_ input: String) -> String? {
        let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700
        var output: [UnicodeScalar] = []
        var basic = Substring(input)
        var rest = Substring("")
        if let dash = input.lastIndex(of: "-") {
            basic = input[..<dash]
            rest = input[input.index(after: dash)...]
            for ch in basic { guard let s = ch.unicodeScalars.first, s.isASCII else { return nil }; output.append(s) }
        } else {
            rest = Substring(input)
        }
        var n = 128, i = 0, bias = 72
        var chars = Array(rest.lowercased())
        var pos = 0
        func digit(_ c: Character) -> Int? {
            guard let v = c.asciiValue else { return nil }
            if v >= 97 && v <= 122 { return Int(v) - 97 }
            if v >= 48 && v <= 57 { return Int(v) - 48 + 26 }
            return nil
        }
        while pos < chars.count {
            let oldi = i
            var w = 1
            var k = base
            while true {
                guard pos < chars.count, let d = digit(chars[pos]) else { return nil }
                pos += 1
                i += d * w
                let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                if d < t { break }
                w *= base - t
                k += base
                if i > 0x10FFFF * 4 { return nil }
            }
            var delta = (i - oldi) / (oldi == 0 ? damp : 2)
            delta += delta / (output.count + 1)
            var kk = 0
            while delta > ((base - tMin) * tMax) / 2 { delta /= base - tMin; kk += base }
            bias = kk + (((base - tMin + 1) * delta) / (delta + skew))
            n += i / (output.count + 1)
            i %= output.count + 1
            guard let scalar = UnicodeScalar(n) else { return nil }
            output.insert(scalar, at: i)
            i += 1
        }
        chars.removeAll()
        return String(String.UnicodeScalarView(output))
    }
}
