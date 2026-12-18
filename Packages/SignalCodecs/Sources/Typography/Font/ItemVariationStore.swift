// Item variation stores: OpenType's shared delta format, used by HVAR, MVAR, CFF2 and GDEF.
// Also the delta-set index maps that point into them, and the two metrics tables built on
// them, HVAR and MVAR.
//
//   ItemVariationStore := format:u16(=1) variationRegionListOffset:Offset32
//                         itemVariationDataCount:u16 itemVariationDataOffsets:Offset32{count}
//     VariationRegionList := axisCount:u16 regionCount:u16
//                            ((start:F2Dot14 peak:F2Dot14 end:F2Dot14){axisCount}){regionCount}
//     ItemVariationData := itemCount:u16 wordDeltaCount:u16 regionIndexCount:u16
//                          regionIndexes:u16{regionIndexCount} deltaSet{itemCount}
//       deltaSet := (wordDeltaCount & 0x7FFF) wide deltas (i32 when bit 15 is set, else i16),
//                   then the rest narrow (i16 when bit 15 is set, else i8)
//   DeltaSetIndexMap := format:u8(0|1) entryFormat:u8 mapCount:(u16 for format 0, else u32)
//                       entry{mapCount}
//     entry := ((entryFormat >> 4) & 3) + 1 bytes: outer << ((entryFormat & 0xF) + 1) | inner
//   HVAR := majorVersion:u16(=1) minorVersion:u16 itemVariationStoreOffset:Offset32
//           advanceWidthMappingOffset:Offset32 lsbMappingOffset:Offset32 rsbMappingOffset:Offset32
//   MVAR := majorVersion:u16(=1) minorVersion:u16 reserved:u16 valueRecordSize:u16
//           valueRecordCount:u16 itemVariationStoreOffset:Offset16
//           (valueTag:Tag deltaSetOuterIndex:u16 deltaSetInnerIndex:u16 ...){valueRecordCount}
//
// The arithmetic follows HarfBuzz: F2Dot14 coordinates as integers, and float region scalars
// and sums.

import CodecCore

struct ItemVariationStore: Sendable {
    struct RegionAxis: Sendable {
        let start: Int32
        let peak: Int32
        let end: Int32

        /// HarfBuzz's VarRegionAxis::evaluate, its sanity fallbacks included.
        func evaluate(_ coord: Int32) -> Float {
            if peak == 0 || coord == peak { return 1 }
            if coord == 0 { return 0 }
            if start > peak || peak > end { return 1 }
            if start < 0 && end > 0 { return 1 }
            if coord <= start || end <= coord { return 0 }
            return coord < peak ? Float(coord - start) / Float(peak - start) : Float(end - coord) / Float(end - peak)
        }
    }

    struct ItemData: Sendable {
        let itemCount: Int
        let regionIndexes: [Int]
        /// Row-major: itemCount rows of regionIndexes.count deltas.
        let deltas: [Int32]
    }

    /// The index for "no variation" (VariationIndex tables, MVAR).
    static let noVariation: UInt32 = 0xFFFF_FFFF

    let regions: [[RegionAxis]]
    let data: [ItemData]

    init(_ t: FontData) throws(ParseFailure) {
        guard try t.u16(0, "ItemVariationStore.format") == 1 else {
            throw t.fail(0, "ItemVariationStore.format", .invalid("not 1"))
        }
        let list = try t.sub(Int(try t.u32(2, "ItemVariationStore.variationRegionListOffset")), "VariationRegionList")
        let axisCount = Int(try list.u16(0, "VariationRegionList.axisCount"))
        let regionCount = Int(try list.u16(2, "VariationRegionList.regionCount"))
        var c = try list.cursor(at: 4, "VariationRegionList.regions")
        var regions: [[RegionAxis]] = []
        regions.reserveCapacity(min(regionCount, c.remaining / 6 + 1))
        for _ in 0..<regionCount {
            var axes: [RegionAxis] = []
            for _ in 0..<axisCount {
                let start = Int16(bitPattern: try c.u16be("RegionAxisCoordinates.startCoord"))
                let peak = Int16(bitPattern: try c.u16be("RegionAxisCoordinates.peakCoord"))
                let end = Int16(bitPattern: try c.u16be("RegionAxisCoordinates.endCoord"))
                axes.append(RegionAxis(start: Int32(start), peak: Int32(peak), end: Int32(end)))
            }
            regions.append(axes)
        }
        let dataCount = Int(try t.u16(6, "ItemVariationStore.itemVariationDataCount"))
        var data: [ItemData] = []
        for i in 0..<dataCount {
            let offset = Int(try t.u32(8 + 4 * i, "ItemVariationStore.itemVariationDataOffsets"))
            guard offset != 0 else {
                data.append(ItemData(itemCount: 0, regionIndexes: [], deltas: []))
                continue
            }
            data.append(try Self.itemData(try t.sub(offset, "ItemVariationData"), regionCount: regionCount))
        }
        self.regions = regions
        self.data = data
    }

