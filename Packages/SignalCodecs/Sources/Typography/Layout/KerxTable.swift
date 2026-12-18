// Apple's extended kerning table, `kerx`, read into the same subtable model as `kern`.
//
//   kerx        := version:u16{2,3,4} padding:u16 nTables:u32 subtable{nTables}
//   subtable    := length:u32 coverage:u32 tupleCount:u32 body
//     coverage  := vertical:1 crossStream:1 variation:1 backwards:1 reserved:20 format:8
//   format 0    := nPairs:u32 searchRange:u32 entrySelector:u32 rangeShift:u32
//                  (left:u16 right:u16 value:i16){nPairs}
//   format 2    := rowWidth:u32 leftClassTable:Offset32 rightClassTable:Offset32 array:Offset32
//                  (class tables: u16 lookups of byte offsets; value at array + (left + right))
//   format 6    := flags:u32 rowCount:u16 columnCount:u16 rowIndexTable:Offset32
//                  columnIndexTable:Offset32 array:Offset32 vector:Offset32
//                  (index lookups of u32 when flags bit 0 is set, else u16; value at
//                  array[row + column], i32 or i16)
// Offsets count from the subtable's start. With a nonzero tupleCount a value is instead the
// offset (from the subtable, or format 6's vector) of the value to use.
//
// Ported from HarfBuzz 15.2 (hb-aat-layout-kerx-table.hh; MIT licence). The state-machine
// formats 1 and 4 are not supported and are skipped.

extension KernTable {
    /// Nil when the table is empty or malformed.
    init?(kerx t: FontData, numGlyphs: Int) {
        guard let version = try? t.u16(0, "kerx.version"), version >= 2,
              let count = try? Int(t.u32(4, "kerx.nTables")), count > 0, count <= Self.maxSubtables else { return nil }
        var offset = 8
        var subtables: [Subtable] = []
        for i in 0..<count {
            guard let length = try? Int(t.u32(offset, "kerx.length")),
                  let coverage = try? t.u32(offset + 4, "kerx.coverage"),
                  let tupleCount = try? Int(t.u32(offset + 8, "kerx.tupleCount")), length >= 12 else { return nil }
            // The last subtable's length is not trusted, as in `kern`.
            guard let data = try? (i == count - 1 ? t.sub(offset, "kerx.subtable") : t.sub(offset, length: length, "kerx.subtable"))
            else { return nil }
            let body: Subtable.Body
            switch coverage & 0xFF {
            case 0: body = Self.kerxFormat0(data)
            case 1, 4: body = .stateMachine
            case 2: body = Self.kerxFormat2(data, numGlyphs: numGlyphs)
            case 6: body = Self.kerxFormat6(data, numGlyphs: numGlyphs)
            default: body = .unsupported
            }
            if case .unsupported = body, [0, 2, 6].contains(coverage & 0xFF) { return nil }
            let tupleBase: Int?
            if tupleCount == 0 {
                tupleBase = nil
            } else if case .table(_, _, _, _, _, let vector, _) = body {
                tupleBase = vector
            } else {
                tupleBase = 0
            }
            subtables.append(Subtable(horizontal: coverage & 0x8000_0000 == 0, crossStream: coverage & 0x4000_0000 != 0,
                                      variation: false, backwards: coverage & 0x1000_0000 != 0,
                                      tuple: tupleBase.map { (data, $0) }, body: body))
            offset += length
        }
        self.subtables = subtables
    }

    private static func kerxFormat0(_ d: FontData) -> Subtable.Body {
        guard let n = try? Int(d.u32(12, "kerx.nPairs")), d.count >= 28 + n * 6 else { return .unsupported }
        var pairs: [UInt32: Int16] = [:]
        pairs.reserveCapacity(n)
        for k in 0..<n {
            let at = 28 + k * 6
            guard let l = try? d.u16(at, "kerx.left"), let r = try? d.u16(at + 2, "kerx.right"),
                  let v = try? d.i16(at + 4, "kerx.value") else { return .unsupported }
            let key = UInt32(l) << 16 | UInt32(r)
            if pairs[key] == nil { pairs[key] = v }
        }
        return .pairs(pairs)
    }

    private static func kerxFormat2(_ d: FontData, numGlyphs: Int) -> Subtable.Body {
        guard let lo = try? d.u32(16, "kerx.leftClassTable"), let ro = try? d.u32(20, "kerx.rightClassTable"),
              let ao = try? d.u32(24, "kerx.array"),
              let ls = try? d.sub(Int(lo), "kerx.leftClassTable"), let rs = try? d.sub(Int(ro), "kerx.rightClassTable"),
              let l = try? AATLookup(ls, valueSize: .u16, numGlyphs: numGlyphs),
              let r = try? AATLookup(rs, valueSize: .u16, numGlyphs: numGlyphs) else { return .unsupported }
        return .lookupClasses(data: d, left: l, right: r, array: Int(ao), numGlyphs: numGlyphs)
    }

    private static func kerxFormat6(_ d: FontData, numGlyphs: Int) -> Subtable.Body {
        guard let flags = try? d.u32(12, "kerx.format6.flags"),
              let ro = try? d.u32(20, "kerx.rowIndexTable"), let co = try? d.u32(24, "kerx.columnIndexTable"),
              let ao = try? d.u32(28, "kerx.array"), let vo = try? d.u32(32, "kerx.vector") else { return .unsupported }
        let long = flags & 1 != 0
        guard let rs = try? d.sub(Int(ro), "kerx.rowIndexTable"), let cs = try? d.sub(Int(co), "kerx.columnIndexTable"),
              let rows = try? AATLookup(rs, valueSize: long ? .u32 : .u16, numGlyphs: numGlyphs),
              let columns = try? AATLookup(cs, valueSize: long ? .u32 : .u16, numGlyphs: numGlyphs) else { return .unsupported }
        return .table(data: d, rows: rows, columns: columns, array: Int(ao), long: long, vector: Int(vo), numGlyphs: numGlyphs)
    }
}
