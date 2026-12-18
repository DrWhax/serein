// The legacy `kern` table, applied when a font has no GPOS kerning.
//
//   kern (OpenType) := version:u16{0} nTables:u16 subtable{nTables}
//     subtable      := version:u16 length:u16 format:u8 coverage:u8 body
//   kern (Apple)    := version:u32{0x00010000} nTables:u32 subtable{nTables}
//     subtable      := length:u32 coverage:u8 format:u8 tupleIndex:u16 body
//   format 0        := nPairs:u16 searchRange:u16 entrySelector:u16 rangeShift:u16
//                      (left:u16 right:u16 value:i16){nPairs}
//   format 2        := rowWidth:u16 leftClassTable:Offset16 rightClassTable:Offset16 array:Offset16
//     classTable    := firstGlyph:u16 nGlyphs:u16 offset:u16{nGlyphs}   (byte offsets, summed)
//   format 3        := glyphCount:u16 kernValueCount:u8 leftClassCount:u8 rightClassCount:u8
//                      flags:u8 kernValue:i16{kernValueCount} leftClass:u8{glyphCount}
//                      rightClass:u8{glyphCount} kernIndex:u8{leftClassCount*rightClassCount}
//
// Ported from HarfBuzz 15.2 (hb-ot-kern-table.hh, hb-aat-layout-kerx-table.hh, hb-kern.hh; MIT
// licence). Format 1, Apple's state-machine kerning, is not supported: its subtables are
// skipped, like HarfBuzz does when GPOS also applies.

struct KernTable: Sendable {
    struct Subtable: Sendable {
        enum Body: Sendable {
            case pairs([UInt32: Int16])
            case classes(data: FontData, left: ClassTable, right: ClassTable, arrayOffset: Int)
            case indexed(values: [Int16], left: [UInt8], right: [UInt8], index: [UInt8], leftCount: Int, rightCount: Int)
            /// kerx format 2: class lookups of byte offsets into the value array.
            case lookupClasses(data: FontData, left: AATLookup, right: AATLookup, array: Int, numGlyphs: Int)
            /// kerx format 6: row and column index lookups into a value array.
            case table(data: FontData, rows: AATLookup, columns: AATLookup, array: Int, long: Bool, vector: Int, numGlyphs: Int)
            case stateMachine
            case unsupported
        }
        let horizontal: Bool
        let crossStream: Bool
        let variation: Bool
        /// kerx: process from last to first (the pair formats then do nothing).
        var backwards = false
        /// kerx with a tupleCount: values are offsets, from this base in this data, of the value.
        var tuple: (data: FontData, base: Int)?
        let body: Body

        func kerning(_ left: UInt16, _ right: UInt16) -> Int {
            let v = value(left, right)
            // kerxTupleKern.
            guard let tuple else { return v }
            guard v >= 0 else { return 0 }
            return (try? Int(tuple.data.i16(tuple.base + v, "kerx.tupleValue"))) ?? 0
        }

        private func value(_ left: UInt16, _ right: UInt16) -> Int {
            switch body {
            case .pairs(let pairs):
                return Int(pairs[UInt32(left) << 16 | UInt32(right)] ?? 0)
            case .classes(let data, let l, let r, let arrayOffset):
                guard let lc = l.value(left), let rc = r.value(right) else { return 0 }
                let offset = lc + rc
                guard offset >= arrayOffset else { return 0 }
                let at = arrayOffset + (offset - arrayOffset) / 2 * 2
                return (try? Int(data.i16(at, "kern.format2.value"))) ?? 0
            case .indexed(let values, let leftClass, let rightClass, let index, let leftCount, let rightCount):
                let lc = Int(leftClass.indices.contains(Int(left)) ? leftClass[Int(left)] : 0)
                let rc = Int(rightClass.indices.contains(Int(right)) ? rightClass[Int(right)] : 0)
                guard lc < leftCount, rc < rightCount else { return 0 }
                let i = lc * rightCount + rc
                let vi = i < index.count ? Int(index[i]) : 0
                return vi < values.count ? Int(values[vi]) : 0
            case .lookupClasses(let data, let l, let r, let array, let n):
                let lc = Int(l.value(Int(left), numGlyphs: n) ?? 0), rc = Int(r.value(Int(right), numGlyphs: n) ?? 0)
                return (try? Int(data.i16(array + (lc + rc) / 2 * 2, "kerx.format2.value"))) ?? 0
            case .table(let data, let rows, let columns, let array, let long, _, let n):
                let offset = Int(rows.valueOrZero(Int(left), numGlyphs: n)) + Int(columns.valueOrZero(Int(right), numGlyphs: n))
                if long {
                    return (try? data.u32(array + offset * 4, "kerx.format6.value")).map { Int(Int32(bitPattern: $0)) } ?? 0
                }
                return (try? Int(data.i16(array + offset * 2, "kerx.format6.value"))) ?? 0
            case .stateMachine, .unsupported:
                return 0
            }
        }