    private static func itemData(_ d: FontData, regionCount: Int) throws(ParseFailure) -> ItemData {
        let itemCount = Int(try d.u16(0, "ItemVariationData.itemCount"))
        let wordField = try d.u16(2, "ItemVariationData.wordDeltaCount")
        let longWords = wordField & 0x8000 != 0
        let wordCount = Int(wordField & 0x7FFF)
        let indexCount = Int(try d.u16(4, "ItemVariationData.regionIndexCount"))
        guard wordCount <= indexCount else {
            throw d.fail(2, "ItemVariationData.wordDeltaCount", .invalid("\(wordCount) of \(indexCount) regions"))
        }
        var c = try d.cursor(at: 6, "ItemVariationData.regionIndexes")
        var indexes: [Int] = []
        for _ in 0..<indexCount {
            let r = Int(try c.u16be("ItemVariationData.regionIndex"))
            guard r < regionCount else { throw c.fail("ItemVariationData.regionIndex", .invalid("region \(r) of \(regionCount)")) }
            indexes.append(r)
        }
        // Every delta is at least a byte, so the table's size bounds the allocation.
        let rowBytes = longWords ? wordCount * 4 + (indexCount - wordCount) * 2 : wordCount * 2 + (indexCount - wordCount)
        guard itemCount * rowBytes <= c.remaining else {
            throw c.fail("ItemVariationData.deltaSets", .invalid("\(itemCount) rows of \(rowBytes) bytes"))
        }
        var deltas: [Int32] = []
        deltas.reserveCapacity(itemCount * indexCount)
        for _ in 0..<itemCount {
            for k in 0..<indexCount {
                if k < wordCount {
                    deltas.append(longWords ? Int32(bitPattern: try c.u32be("deltaSet.i32")) : Int32(Int16(bitPattern: try c.u16be("deltaSet.i16"))))
                } else {
                    deltas.append(longWords ? Int32(Int16(bitPattern: try c.u16be("deltaSet.i16"))) : Int32(Int8(bitPattern: try c.u8("deltaSet.i8"))))
                }
            }
        }
        return ItemData(itemCount: itemCount, regionIndexes: indexes, deltas: deltas)
    }

    /// Normalised coordinates as HarfBuzz holds them: F2Dot14 integers.
    static func f2dot14(_ coords: [Double]) -> [Int32] { coords.map { Int32(($0 * 16384).rounded()) } }

    /// Each region's scalar at `coords`, computed once for an instance.
    func scalars(_ coords: [Double]) -> [Float] {
        let fixed = Self.f2dot14(coords)
        return regions.map { axes in
            var v: Float = 1
            for (a, axis) in axes.enumerated() {
                let f = axis.evaluate(a < fixed.count ? fixed[a] : 0)
                if f == 0 { return 0 }
                v *= f
            }
            return v
        }
    }

    /// The delta for `index` ((outer << 16) | inner), given `scalars(coords)`.
    func delta(_ index: UInt32, scalars: [Float]) -> Float {
        guard index != Self.noVariation else { return 0 }
        let outer = Int(index >> 16), inner = Int(index & 0xFFFF)
        guard outer < data.count else { return 0 }
        let d = data[outer]
        guard inner < d.itemCount else { return 0 }
        let n = d.regionIndexes.count
        var sum: Float = 0
        for k in 0..<n {
            let r = d.regionIndexes[k]
            guard r < scalars.count else { continue }
            let s = scalars[r]
            if s != 0 { sum += s * Float(d.deltas[inner * n + k]) }
        }
        return sum
    }
}

struct DeltaSetIndexMap: Sendable {
    /// (outer << 16) | inner for each entry.
    let entries: [UInt32]

