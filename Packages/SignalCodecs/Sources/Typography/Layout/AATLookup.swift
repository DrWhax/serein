// AAT lookup tables: the glyph → value maps that `morx` class tables, substitutions and
// `kerx` class tables are built on.
//
//   lookup        := format:u16 body
//   format 0      := value{numGlyphs}
//   format 2      := binSrchHeader segment{nUnits}         segment := last:u16 first:u16 value
//   format 4      := binSrchHeader segmentArray{nUnits}    segmentArray := last:u16 first:u16 values:Offset16
//                    (values: value{last - first + 1}, from the start of the lookup)
//   format 6      := binSrchHeader single{nUnits}          single := glyph:u16 value
//   format 8      := firstGlyph:u16 glyphCount:u16 value{glyphCount}
//   format 10     := valueSize:u16 firstGlyph:u16 glyphCount:u16 (u8{valueSize}){glyphCount}
//   binSrchHeader := unitSize:u16 nUnits:u16 searchRange:u16 entrySelector:u16 rangeShift:u16
//
// Units are `unitSize` bytes apart; a last unit made only of 0xFFFF words ends the search and
// is not counted. A value is u16 or u32, as the caller says. Values are read on demand: a
// lookup is never copied, so a font's lookups cost nothing until text uses them.
//
// Ported from HarfBuzz 15.2 (hb-aat-layout-common.hh, hb-open-type.hh; MIT licence).

import CodecCore

struct AATLookup: Sendable {
    enum ValueSize: Int, Sendable { case u16 = 2, u32 = 4 }

    private enum Format: Sendable {
        case simpleArray(count: Int)
        case segmentSingle(units: Int, unitSize: Int)
        case segmentArray(units: Int, unitSize: Int)
        case single(units: Int, unitSize: Int)
        case trimmedArray(first: Int, count: Int)
        case extendedTrimmedArray(valueSize: Int, first: Int, count: Int)
        case none
    }

    private let data: FontData
    private let format: Format
    private let valueSize: ValueSize

    /// `data` starts at the lookup. Formats other than 0, 2, 4, 6, 8 and 10 match no glyph.
    init(_ data: FontData, valueSize: ValueSize, numGlyphs: Int) throws(ParseFailure) {
        self.data = data
        self.valueSize = valueSize
        let size = valueSize.rawValue
        switch try data.u16(0, "lookup.format") {
        case 0:
            guard data.count >= 2 + numGlyphs * size else { throw data.fail(0, "lookup.format0", .invalid("short value array")) }
            format = .simpleArray(count: numGlyphs)
        case 2:
            let (units, unitSize) = try Self.binarySearchHeader(data, minUnit: 4 + size)
            format = .segmentSingle(units: units, unitSize: unitSize)
        case 4:
            let (units, unitSize) = try Self.binarySearchHeader(data, minUnit: 6)
            format = .segmentArray(units: units, unitSize: unitSize)
        case 6:
            let (units, unitSize) = try Self.binarySearchHeader(data, minUnit: 2 + size)
            format = .single(units: units, unitSize: unitSize)
        case 8:
            let first = Int(try data.u16(2, "lookup.firstGlyph")), count = Int(try data.u16(4, "lookup.glyphCount"))
            guard data.count >= 6 + count * size else { throw data.fail(6, "lookup.format8", .invalid("short value array")) }
            format = .trimmedArray(first: first, count: count)
        case 10:
            let valueSize = Int(try data.u16(2, "lookup.valueSize"))
            let first = Int(try data.u16(4, "lookup.firstGlyph")), count = Int(try data.u16(6, "lookup.glyphCount"))
            guard data.count >= 8 + count * valueSize else { throw data.fail(8, "lookup.format10", .invalid("short value array")) }
            format = .extendedTrimmedArray(valueSize: valueSize, first: first, count: count)
        default:
            format = .none
        }
    }

