// The Unicode Bidirectional Algorithm (UAX #9, Unicode 16), rules P2–P3, X1–X10, W1–W7,
// N0–N2, I1–I2 per paragraph, and L1–L2 per line.
//
// Bounded by construction: embedding depth 125 (max_depth), bracket stack 63 (BD16), and
// every pass is linear in the paragraph apart from N0's context searches, which are linear in
// the isolating run sequence per bracket pair.
//
// Conformance: BidiCharacterTest.txt and BidiTest.txt (TypographyTests/BidiTests).

public enum BaseDirection: Sendable, Equatable {
    case leftToRight
    case rightToLeft
    /// First strong character (P2–P3), left-to-right when there is none.
    case auto
}

/// Embedding levels of a text: one paragraph per paragraph separator (B).
public struct BidiLevels: Sendable {
    public struct Paragraph: Sendable, Equatable {
        public let range: Range<Int>
        public let level: UInt8
    }
    public let paragraphs: [Paragraph]
    /// Resolved level of each character (rules up to I2). Characters removed by X9 (embedding
    /// controls, BN) carry the level of the character before them.
    public let levels: [UInt8]
    /// Characters removed by X9: zero-width, never displayed.
    public let removed: [Bool]
    /// Original Bidi_Class of each character (L1 needs them).
    public let classes: [BidiClass]

    /// Levels of the characters in `line` after L1: segment and paragraph separators, and
    /// whitespace or isolate controls before them or at the end of the line, return to the
    /// paragraph level.
    public func lineLevels(_ line: Range<Int>) -> [UInt8] {
        var out = Array(levels[line])
        guard !line.isEmpty else { return out }
        let paragraph = paragraphs.first { $0.range.contains(line.lowerBound) }?.level ?? 0
        var trailing = true  // inside a run that reaches a separator or the end of the line
        for i in line.reversed() {
            let c = classes[i]
            switch c {
            case .s, .b:
                out[i - line.lowerBound] = paragraph
                trailing = true
            case .ws, .fsi, .lri, .rli, .pdi:
                if trailing { out[i - line.lowerBound] = paragraph }
            default:
                if removed[i] {
                    if trailing { out[i - line.lowerBound] = paragraph }
                } else {
                    trailing = false
                }
            }
        }
        return out
    }

    /// L2: logical indices in visual order for one line's levels (highest level reversed first).
    /// `include` filters characters (typically: not removed by X9).
    public static func visualOrder(_ levels: [UInt8], include: (Int) -> Bool = { _ in true }) -> [Int] {
        var order = Array(levels.indices)
        guard let highest = levels.max() else { return [] }
        let lowestOdd = (levels.min() ?? 0) | 1
        if highest >= lowestOdd {
            var level = highest
            while level >= lowestOdd {
                var i = 0
                while i < order.count {
                    if levels[order[i]] >= level {
                        var j = i
                        while j < order.count && levels[order[j]] >= level { j += 1 }
                        order[i..<j].reverse()
                        i = j
                    } else {
                        i += 1
                    }
                }
                if level == 0 { break }
                level -= 1
            }
        }
        return order.filter(include)
    }
}

public enum Bidi {
    static let maxDepth: UInt8 = 125
    static let maxBracketPairs = 63

    /// Resolves the embedding levels of `text` (code points).
    public static func resolve(_ text: [UInt32], direction: BaseDirection = .auto) -> BidiLevels {
        resolve(classes: text.map { CharacterProperties($0).bidiClass }, text: text, direction: direction)
    }

    /// Resolves levels for Bidi_Class values; `text` supplies the code points bracket pairing
    /// (N0) needs, and may be nil when there are no brackets to pair.
    static func resolve(classes: [BidiClass], text: [UInt32]?, direction: BaseDirection) -> BidiLevels {
        var levels = [UInt8](repeating: 0, count: classes.count)
        var removed = [Bool](repeating: false, count: classes.count)
        var paragraphs: [BidiLevels.Paragraph] = []
        var start = 0
        while start < classes.count {
            var end = start
            while end < classes.count && classes[end] != .b { end += 1 }
            if end < classes.count { end += 1 }  // the separator belongs to its paragraph
            let level: UInt8
            switch direction {
            case .leftToRight: level = 0
            case .rightToLeft: level = 1
            case .auto: level = firstStrong(classes, start..<end) ?? 0
            }
            var p = ParagraphResolver(classes: classes, text: text, range: start..<end, level: level)
            p.run()
            for i in start..<end {
                levels[i] = p.levels[i - start]
                removed[i] = p.removed[i - start]
            }
            paragraphs.append(.init(range: start..<end, level: level))
            start = end
        }
        return BidiLevels(paragraphs: paragraphs, levels: levels, removed: removed, classes: classes)
    }