    init(_ t: FontData) throws(ParseFailure) {
        let format = try t.u8(0, "DeltaSetIndexMap.format")
        let entryFormat = try t.u8(1, "DeltaSetIndexMap.entryFormat")
        let count: Int
        let start: Int
        switch format {
        case 0:
            count = Int(try t.u16(2, "DeltaSetIndexMap.mapCount"))
            start = 4
        case 1:
            count = Int(try t.u32(2, "DeltaSetIndexMap.mapCount"))
            start = 6
        default:
            throw t.fail(0, "DeltaSetIndexMap.format", .invalid("\(format)"))
        }
        let size = Int((entryFormat >> 4) & 3) + 1
        let innerBits = Int(entryFormat & 0xF) + 1
        var c = try t.cursor(at: start, "DeltaSetIndexMap.mapData")
        guard count <= c.remaining / size else { throw c.fail("DeltaSetIndexMap.mapData", .invalid("\(count) entries of \(size) bytes")) }
        var entries: [UInt32] = []
        entries.reserveCapacity(count)
        for _ in 0..<count {
            var v: UInt32 = 0
            for _ in 0..<size { v = v << 8 | UInt32(try c.u8("DeltaSetIndexMap.entry")) }
            let outer = v >> UInt32(innerBits), inner = v & ((1 << UInt32(innerBits)) - 1)
            entries.append(outer << 16 | inner)
        }
        self.entries = entries
    }

    /// HarfBuzz's DeltaSetIndexMap::map: past the end, the last entry; an empty map is the identity.
    func map(_ i: Int) -> UInt32 {
        guard !entries.isEmpty else { return UInt32(truncatingIfNeeded: i) }
        return entries[min(i, entries.count - 1)]
    }
}

/// HVAR: advance-width deltas (side-bearing maps are not needed: glyf phantom points and CFF2
/// outlines carry those).
struct HorizontalVariations: Sendable {
    let store: ItemVariationStore
    let advances: DeltaSetIndexMap?

    init(_ t: FontData) throws(ParseFailure) {
        guard try t.u16(0, "HVAR.majorVersion") == 1 else { throw t.fail(0, "HVAR.majorVersion", .invalid("not 1")) }
        guard let store = try t.offset32(4, "HVAR.itemVariationStoreOffset") else {
            throw t.fail(4, "HVAR.itemVariationStoreOffset", .invalid("null"))
        }
        self.store = try ItemVariationStore(store)
        advances = try t.offset32(8, "HVAR.advanceWidthMappingOffset").map { (m) throws(ParseFailure) in try DeltaSetIndexMap(m) }
    }

    func advanceDelta(_ glyph: UInt16, scalars: [Float]) -> Float {
        store.delta(advances?.map(Int(glyph)) ?? UInt32(glyph), scalars: scalars)
    }
}

/// MVAR: deltas for font-wide metrics, by tag ('hasc', 'hdsc', 'hlgp', 'hcla', 'xhgt', ...).
struct MetricsVariations: Sendable {
    let store: ItemVariationStore
    let records: [FontTag: UInt32]

    init(_ t: FontData) throws(ParseFailure) {
        guard try t.u16(0, "MVAR.majorVersion") == 1 else { throw t.fail(0, "MVAR.majorVersion", .invalid("not 1")) }
        let size = Int(try t.u16(6, "MVAR.valueRecordSize"))
        let count = Int(try t.u16(8, "MVAR.valueRecordCount"))
        guard size >= 8 || count == 0 else { throw t.fail(6, "MVAR.valueRecordSize", .invalid("\(size)")) }
        guard let store = try t.offset16(10, "MVAR.itemVariationStoreOffset") else {
            throw t.fail(10, "MVAR.itemVariationStoreOffset", .invalid("null"))
        }
        self.store = try ItemVariationStore(store)
        var records: [FontTag: UInt32] = [:]
        for i in 0..<count {
            let at = 12 + i * size
            let tag = try t.tag(at, "MVAR.valueTag")
            let outer = UInt32(try t.u16(at + 4, "MVAR.deltaSetOuterIndex"))
            let inner = UInt32(try t.u16(at + 6, "MVAR.deltaSetInnerIndex"))
            if records[tag] == nil { records[tag] = outer << 16 | inner }
        }
        self.records = records
    }

    func delta(_ tag: String, scalars: [Float]) -> Float {
        guard let index = records[FontTag(tag)] else { return 0 }
        return store.delta(index, scalars: scalars)
    }
}

/// GPOS value and anchor deltas at an instance. As HarfBuzz: value deltas round on their own;
/// varied anchors stay fractional until the offset made from two of them rounds.
struct LayoutVariations: Sendable {
    let store: ItemVariationStore
    let scalars: [Float]

    func delta(_ index: UInt32) -> Int {
        index == ItemVariationStore.noVariation ? 0 : Int(store.delta(index, scalars: scalars).rounded())
    }

    func point(_ a: Anchor) -> (x: Float, y: Float) {
        func d(_ i: UInt32) -> Float { i == ItemVariationStore.noVariation ? 0 : store.delta(i, scalars: scalars) }
        return (Float(a.x) + d(a.xVariation), Float(a.y) + d(a.yVariation))
    }
}