        var isStateMachine: Bool {
            if case .stateMachine = body { return true }
            return false
        }
    }

    /// An Apple class table; glyphs outside it, or of class 1 (out of bounds), take no kerning.
    struct ClassTable: Sendable {
        let first: Int
        let values: [UInt16]
        func value(_ glyph: UInt16) -> Int? {
            let i = Int(glyph) - first
            guard i >= 0, i < values.count, values[i] != 1 else { return nil }
            return Int(values[i])
        }
    }

    static let maxSubtables = 1024

    let subtables: [Subtable]
    var hasStateMachine: Bool { subtables.contains(where: \.isStateMachine) }
    var hasCrossStream: Bool { subtables.contains(where: \.crossStream) }

    /// Nil when the table is empty or malformed (HarfBuzz then treats the font as having none).
    init?(_ t: FontData) {
        guard let v = try? t.u16(0, "kern.version") else { return nil }
        let apple = v == 1
        guard v == 0 || (apple && (try? t.u16(2, "kern.version")) == 0) else { return nil }
        guard let count = apple ? (try? t.u32(4, "kern.nTables")).map(Int.init) : (try? t.u16(2, "kern.nTables")).map(Int.init),
              count > 0, count <= Self.maxSubtables else { return nil }
        var offset = apple ? 8 : 4
        var subtables: [Subtable] = []
        for i in 0..<count {
            let headerSize = apple ? 8 : 6
            guard let length = apple ? (try? t.u32(offset, "kern.length")).map(Int.init) : (try? t.u16(offset + 2, "kern.length")).map(Int.init),
                  let format = try? t.u8(offset + (apple ? 5 : 4), "kern.format"),
                  let coverage = try? t.u8(offset + (apple ? 4 : 5), "kern.coverage") else { return nil }
            // The last subtable's length is ignored (some fonts overflow the 16-bit field).
            let last = i == count - 1
            guard last || length >= headerSize, let data = try? (last ? t.sub(offset, "kern.subtable") : t.sub(offset, length: length, "kern.subtable"))
            else { return nil }
            let body: Subtable.Body
            switch format {
            case 0: body = Self.format0(data, headerSize)
            case 1: body = .stateMachine
            case 2: body = Self.format2(data, headerSize)
            case 3: body = Self.format3(data, headerSize)
            default: body = .unsupported
            }
            if case .unsupported = body, format <= 3 { return nil }
            subtables.append(Subtable(horizontal: apple ? coverage & 0x80 == 0 : coverage & 0x01 != 0,
                                      crossStream: coverage & (apple ? 0x40 : 0x04) != 0,
                                      variation: apple && coverage & 0x20 != 0, body: body))
            offset += length
        }
        self.subtables = subtables
    }

    private static func format0(_ d: FontData, _ h: Int) -> Subtable.Body {
        guard let n = try? Int(d.u16(h, "kern.nPairs")) else { return .unsupported }
        var pairs: [UInt32: Int16] = [:]
        pairs.reserveCapacity(n)
        for k in 0..<n {
            let at = h + 8 + k * 6
            guard let l = try? d.u16(at, "kern.left"), let r = try? d.u16(at + 2, "kern.right"),
                  let v = try? d.i16(at + 4, "kern.value") else { return .unsupported }
            let key = UInt32(l) << 16 | UInt32(r)
            if pairs[key] == nil { pairs[key] = v }
        }
        return .pairs(pairs)
    }

    private static func format2(_ d: FontData, _ h: Int) -> Subtable.Body {
        func classTable(_ at: Int) -> ClassTable? {
            guard let first = try? d.u16(at, "kern.classTable.firstGlyph"),
                  let n = try? d.u16(at + 2, "kern.classTable.nGlyphs"),
                  let values = try? d.u16Array(at + 4, count: Int(n), "kern.classTable.values") else { return nil }
            return ClassTable(first: Int(first), values: values)
        }
        guard let lo = try? d.u16(h + 2, "kern.leftClassTable"), let ro = try? d.u16(h + 4, "kern.rightClassTable"),
              let ao = try? d.u16(h + 6, "kern.array"),
              let l = classTable(Int(lo)), let r = classTable(Int(ro)) else { return .unsupported }
        return .classes(data: d, left: l, right: r, arrayOffset: Int(ao))
    }