    /// P2–P3: the level of the first strong character outside isolates, if any.
    static func firstStrong(_ classes: [BidiClass], _ range: Range<Int>) -> UInt8? {
        var isolates = 0
        for i in range {
            switch classes[i] {
            case .lri, .rli, .fsi: isolates += 1
            case .pdi: if isolates > 0 { isolates -= 1 }
            case .l: if isolates == 0 { return 0 }
            case .r, .al: if isolates == 0 { return 1 }
            case .b: return nil
            default: break
            }
        }
        return nil
    }
}

/// One paragraph through X1–I2. Indices are relative to the paragraph.
struct ParagraphResolver {
    let original: [BidiClass]
    let codePoints: [UInt32]?
    let paragraphLevel: UInt8
    var types: [BidiClass]
    var levels: [UInt8]
    var removed: [Bool]
    /// BD9: the matching PDI of each isolate initiator, and whether each PDI is matched.
    var matchingPDI: [Int?]
    var matchedPDI: [Bool]

    init(classes: [BidiClass], text: [UInt32]?, range: Range<Int>, level: UInt8) {
        original = Array(classes[range])
        codePoints = text.map { Array($0[range]) }
        paragraphLevel = level
        types = original
        levels = [UInt8](repeating: level, count: range.count)
        removed = [Bool](repeating: false, count: range.count)
        matchingPDI = [Int?](repeating: nil, count: range.count)
        matchedPDI = [Bool](repeating: false, count: range.count)
        var open: [Int] = []
        for i in original.indices {
            switch original[i] {
            case .lri, .rli, .fsi: open.append(i)
            case .pdi:
                if let o = open.popLast() {
                    matchingPDI[o] = i
                    matchedPDI[i] = true
                }
            default: break
            }
        }
    }

    var count: Int { original.count }

    mutating func run() {
        explicitLevels()
        for sequence in isolatingRunSequences() {
            resolve(sequence)
        }
        // Removed characters take the level before them, so they never split a run.
        var last = paragraphLevel
        for i in 0..<count {
            if removed[i] { levels[i] = last } else { last = levels[i] }
        }
    }

    // MARK: X1–X9

    struct Status {
        var level: UInt8
        var override: BidiClass?
        var isolate: Bool
    }

    mutating func explicitLevels() {
        var stack = [Status(level: paragraphLevel, override: nil, isolate: false)]
        var overflowIsolates = 0, overflowEmbeddings = 0, validIsolates = 0
        func next(_ level: UInt8, rtl: Bool) -> UInt8 { rtl ? (level + 1) | 1 : (level + 2) & ~1 }
        for i in 0..<count {
            let top = stack[stack.count - 1]
            let t = original[i]
            switch t {
            case .rle, .lre, .rlo, .lro:
                levels[i] = top.level
                removed[i] = true
                let level = next(top.level, rtl: t == .rle || t == .rlo)
                if level <= Bidi.maxDepth && overflowIsolates == 0 && overflowEmbeddings == 0 {
                    stack.append(Status(level: level, override: t == .rlo ? .r : t == .lro ? .l : nil, isolate: false))
                } else if overflowIsolates == 0 {
                    overflowEmbeddings += 1
                }
            case .rli, .lri, .fsi:
                levels[i] = top.level
                if let o = top.override { types[i] = o }
                var rtl = t == .rli
                if t == .fsi {
                    rtl = Bidi.firstStrong(original, (i + 1)..<(matchingPDI[i] ?? count)) == 1
                }
                let level = next(top.level, rtl: rtl)
                if level <= Bidi.maxDepth && overflowIsolates == 0 && overflowEmbeddings == 0 {
                    validIsolates += 1
                    stack.append(Status(level: level, override: nil, isolate: true))
                } else {
                    overflowIsolates += 1
                }
            case .pdi:
                if overflowIsolates > 0 {
                    overflowIsolates -= 1
                } else if validIsolates > 0 {
                    overflowEmbeddings = 0
                    while stack.count > 1 && !stack[stack.count - 1].isolate { stack.removeLast() }
                    if stack.count > 1 { stack.removeLast() }
                    validIsolates -= 1
                }
                let now = stack[stack.count - 1]
                levels[i] = now.level
                if let o = now.override { types[i] = o }
            case .pdf:
                levels[i] = top.level
                removed[i] = true
                if overflowIsolates > 0 {
                } else if overflowEmbeddings > 0 {
                    overflowEmbeddings -= 1
                } else if !top.isolate && stack.count >= 2 {
                    stack.removeLast()
                }
            case .b:
                levels[i] = paragraphLevel
            case .bn:
                levels[i] = top.level
                removed[i] = true
            default:
                levels[i] = top.level
                if let o = top.override { types[i] = o }
            }
        }
    }

