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
//   format 1        := stateHeader (u16 fields, see AATStateMachine) valueTable:Offset16
//                      entry := newState:u16 flags:u16 (push:1 dontAdvance:1 valueOffset:14)
//                      (values: i16 lists, from the state header, ending at a value with bit 0 set)
//
// Ported from HarfBuzz 15.2 (hb-ot-kern-table.hh, hb-aat-layout-kerx-table.hh, hb-kern.hh; MIT
// licence).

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
            /// Format 1: a state machine pushing glyphs on a kerning stack; `actions` is the
            /// value table's offset from the machine's start.
            case stack(machine: AATStateMachine, actions: Int)
            /// kerx format 4: a state machine attaching glyphs by control points or anchors.
            /// `actionType` 0 indexes outline points, 1 `ankr` anchors, 2 coordinates; `actions`
            /// is the action table's offset from the machine's start.
            case anchors(machine: AATStateMachine, actionType: Int, actions: Int)
            case unsupported
        }
        let horizontal: Bool
        let crossStream: Bool
        let variation: Bool
        /// kerx: process from last to first (the pair formats then do nothing).
        var backwards = false
        /// kerx with a tupleCount: values are offsets, from this base in this data, of the value.
        var tuple: (data: FontData, base: Int)?
        /// kerx: the values in each format 1 action (0 and 1 both mean one).
        var tupleCount = 0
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
            case .stack, .anchors, .unsupported:
                return 0
            }
        }

        /// Format 1 (has_state_machine).
        var isStateMachine: Bool {
            if case .stack = body { return true }
            return false
        }

        /// is_machine_kern: formats 1 and 4, which do not run alongside GPOS.
        var isMachineKern: Bool {
            switch body {
            case .stack, .anchors: return true
            default: return false
            }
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
            case 1: body = Self.format1(data, headerSize)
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

    private static func format1(_ d: FontData, _ h: Int) -> Subtable.Body {
        guard let body = try? d.sub(h, "kern.format1"), let m = try? AATStateMachine(obsolete: body, dataSize: 0, numGlyphs: 0),
              let actions = try? d.u16(h + 8, "kern.format1.valueTable") else { return .unsupported }
        return .stack(machine: m, actions: Int(actions))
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
    /// `kerx` subtables. A zero `kernMask` (kerning turned off) still runs cross-stream and
    /// attachment subtables.
    mutating func applyKern(_ table: KernTable, kernMask: UInt32, applyGPOS: Bool) {
        let requested = kernMask != 0
        var reversed = false
        var seenCrossStream = false
        for st in table.subtables {
            if applyGPOS && (st.isMachineKern || st.crossStream) { continue }
            if st.variation || !st.horizontal { continue }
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
            switch st.body {
            case .stack(let machine, let actions):
                if requested || st.crossStream {
                    kernStack(machine, actions: actions, tupleCount: max(1, st.tupleCount), crossStream: st.crossStream, mask: kernMask)
                }
            case .anchors(let machine, let actionType, let actions):
                attachAnchors(machine, actionType: actionType, actions: actions, reversed: reversed)
            default:
                if requested && !st.backwards { kern(st, mask: kernMask) }
            }
            if opsLeft < 0 { break }
        }
        if reversed { self.reverse() }
    }

    /// StateTableDriver::drive for the in-place kerning machines; `transition` gets the
    /// glyph index (the glyph count at the end of the text) and returns false to stop.
    private mutating func driveKernMachine(_ m: AATStateMachine,
                                           _ transition: (inout ShapingBuffer, Int, AATStateMachine.Entry) -> Bool) {
        var state = 0
        var idx = 0
        let count = items.count
        while true {
            let klass = idx < count ? m.glyphClass(items[idx].glyph) : AATStateMachine.endOfText
            let e = m.entry(state, klass)
            guard transition(&self, idx, e) else { return }
            state = e.newState
            if idx >= count { return }
            if e.flags & AATStateMachine.dontAdvance == 0 {
                idx += 1
            } else {
                opsLeft -= 1
                if opsLeft < 0 { idx += 1 }
            }
        }
    }

    /// KerxSubTableFormat1: glyphs pushed on an eight-deep stack take the values of an
    /// action list, last pushed first. Like CoreText, kerx keeps a circular history that
    /// each list walks anew; `kern` pops.
    private mutating func kernStack(_ m: AATStateMachine, actions: Int, tupleCount: Int, crossStream: Bool, mask: UInt32) {
        let extended = m.extended
        let data = m.data
        var stack = [Int](repeating: 0, count: 8)
        var depth = 0, stackPos = 0
        driveKernMachine(m) { b, idx, e in
            if e.flags & 0x8000 != 0 {
                if extended {
                    stack[stackPos] = idx
                    stackPos = (stackPos + 1) % 8
                    depth = min(depth + 1, 8)
                } else if depth < 8 {
                    stack[depth] = idx
                    depth += 1
                } else {
                    depth = 0
                }
            }
            let actionable = extended ? e.data0 != 0xFFFF : e.flags & 0x3FFF != 0
            guard actionable, depth > 0 else { return true }
            // The value list: an index into the value table, or (kern) a byte offset from the
            // state header, which must fall in it.
            var at: Int
            if extended {
                at = actions + Int(e.data0) * 2
            } else {
                let offset = Int(e.flags & 0x3FFF)
                guard offset >= actions else {
                    depth = 0
                    return true
                }
                at = actions + (offset - actions) / 2 * 2
                guard at + depth * 2 <= data.count else {
                    depth = 0
                    return true
                }
            }
            var cursor = stackPos
            var last = false
            while !last && depth > 0 {
                if extended {
                    b.opsLeft -= 1
                    if b.opsLeft < 0 { return false }
                    guard let v = try? data.i16(at, "kerx.format1.value"), at + tupleCount * 2 <= data.count else {
                        depth = 0
                        return true
                    }
                    if v == -1 { break }  // kerx ends a list with 0xFFFF, without popping a glyph
                }
                let glyph: Int
                if extended {
                    cursor = (cursor + 7) % 8
                    glyph = stack[cursor]
                } else {
                    depth -= 1
                    glyph = stack[depth]
                }
                guard var v = (try? data.i16(at, "kern.format1.value")).map(Int.init) else {
                    depth = 0
                    return true
                }
                at += tupleCount * 2
                guard glyph < b.items.count else { continue }
                if !extended {
                    // kern ends a list with the low bit of its last value.
                    last = v & 1 != 0
                    v &= ~1
                }
                if crossStream {
                    // -0x8000 (undocumented; the kern table's example) resets the glyph.
                    if v == -0x8000 {
                        b.positions[glyph].attachChain = 0
                        b.positions[glyph].attachIsCursive = false
                        b.positions[glyph].yOffset = 0
                    } else if b.positions[glyph].attachChain != 0 {
                        b.positions[glyph].yOffset += v
                    }
                } else if b.items[glyph].mask & mask != 0 {
                    b.positions[glyph].xAdvance += v
                    b.positions[glyph].xOffset += v
                }
            }
            return true
        }
    }

    /// KerxSubTableFormat4: the current glyph attaches to the marked one as a mark, by
    /// `ankr` anchors or coordinates (outline points are not looked up, as in HarfBuzz).
    private mutating func attachAnchors(_ m: AATStateMachine, actionType: Int, actions: Int, reversed: Bool) {
        let data = m.data
        var markSet = false
        var mark = 0
        driveKernMachine(m) { b, idx, e in
            if markSet && e.data0 != 0xFFFF && idx < b.items.count {
                guard b.attachToMark(idx, mark: mark, data: data, actionType: actionType,
                                     at: actions + Int(e.data0) * (actionType == 2 ? 8 : 4), reversed: reversed) else { return true }
            }
            if e.flags & 0x8000 != 0 {
                markSet = true
                mark = idx
            }
            return true
        }
    }

    /// KerxSubTableFormat4's perform_action; false skips the transition's mark.
    private mutating func attachToMark(_ idx: Int, mark: Int, data: FontData, actionType: Int, at: Int, reversed: Bool) -> Bool {
        // Attachment chains keep the original buffer order.
        var chain = mark - idx
        if reversed { chain = -chain }
        guard chain == Int(Int16(truncatingIfNeeded: chain)) else {
            positions[idx].attachChain = 0
            return true
        }
        var x = positions[idx].xOffset, y = positions[idx].yOffset
        switch actionType {
        case 0:
            // Outline control points: HarfBuzz's font functions (and Chromium's) provide no
            // contour points, so the action does nothing.
            return false
        case 1:
            guard let markAnchor = try? data.u16(at, "kerx.format4.markAnchor"),
                  let currentAnchor = try? data.u16(at + 2, "kerx.format4.currentAnchor") else { return false }
            let ma = font.ankr?.anchor(items[mark].glyph, Int(markAnchor)) ?? (x: 0, y: 0)
            let ca = font.ankr?.anchor(items[idx].glyph, Int(currentAnchor)) ?? (x: 0, y: 0)
            x = ma.x - ca.x
            y = ma.y - ca.y
        case 2:
            guard let mx = try? data.i16(at, "kerx.format4.markX"), let my = try? data.i16(at + 2, "kerx.format4.markY"),
                  let cx = try? data.i16(at + 4, "kerx.format4.currentX"), let cy = try? data.i16(at + 6, "kerx.format4.currentY")
            else { return false }
            x = Int(mx) - Int(cx)
            y = Int(my) - Int(cy)
        default:
            break
        }
        positions[idx].xOffset = x
        positions[idx].yOffset = y + crossOffset(mark, reversed: reversed)
        positions[idx].attachChain = chain
        positions[idx].attachIsCursive = false
        return true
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
