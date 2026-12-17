// HarfBuzz's shaping normalisation (hb-ot-shape-normalize.cc, mode "composed diacritics"):
// not plain NFC/NFD, but what the font can render.
//   1. decompose: a lone character the font has stays; otherwise (and for every character of
//      a base+marks cluster) it is decomposed as far as the font has the pieces;
//   2. reorder runs of marks by canonical combining class (stable, runs of at most 32);
//   3. recompose a mark with its starter when unblocked and the font has the composite.

enum Normalizer {
    struct Char {
        var scalar: UInt32
        var cluster: Int
    }

    static let maxCombiningMarks = 32

    static func normalize(_ input: [Char], has: (UInt32) -> Bool) -> [Char] {
        // Round 1: decompose, cluster by cluster (a base and the marks after it).
        var decomposed: [Char] = []
        decomposed.reserveCapacity(input.count)
        var i = 0
        while i < input.count {
            var end = i + 1
            while end < input.count, isMark(input[end].scalar) { end += 1 }
            let shortest = end - i == 1
            for k in i..<end { decomposeCurrent(input[k], shortest: shortest, has: has, into: &decomposed) }
            i = end
        }

        // Round 2: canonical ordering of mark runs.
        var k = 0
        while k < decomposed.count {
            guard ccc(decomposed[k].scalar) != 0 else { k += 1; continue }
            var end = k + 1
            while end < decomposed.count, ccc(decomposed[end].scalar) != 0 { end += 1 }
            if end - k <= maxCombiningMarks {
                let sorted = decomposed[k..<end].enumerated().sorted {
                    let a = ccc($0.element.scalar), b = ccc($1.element.scalar)
                    return a != b ? a < b : $0.offset < $1.offset
                }.map(\.element)
                decomposed.replaceSubrange(k..<end, with: sorted)
            }
            k = end
        }

        // Round 3: recompose.
        guard decomposed.contains(where: { isMark($0.scalar) }) else { return decomposed }
        var out: [Char] = []
        out.reserveCapacity(decomposed.count)
        var starter = 0
        for (index, c) in decomposed.enumerated() {
            if index > 0, isMark(c.scalar), starter < out.count,
               starter == out.count - 1 || ccc(out[out.count - 1].scalar) < ccc(c.scalar),
               let composed = compose(out[starter].scalar, c.scalar), has(composed) {
                let cluster = min(out[starter].cluster, c.cluster)
                for m in starter..<out.count { out[m].cluster = cluster }
                out[starter].scalar = composed
                continue
            }
            out.append(c)
            if ccc(c.scalar) == 0 { starter = out.count - 1 }
        }
        return out
    }

    private static func decomposeCurrent(_ c: Char, shortest: Bool, has: (UInt32) -> Bool, into out: inout [Char]) {
        if shortest && has(c.scalar) {
            out.append(c)
            return
        }
        var pieces: [UInt32] = []
        if decompose(c.scalar, shortest: shortest, has: has, into: &pieces) {
            for p in pieces { out.append(Char(scalar: p, cluster: c.cluster)) }
            return
        }
        out.append(c)
    }

    /// One HarfBuzz decompose() step, recursing into the first piece.
    private static func decompose(_ ab: UInt32, shortest: Bool, has: (UInt32) -> Bool, into out: inout [UInt32]) -> Bool {
        guard let (a, b) = decomposition(ab) else { return false }
        if b != 0 && !has(b) { return false }
        let hasA = has(a)
        if shortest && hasA {
            out.append(a)
            if b != 0 { out.append(b) }
            return true
        }
        var inner: [UInt32] = []
        if decompose(a, shortest: shortest, has: has, into: &inner) {
            out.append(contentsOf: inner)
            if b != 0 { out.append(b) }
            return true
        }
        if hasA {
            out.append(a)
            if b != 0 { out.append(b) }
            return true
        }
        return false
    }

    static func isMark(_ u: UInt32) -> Bool {
        guard let s = Unicode.Scalar(u) else { return false }
        let c = s.properties.generalCategory
        return c == .nonspacingMark || c == .spacingMark || c == .enclosingMark
    }

    static func ccc(_ u: UInt32) -> UInt8 {
        Unicode.Scalar(u).map { $0.properties.canonicalCombiningClass.rawValue } ?? 0
    }

    // MARK: tables

    static let hangulSBase: UInt32 = 0xAC00, hangulLBase: UInt32 = 0x1100, hangulVBase: UInt32 = 0x1161, hangulTBase: UInt32 = 0x11A7
    static let hangulLCount: UInt32 = 19, hangulVCount: UInt32 = 21, hangulTCount: UInt32 = 28
    static let hangulNCount = hangulVCount * hangulTCount, hangulSCount = hangulLCount * hangulNCount

    static func decomposition(_ u: UInt32) -> (UInt32, UInt32)? {
        if u >= hangulSBase && u < hangulSBase + hangulSCount {
            let s = u - hangulSBase
            if s % hangulTCount != 0 { return (u - s % hangulTCount, hangulTBase + s % hangulTCount) }
            return (hangulLBase + s / hangulNCount, hangulVBase + (s % hangulNCount) / hangulTCount)
        }
        let t = UnicodeTables.decompositions
        var lo = 0, hi = t.count / 3 - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let v = t[3 * mid]
            if v == u { return (t[3 * mid + 1], t[3 * mid + 2]) }
            if v < u { lo = mid + 1 } else { hi = mid - 1 }
        }
        return nil
    }

    static func compose(_ a: UInt32, _ b: UInt32) -> UInt32? {
        if a >= hangulLBase && a < hangulLBase + hangulLCount && b >= hangulVBase && b < hangulVBase + hangulVCount {
            return hangulSBase + ((a - hangulLBase) * hangulVCount + (b - hangulVBase)) * hangulTCount
        }
        if a >= hangulSBase && a < hangulSBase + hangulSCount && (a - hangulSBase) % hangulTCount == 0
            && b > hangulTBase && b < hangulTBase + hangulTCount {
            return a + (b - hangulTBase)
        }
        let t = UnicodeTables.compositions
        var lo = 0, hi = t.count / 3 - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let x = t[3 * mid], y = t[3 * mid + 1]
            if x == a && y == b { return t[3 * mid + 2] }
            if x < a || (x == a && y < b) { lo = mid + 1 } else { hi = mid - 1 }
        }
        return nil
    }
}
