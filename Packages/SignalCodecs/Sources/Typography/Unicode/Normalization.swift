// Unicode canonical decomposition and composition for shaping normalisation
// (Shaping/Normalize.swift applies HarfBuzz's algorithm with these).
enum Normalizer {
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