    // MARK: X10

    struct Sequence {
        var indices: [Int]
        var sos: BidiClass
        var eos: BidiClass
        var level: UInt8
    }

    func isolatingRunSequences() -> [Sequence] {
        // Level runs over the characters X9 keeps.
        var runs: [[Int]] = []
        var runOf = [Int](repeating: -1, count: count)
        for i in 0..<count where !removed[i] {
            if let last = runs.last?.last, levels[last] == levels[i] {
                runs[runs.count - 1].append(i)
            } else {
                runs.append([i])
            }
            runOf[i] = runs.count - 1
        }
        var sequences: [Sequence] = []
        for run in runs {
            let first = run[0]
            if original[first] == .pdi && matchedPDI[first] { continue }  // continues an isolate's sequence
            var indices = run
            while let last = indices.last, [.lri, .rli, .fsi].contains(original[last]), let pdi = matchingPDI[last], runOf[pdi] >= 0 {
                indices += runs[runOf[pdi]]
            }
            let level = levels[indices[0]]
            var before = paragraphLevel
            if let p = (0..<indices[0]).last(where: { !removed[$0] }) { before = levels[p] }
            var after = paragraphLevel
            let last = indices[indices.count - 1]
            if ![.lri, .rli, .fsi].contains(original[last]) {
                if let n = ((last + 1)..<count).first(where: { !removed[$0] }) { after = levels[n] }
            }
            let sos: BidiClass = max(level, before) & 1 == 1 ? .r : .l
            let eos: BidiClass = max(levels[last], after) & 1 == 1 ? .r : .l
            sequences.append(Sequence(indices: indices, sos: sos, eos: eos, level: level))
        }
        return sequences
    }

    // MARK: W1–I2

