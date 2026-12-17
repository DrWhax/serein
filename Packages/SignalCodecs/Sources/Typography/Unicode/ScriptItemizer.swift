// Script itemization: splits text into runs of one script for shaping.
//
// Common and Inherited characters join the run around them; characters with several
// Script_Extensions stay in the current run when it is one of them; a closing bracket takes
// the script of its opening bracket (so "(שלום)" is one Hebrew run and the brackets mirror
// with it). A run that starts with Common characters takes the first real script that
// follows. This is the approach of Chromium's ScriptRunIterator and Pango.

public struct ScriptRun: Sendable, Equatable {
    public let range: Range<Int>
    public let script: Script
}

public enum ScriptItemizer {
    static let maxBracketDepth = 64

    public static func runs(_ text: [UInt32]) -> [ScriptRun] {
        var runs: [ScriptRun] = []
        var start = 0
        var current = Script.zyyy
        var brackets: [(pair: UInt32, script: Script)] = []
        // Brackets opened while the run's script was still Common (resolved later).
        for i in text.indices {
            guard let scalar = Unicode.Scalar(text[i]) else { continue }
            var script = CharacterProperties(scalar).script
            var fromBracket = false
            if let b = scalar.pairedBracket {
                if b.isOpening {
                    if brackets.count == maxBracketDepth { brackets.removeFirst() }
                    brackets.append((b.pair, current))
                } else {
                    let c = text[i] == 0x232A ? 0x3009 : text[i]
                    if let j = brackets.lastIndex(where: { $0.pair == c || ($0.pair == 0x232A && c == 0x3009) }) {
                        script = brackets[j].script
                        fromBracket = script != .zyyy
                        brackets.removeSubrange(j...)
                    }
                }
            }
            if !fromBracket {
                if script == .zinh || script == .zyyy {
                    script = current
                } else if current != .zyyy {
                    let ext = scalar.scriptExtensions
                    if ext.count > 1 && ext.contains(current) { script = current }
                }
            }
            if script == .zinh { script = current }
            if script != current {
                if current == .zyyy {
                    // The run so far was all Common: it takes this script, and so do the
                    // brackets opened in it.
                    current = script
                    for j in brackets.indices where brackets[j].script == .zyyy { brackets[j].script = script }
                } else if script != .zyyy {
                    runs.append(ScriptRun(range: start..<i, script: current))
                    start = i
                    current = script
                }
            }
        }
        if start < text.count { runs.append(ScriptRun(range: start..<text.count, script: current)) }
        return runs
    }
}

extension Script {
    /// OpenType script tags to try, most specific first ('dev3', 'dev2', 'deva' for
    /// Devanagari), as HarfBuzz does. Common and Unknown use 'DFLT'.
    public var openTypeTags: [FontTag] {
        let code = "\(self)"
        switch self {
        case .zyyy, .zinh, .zzzz: return [FontTag("DFLT")]
        case .hira: return [FontTag("kana")]
        case .laoo: return [FontTag("lao ")]
        case .yiii: return [FontTag("yi  ")]
        case .nkoo: return [FontTag("nko ")]
        case .vaii: return [FontTag("vai ")]
        default: break
        }
        let indic: [Script: String] = [.deva: "dev", .beng: "bng", .guru: "gur", .gujr: "gjr", .orya: "ory",
                                       .taml: "tml", .telu: "tel", .knda: "knd", .mlym: "mlm"]
        if let base = indic[self] { return [FontTag(base + "3"), FontTag(base + "2"), FontTag(code)] }
        if self == .mymr { return [FontTag("mym2"), FontTag("mymr")] }
        return [FontTag(code)]
    }

    /// Scripts written right to left by default.
    public var isRightToLeft: Bool {
        switch self {
        case .arab, .hebr, .syrc, .thaa, .nkoo, .samr, .mand, .mend, .adlm, .rohg, .yezi, .avst, .armi,
             .phnx, .prti, .phli, .phlp, .khar, .lydi, .mani, .nbat, .narb, .sarb, .palm, .hatr, .hung,
             .sogd, .sogo, .elym, .chrs, .ougr, .cprt, .orkh, .gara:
            return true
        default:
            return false
        }
    }
}
