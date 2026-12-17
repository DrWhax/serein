// Syllable scanners for the Indic, Khmer, Myanmar and USE shapers.
//
// HarfBuzz writes these as Ragel scanners (hb-ot-shaper-*-machine.rl): a list of regular
// patterns over shaper categories, matched longest-first at each position, ties going to the
// pattern listed first. Here the same grammars are compiled at first use into a DFA (Thompson
// construction, then subsets), so the scanner is a table walk with no recursion.
//
// Grammars ported from HarfBuzz (MIT licence, Copyright © 2011–2015 Google, Inc. and others).

/// A regular pattern over glyph categories (0–63).
indirect enum SyllablePattern: Sendable {
    case cats(UInt64)
    case seq([SyllablePattern])
    case alt([SyllablePattern])
    case star(SyllablePattern)
    case empty

    /// One glyph of any of these categories.
    static func any(_ c: UInt8...) -> Self { .cats(c.reduce(UInt64(0)) { $0 | 1 << UInt64($1) }) }
    static let anything = Self.cats(.max)

    var opt: Self { .alt([self, .empty]) }
    var plus: Self { .seq([self, .star(self)]) }
    static func + (a: Self, b: Self) -> Self { .seq([a, b]) }
    static func | (a: Self, b: Self) -> Self { .alt([a, b]) }
}

struct SyllableMachine: Sendable {
    private let transitions: [Int32]  // state * 64 + category → state, -1 dead
    private let accepting: [Int16]    // state → rule index, -1 none
    private let types: [UInt8]        // rule → syllable type

    /// `rules` in priority order: (pattern, syllable type).
    init(_ rules: [(SyllablePattern, UInt8)]) {
        // Thompson NFA: per node, epsilon edges and at most one labelled edge.
        var eps: [[Int]] = []
        var edge: [(mask: UInt64, to: Int)?] = []
        var finalRule: [Int] = []
        func node() -> Int {
            eps.append([])
            edge.append(nil)
            finalRule.append(-1)
            return eps.count - 1
        }
        func build(_ p: SyllablePattern) -> (Int, Int) {
            switch p {
            case .empty:
                let a = node()
                return (a, a)
            case .cats(let m):
                let a = node(), b = node()
                edge[a] = (m, b)
                return (a, b)
            case .seq(let parts):
                let a = node()
                var end = a
                for q in parts {
                    let (s, e) = build(q)
                    eps[end].append(s)
                    end = e
                }
                return (a, end)
            case .alt(let parts):
                let a = node(), b = node()
                for q in parts {
                    let (s, e) = build(q)
                    eps[a].append(s)
                    eps[e].append(b)
                }
                return (a, b)
            case .star(let q):
                let a = node(), b = node()
                let (s, e) = build(q)
                eps[a].append(s)
                eps[a].append(b)
                eps[e].append(s)
                eps[e].append(b)
                return (a, b)
            }
        }
        let start = node()
        for (i, rule) in rules.enumerated() {
            let (s, e) = build(rule.0)
            eps[start].append(s)
            finalRule[e] = i
        }

        func closure(_ set: [Int]) -> [Int] {
            var seen = Set(set)
            var stack = set
            while let n = stack.popLast() {
                for m in eps[n] where seen.insert(m).inserted { stack.append(m) }
            }
            return seen.sorted()
        }
        var states: [[Int]] = [closure([start])]
        var index: [[Int]: Int] = [states[0]: 0]
        var transitions: [Int32] = []
        var accepting: [Int16] = []
        var k = 0
        while k < states.count {
            let set = states[k]
            let rule = set.map { finalRule[$0] }.filter { $0 >= 0 }.min() ?? -1
            accepting.append(Int16(rule))
            for c in 0..<64 {
                let bit = UInt64(1) << UInt64(c)
                let next = set.compactMap { n in edge[n].flatMap { $0.mask & bit != 0 ? $0.to : nil } }
                if next.isEmpty {
                    transitions.append(-1)
                    continue
                }
                let target = closure(next)
                if let t = index[target] {
                    transitions.append(Int32(t))
                } else {
                    index[target] = states.count
                    transitions.append(Int32(states.count))
                    states.append(target)
                }
            }
            k += 1
        }
        self.transitions = transitions
        self.accepting = accepting
        types = rules.map(\.1)
    }

    /// Splits the buffer into syllables by category: each glyph's `syllable` becomes
    /// serial << 4 | type, serials cycling through 1…15. With `included`, only those glyph
    /// indices (ascending) are scanned, and each syllable also covers the glyphs skipped up to
    /// the next syllable's start (HarfBuzz's USE machine_index). Returns the types found.
    @discardableResult
    func find(_ buffer: inout ShapingBuffer, included: [Int]? = nil) -> Set<UInt8> {
        let n = buffer.items.count
        let index = included ?? Array(0..<n)
        let m = index.count
        var found: Set<UInt8> = []
        var serial: UInt8 = 1
        var p = 0
        while p < m {
            var state = 0
            var best = (length: 1, type: types.last ?? 0)
            var q = p
            while q < m {
                let c = Int(buffer.items[index[q]].shaperCategory & 63)
                let t = transitions[state * 64 + c]
                if t < 0 { break }
                state = Int(t)
                q += 1
                let rule = accepting[state]
                if rule >= 0 { best = (q - p, types[Int(rule)]) }
            }
            let end = p + best.length < m ? index[p + best.length] : n
            for i in index[p]..<end { buffer.items[i].syllable = serial << 4 | best.type }
            found.insert(best.type)
            serial = serial == 15 ? 1 : serial + 1
            p += best.length
        }
        return found
    }
}