    mutating func resolve(_ s: Sequence) {
        let x = s.indices
        let n = x.count
        func isIsolateControl(_ t: BidiClass) -> Bool { t == .lri || t == .rli || t == .fsi || t == .pdi }

        // W1
        for k in 0..<n where types[x[k]] == .nsm {
            if k == 0 {
                types[x[k]] = s.sos
            } else {
                let p = types[x[k - 1]]
                types[x[k]] = isIsolateControl(p) ? .on : p
            }
        }
        // W2, W3
        var strong = s.sos
        for k in 0..<n {
            switch types[x[k]] {
            case .l, .r: strong = types[x[k]]
            case .al: strong = .al; types[x[k]] = .r
            case .en: if strong == .al { types[x[k]] = .an }
            default: break
            }
        }
        // W4
        if n >= 3 {
            for k in 1..<(n - 1) {
                let t = types[x[k]], p = types[x[k - 1]], q = types[x[k + 1]]
                if t == .es && p == .en && q == .en {
                    types[x[k]] = .en
                } else if t == .cs && p == .en && q == .en {
                    types[x[k]] = .en
                } else if t == .cs && p == .an && q == .an {
                    types[x[k]] = .an
                }
            }
        }
        // W5
        var k = 0
        while k < n {
            guard types[x[k]] == .et else { k += 1; continue }
            var end = k
            while end < n && types[x[end]] == .et { end += 1 }
            if (k > 0 && types[x[k - 1]] == .en) || (end < n && types[x[end]] == .en) {
                for j in k..<end { types[x[j]] = .en }
            }
            k = end
        }
        // W6
        for k in 0..<n where [.es, .et, .cs].contains(types[x[k]]) { types[x[k]] = .on }
        // W7
        strong = s.sos
        for k in 0..<n {
            switch types[x[k]] {
            case .l, .r: strong = types[x[k]]
            case .en: if strong == .l { types[x[k]] = .l }
            default: break
            }
        }

        let embedding: BidiClass = s.level & 1 == 1 ? .r : .l
        pairBrackets(s, embedding: embedding)

        // N1, N2
        func strongDirection(_ t: BidiClass) -> BidiClass? {
            switch t {
            case .l: return .l
            case .r, .en, .an: return .r
            default: return nil
            }
        }
        func isNeutral(_ t: BidiClass) -> Bool {
            switch t {
            case .b, .s, .ws, .on, .lri, .rli, .fsi, .pdi: return true
            default: return false
            }
        }
        k = 0
        while k < n {
            guard isNeutral(types[x[k]]) else { k += 1; continue }
            var end = k
            while end < n && isNeutral(types[x[end]]) { end += 1 }
            let leading = k == 0 ? s.sos : strongDirection(types[x[k - 1]]) ?? embedding
            let trailing = end == n ? s.eos : strongDirection(types[x[end]]) ?? embedding
            let resolved = leading == trailing ? leading : embedding
            for j in k..<end { types[x[j]] = resolved }
            k = end
        }

        // I1, I2
        for i in x {
            let t = types[i]
            if levels[i] & 1 == 0 {
                if t == .r { levels[i] += 1 } else if t == .an || t == .en { levels[i] += 2 }
            } else if t == .l || t == .en || t == .an {
                levels[i] += 1
            }
        }
    }

    /// N0: paired brackets take the embedding direction, or the opposite one when their content
    /// and context both have it.
    mutating func pairBrackets(_ s: Sequence, embedding: BidiClass) {
        guard let text = codePoints else { return }
        let x = s.indices
        func canonical(_ c: UInt32) -> UInt32 { c == 0x2329 ? 0x3008 : c == 0x232A ? 0x3009 : c }
        var stack: [(pair: UInt32, position: Int)] = []
        var pairs: [(Int, Int)] = []
        scan: for k in x.indices where types[x[k]] == .on {
            guard let b = Unicode.Scalar(text[x[k]])?.pairedBracket else { continue }
            if b.isOpening {
                if stack.count == Bidi.maxBracketPairs { break scan }
                stack.append((canonical(b.pair), k))
            } else {
                let c = canonical(text[x[k]])
                if let j = stack.lastIndex(where: { $0.pair == c }) {
                    pairs.append((stack[j].position, k))
                    stack.removeSubrange(j...)
                }
            }
        }
        pairs.sort { $0.0 < $1.0 }
        let opposite: BidiClass = embedding == .l ? .r : .l
        func strong(_ t: BidiClass) -> BidiClass? {
            switch t {
            case .l: return .l
            case .r, .en, .an: return .r
            default: return nil
            }
        }
        for (o, c) in pairs {
            var foundEmbedding = false, foundOpposite = false
            for k in (o + 1)..<c {
                if let d = strong(types[x[k]]) {
                    if d == embedding { foundEmbedding = true; break }
                    foundOpposite = true
                }
            }
            var resolved: BidiClass?
            if foundEmbedding {
                resolved = embedding
            } else if foundOpposite {
                var context = s.sos
                for k in stride(from: o - 1, through: 0, by: -1) {
                    if let d = strong(types[x[k]]) { context = d; break }
                }
                resolved = context == opposite ? opposite : embedding
            }
            guard let r = resolved else { continue }
            for b in [o, c] {
                types[x[b]] = r
                var k = b + 1
                while k < x.count && original[x[k]] == .nsm {
                    types[x[k]] = r
                    k += 1
                }
            }
        }
    }
}