    private static func format3(_ d: FontData, _ h: Int) -> Subtable.Body {
        guard let glyphCount = try? Int(d.u16(h, "kern.glyphCount")),
              let valueCount = try? Int(d.u8(h + 2, "kern.kernValueCount")),
              let leftCount = try? Int(d.u8(h + 3, "kern.leftClassCount")),
              let rightCount = try? Int(d.u8(h + 4, "kern.rightClassCount")) else { return .unsupported }
        var at = h + 6
        func bytes(_ n: Int) -> [UInt8]? {
            var out: [UInt8] = []
            out.reserveCapacity(n)
            for k in 0..<n {
                guard let b = try? d.u8(at + k, "kern.format3") else { return nil }
                out.append(b)
            }
            at += n
            return out
        }
        var values: [Int16] = []
        for _ in 0..<valueCount {
            guard let v = try? d.i16(at, "kern.kernValue") else { return .unsupported }
            values.append(v)
            at += 2
        }
        guard let left = bytes(glyphCount), let right = bytes(glyphCount), let index = bytes(leftCount * rightCount)
        else { return .unsupported }
        return .indexed(values: values, left: left, right: right, index: index, leftCount: leftCount, rightCount: rightCount)
    }
}

extension ShapingBuffer.Matcher {
    /// The kern machine's skipping iterator: GPOS rules with IgnoreMarks.
    init(kernMask: UInt32) {
        flag = .ignoreMarks
        markFilteringSet = 0
        ignoreZWNJ = true
        ignoreZWJ = true
        ignoreHidden = true
        mask = kernMask
        syllable = 0
    }
}

extension ShapingBuffer {
    /// hb_ot_layout_kern and hb_aat_layout_position: KerxTable::apply over the `kern` or
    /// `kerx` subtables.
    mutating func applyKern(_ table: KernTable, kernMask: UInt32, applyGPOS: Bool) {
        guard kernMask != 0 else { return }
        var reversed = false
        var seenCrossStream = false
        for st in table.subtables {
            if applyGPOS && (st.isStateMachine || st.crossStream) { continue }
            if st.variation || !st.horizontal { continue }
            if st.isStateMachine { continue }  // format 1 is not supported
            if case .unsupported = st.body { continue }
            if !seenCrossStream && st.crossStream {
                // Attach all glyphs into a chain.
                seenCrossStream = true
                let forward = direction == .leftToRight
                for i in positions.indices {
                    positions[i].attachIsCursive = true
                    positions[i].attachChain = forward ? -1 : 1
                }
            }
            let reverse = st.backwards != (direction == .rightToLeft)
            if reverse != reversed {
                self.reverse()
                reversed.toggle()
            }
            if !st.backwards { kern(st, mask: kernMask) }
        }
        if reversed { self.reverse() }
    }

    /// hb_kern_machine_t::kern.
    private mutating func kern(_ st: KernTable.Subtable, mask: UInt32) {
        let m = Matcher(kernMask: mask)
        let count = items.count
        var idx = 0
        while idx < count {
            guard items[idx].mask & mask != 0 else {
                idx += 1
                continue
            }
            let i = idx
            var j = i + 1
            if j == count || items[j].mask & mask == 0 || items[j].glyphClass == .mark || items[j].isDefaultIgnorable {
                var k = i + 1
                var found: Int?
                var unsafeTo = count
                while k < count {
                    switch match(items[k], m, nil) {
                    case .match: found = k
                    case .notMatch: unsafeTo = k + 1
                    case .skip:
                        k += 1
                        continue
                    }
                    break
                }
                guard let found else {
                    idx = unsafeTo
                    continue
                }
                j = found
            }
            let kern = st.kerning(items[i].glyph, items[j].glyph)
            if kern != 0 {
                if st.crossStream && kern == -0x8000 {
                    positions[j].attachChain = 0
                    positions[j].attachIsCursive = false
                    positions[j].yOffset = 0
                } else if st.crossStream {
                    positions[j].yOffset = kern
                } else {
                    let kern1 = kern >> 1, kern2 = kern - kern1
                    positions[i].xAdvance += kern1
                    positions[j].xAdvance += kern2
                    positions[j].xOffset += kern2
                }
            }
            idx = j
        }
    }
}
