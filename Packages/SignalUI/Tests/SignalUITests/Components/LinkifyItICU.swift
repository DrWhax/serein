// The ICU (NSRegularExpression) linkify-it that SignalText used before Swift Regex, kept as a
// differential oracle: it matched linkify-it 5.0.2 on Fixtures/linkify-oracle.json.

import Foundation

enum LinkifyItICU {
    struct Match: Sendable, Hashable {
        var schema: String
        var index: Int
        var lastIndex: Int
        var text: String
        var url: String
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

    static func regex(_ pattern: String) -> NSRegularExpression {
        do { return try NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) } catch {
            preconditionFailure("linkify-it pattern: \(error)")
        }
    }

    static let schemaSearch = regex(schemaSearchSource)
    static let linkNoIPFuzzy = regex(linkNoIPFuzzySource)
    static let emailFuzzy = regex(emailFuzzySource)
    static let http = regex(httpSource)
    static let noHttp = regex(noHttpSource)
    static let mailto = regex(mailtoSource)

    /// Length of the anchored match of `re` in `text` from `pos` (a schema's `validate`).
    static func anchoredLength(_ re: NSRegularExpression, _ text: NSString, from pos: Int) -> Int {
        let range = NSRange(location: pos, length: text.length - pos)
        guard let m = re.firstMatch(in: text as String, options: [.anchored, .withTransparentBounds], range: range) else { return 0 }
        return m.range.length
    }

    static func validate(schema: String, _ text: NSString, at pos: Int) -> Int {
        switch schema.lowercased() {
        case "http:", "https:", "ftp:":
            return anchoredLength(http, text, from: pos)
        case "//":
            let n = anchoredLength(noHttp, text, from: pos)
            guard n > 0 else { return 0 }
            if pos >= 3 {
                let c = text.character(at: pos - 3)
                if c == 0x3A || c == 0x2F { return 0 }    // ':' or '/'
            }
            return n
        case "mailto:":
            return anchoredLength(mailto, text, from: pos)
        default:
            return 0
        }
    }

    /// `LinkifyIt.prototype.match` (fuzzyLink, fuzzyEmail, no fuzzyIP).
    static func match(_ string: String) -> [Match] {
        let text = string as NSString
        guard text.length > 0 else { return [] }
        let all = NSRange(location: 0, length: text.length)
        struct Candidate { var schema: String; var index: Int; var lastIndex: Int }
        var schemed: [Candidate] = [], fuzzyLinks: [Candidate] = [], emails: [Candidate] = []
        // schema_search: exec loop; each validate starts at the end of the schema match.
        for m in schemaSearch.matches(in: string, range: all) {
            let schema = text.substring(with: m.range(at: 2))
            let end = m.range.location + m.range.length
            let len = validate(schema: schema, text, at: end)
            if len > 0 { schemed.append(Candidate(schema: schema, index: m.range.location + m.range(at: 1).length, lastIndex: end + len)) }
        }
        for m in linkNoIPFuzzy.matches(in: string, range: all) {
            fuzzyLinks.append(Candidate(schema: "", index: m.range.location + m.range(at: 1).length, lastIndex: m.range.location + m.range.length))
        }
        for m in emailFuzzy.matches(in: string, range: all) {
            emails.append(Candidate(schema: "mailto:", index: m.range.location + m.range(at: 1).length, lastIndex: m.range.location + m.range.length))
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
            let raw = text.substring(with: NSRange(location: candidate.index, length: candidate.lastIndex - candidate.index))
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