    /// VarSizedBinSearchArrayOf: the unit count, less a final 0xFFFF terminator.
    private static func binarySearchHeader(_ d: FontData, minUnit: Int) throws(ParseFailure) -> (Int, Int) {
        let unitSize = Int(try d.u16(2, "lookup.unitSize"))
        var units = Int(try d.u16(4, "lookup.nUnits"))
        guard unitSize >= minUnit, d.count >= 12 + units * unitSize else { throw d.fail(2, "lookup.binSrchHeader", .invalid("bad unit size or count")) }
        if units > 0 {
            let last = 12 + (units - 1) * unitSize
            var terminator = true
            for w in 0..<(unitSize / 2) where try d.u16(last + w * 2, "lookup.terminator") != 0xFFFF {
                terminator = false
                break
            }
            if terminator { units -= 1 }
        }
        return (units, unitSize)
    }

    private func read(_ at: Int) -> UInt32? {
        switch valueSize {
        case .u16: return (try? data.u16(at, "lookup.value")).map(UInt32.init)
        case .u32: return try? data.u32(at, "lookup.value")
        }
    }

    /// hb_bsearch over units: `cmp` < 0 when the glyph sorts before the unit.
    private func search(_ units: Int, _ unitSize: Int, _ cmp: (Int) -> Int?) -> Int? {
        var lo = 0, hi = units - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            guard let c = cmp(12 + mid * unitSize) else { return nil }
            if c < 0 { hi = mid - 1 } else if c > 0 { lo = mid + 1 } else { return 12 + mid * unitSize }
        }
        return nil
    }

    private func segment(_ glyph: Int, _ units: Int, _ unitSize: Int) -> Int? {
        search(units, unitSize) { at in
            guard let last = try? data.u16(at, "lookup.last"), let first = try? data.u16(at + 2, "lookup.first") else { return nil }
            return glyph < Int(first) ? -1 : glyph > Int(last) ? 1 : 0
        }
    }

    /// Lookup::get_value: nil when the glyph is not covered (format 10 never answers here).
    func value(_ glyph: Int, numGlyphs: Int) -> UInt32? {
        let size = valueSize.rawValue
        switch format {
        case .simpleArray(let count):
            guard glyph < numGlyphs, glyph < count else { return nil }
            return read(2 + glyph * size)
        case .segmentSingle(let units, let unitSize):
            return segment(glyph, units, unitSize).flatMap { read($0 + 4) }
        case .segmentArray(let units, let unitSize):
            guard let at = segment(glyph, units, unitSize),
                  let first = try? data.u16(at + 2, "lookup.first"),
                  let offset = try? data.u16(at + 4, "lookup.valuesOffset") else { return nil }
            return read(Int(offset) + (glyph - Int(first)) * size)
        case .single(let units, let unitSize):
            let at = search(units, unitSize) { at in
                guard let g = try? data.u16(at, "lookup.glyph") else { return nil }
                return glyph < Int(g) ? -1 : glyph > Int(g) ? 1 : 0
            }
            return at.flatMap { read($0 + 2) }
        case .trimmedArray(let first, let count):
            guard glyph >= first, glyph - first < count else { return nil }
            return read(6 + (glyph - first) * size)
        case .extendedTrimmedArray, .none:
            return nil
        }
    }

    /// Lookup::get_value_or_null: as `value`, with format 10 too, and 0 when not covered.
    func valueOrZero(_ glyph: Int, numGlyphs: Int) -> UInt32 {
        guard case .extendedTrimmedArray(let valueSize, let first, let count) = format else {
            return value(glyph, numGlyphs: numGlyphs) ?? 0
        }
        guard glyph >= first, glyph - first < count else { return 0 }
        var v: UInt32 = 0
        let at = 8 + (glyph - first) * valueSize
        for k in 0..<valueSize {
            guard let b = try? data.u8(at + k, "lookup.value") else { return 0 }
            v = v << 8 | UInt32(b)
        }
        return self.valueSize == .u16 ? v & 0xFFFF : v
    }
}
