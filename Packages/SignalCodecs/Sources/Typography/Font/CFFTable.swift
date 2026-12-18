// CFF ('CFF ' table, version 1): Type 2 charstring outlines (cubic Béziers).
//
//   cff       := header nameINDEX topDictINDEX stringINDEX globalSubrINDEX   (then offset-addressed)
//   header    := major:u8 (= 1) minor:u8 hdrSize:u8 offSize:u8
//   INDEX     := count:u16 [offSize:u8 (1–4) offset:offSize{count+1} data]   (offsets 1-based)
//   DICT      := (operand* operator)*
//   operand   := 32–246 | 247–254 u8 | 28 i16 | 29 i32 | 30 nibble* 0xf
//   operator  := 0–21 | 12 u8
//   Top DICT  : CharStrings (17)  Private (18: size offset)  CharstringType (12 6) = 2
//               ROS (12 30)  FDArray (12 36)  FDSelect (12 37)            (CID-keyed fonts)
//   Private   : Subrs (19, offset from the Private DICT)
//   FDSelect  := 0 fd:u8{numGlyphs} | 3 nRanges:u16 (first:u16 fd:u8){nRanges} sentinel:u16
//
// CFF2 ('CFF2', version 2: variable outlines) differs in framing and in blending:
//
//   cff2      := header topDICT globalSubrINDEX                         (then offset-addressed)
//   header    := major:u8 (= 2) minor:u8 hdrSize:u8 topDictLength:u16
//   INDEX     := count:u32 [offSize:u8 offset:offSize{count+1} data]
//   Top DICT  : CharStrings (17)  VariationStore (24: offset to length:u16 ItemVariationStore)
//               FDArray (12 36, required)  FDSelect (12 37, when there are several Font DICTs)
//   Private   : Subrs (19)  vsindex (22)  blend (23)
//   FDSelect  := … | 4 nRanges:u32 (first:u32 fd:u16){nRanges} sentinel:u32
//   charstrings have no width, endchar or return (a program ends with its data); vsindex (15)
//   picks the ItemVariationData, blend (16) adds region deltas to its n operands; the
//   argument stack holds 513.
//
// The CJK and Indic system fonts on macOS (Hiragino, Apple SD Gothic Neo, Kohinoor) and Noto
// CJK on Linux are CFF. Charstrings run in a bounded interpreter: an argument stack of 48,
// subroutine nesting of 10, an operation budget and a point budget per glyph. Hints are
// skipped (only their count matters, for hintmask lengths); widths come from hmtx. `seac`
// (endchar with four more arguments: an accented glyph from a base and an accent named by
// Standard Encoding codes) draws both glyphs, found through the charset, once deep:
//   charset   := 0 sid:u16{nGlyphs-1} | 1 (first:u16 nLeft:u8){…} | 2 (first:u16 nLeft:u16){…}
//                (offsets 0–2 in the Top DICT, key 15, name the predefined charsets)

import CodecCore

struct CFFTable: Sendable {
    let charStrings: CFFIndex
    let globalSubrs: CFFIndex
    /// Local subroutines of each Font DICT (one for name-keyed fonts).
    let localSubrs: [CFFIndex]
    /// Font DICT of each glyph, for CID-keyed fonts; nil means all use localSubrs[0].
    let fdSelect: [UInt8]?
    /// CFF2 only: the blend deltas' store, and each Font DICT's default vsindex.
    let isCFF2: Bool
    let variationStore: ItemVariationStore?
    let vsIndexes: [Int]
    /// The CFF table and the Top DICT's charset offset, for seac's glyph lookups (CFF1).
    let data: FontData
    let charsetOffset: Int

    static let maxStack = 48
    static let maxStackCFF2 = 513
    static let maxDepth = 10
    static let maxOperations = 1 << 17
    static let maxPoints = 1 << 16
    static let maxFontDicts = 256

    init(_ cff: FontData, numGlyphs: Int) throws(ParseFailure) {
        switch try cff.u8(0, "CFF.major") {
        case 1: try self.init(cff1: cff, numGlyphs: numGlyphs)
        case 2: try self.init(cff2: cff, numGlyphs: numGlyphs)
        default: throw cff.fail(0, "CFF.major", .mismatch(expected: "1 or 2"))
        }
    }

    private init(cff1 cff: FontData, numGlyphs: Int) throws(ParseFailure) {
        isCFF2 = false
        variationStore = nil
        vsIndexes = []
        data = cff
        let headerSize = Int(try cff.u8(2, "CFF.hdrSize"))
        guard headerSize >= 4 else { throw cff.fail(2, "CFF.hdrSize", .invalid("\(headerSize)")) }
        let names = try CFFIndex(cff, at: headerSize, "CFF.nameINDEX")
        let topDicts = try CFFIndex(cff, at: names.end, "CFF.topDictINDEX")
        let strings = try CFFIndex(cff, at: topDicts.end, "CFF.stringINDEX")
        globalSubrs = try CFFIndex(cff, at: strings.end, "CFF.globalSubrINDEX")
        guard topDicts.count >= 1 else { throw cff.fail(headerSize, "CFF.topDictINDEX", .invalid("empty")) }
        let top = try CFFDict(topDicts.item(0, "CFF.topDict"), "CFF.topDict")

        if let type = top.values[1206]?.first, type != 2 {
            throw cff.fail(0, "CFF.topDict.CharstringType", .invalid("\(type)"))
        }
        guard let charStringsOffset = try top.offset(17, "CFF.topDict.CharStrings") else {
            throw cff.fail(0, "CFF.topDict", .invalid("no CharStrings"))
        }
        charStrings = try CFFIndex(cff, at: charStringsOffset, "CFF.CharStrings")
        charsetOffset = top.values[15]?.first.flatMap { $0 >= 0 && $0 < Double(cff.count) ? Int($0) : nil } ?? 0

        if top.values[1230] != nil {
            // CID-keyed: an FDArray of Font DICTs, each with its own Private DICT.
            guard let fdArrayOffset = try top.offset(1236, "CFF.topDict.FDArray"),
                  let fdSelectOffset = try top.offset(1237, "CFF.topDict.FDSelect") else {
                throw cff.fail(0, "CFF.topDict", .invalid("CID font without FDArray/FDSelect"))
            }
            let fdArray = try CFFIndex(cff, at: fdArrayOffset, "CFF.FDArray")
            guard fdArray.count >= 1, fdArray.count <= Self.maxFontDicts else {
                throw cff.fail(fdArrayOffset, "CFF.FDArray", .limitExceeded("\(fdArray.count) Font DICTs"))
            }
            var subrs: [CFFIndex] = []
            for i in 0..<fdArray.count {
                let fd = try CFFDict(fdArray.item(i, "CFF.FDArray.item"), "CFF.fontDict")
                subrs.append(try Self.privateSubrs(cff, dict: fd))
            }
            localSubrs = subrs
            fdSelect = try Self.fdSelect(cff, at: fdSelectOffset, numGlyphs: min(numGlyphs, charStrings.count), fontDicts: fdArray.count)
        } else {
            localSubrs = [try Self.privateSubrs(cff, dict: top)]
            fdSelect = nil
        }
    }

    private init(cff2 cff: FontData, numGlyphs: Int) throws(ParseFailure) {
        isCFF2 = true
        data = cff
        charsetOffset = 0
        let headerSize = Int(try cff.u8(2, "CFF2.headerSize"))
        let topLength = Int(try cff.u16(3, "CFF2.topDictLength"))
        guard headerSize >= 5 else { throw cff.fail(2, "CFF2.headerSize", .invalid("\(headerSize)")) }
        let top = try CFFDict(cff.sub(headerSize, length: topLength, "CFF2.topDict"), "CFF2.topDict", cff2: true)
        globalSubrs = try CFFIndex(cff, at: headerSize + topLength, "CFF2.globalSubrINDEX", cff2: true)
        guard let charStringsOffset = try top.offset(17, "CFF2.topDict.CharStrings") else {
            throw cff.fail(0, "CFF2.topDict", .invalid("no CharStrings"))
        }
        charStrings = try CFFIndex(cff, at: charStringsOffset, "CFF2.CharStrings", cff2: true)
        if let storeOffset = try top.offset(24, "CFF2.topDict.VariationStore") {
            let length = Int(try cff.u16(storeOffset, "CFF2.VariationStore.length"))
            variationStore = try ItemVariationStore(try cff.sub(storeOffset + 2, length: length, "CFF2.VariationStore"))
        } else {
            variationStore = nil
        }
        let regionCounts = variationStore?.data.map(\.regionIndexes.count) ?? []
        guard let fdArrayOffset = try top.offset(1236, "CFF2.topDict.FDArray") else {
            throw cff.fail(0, "CFF2.topDict", .invalid("no FDArray"))
        }
        let fdArray = try CFFIndex(cff, at: fdArrayOffset, "CFF2.FDArray", cff2: true)
        guard fdArray.count >= 1, fdArray.count <= Self.maxFontDicts else {
            throw cff.fail(fdArrayOffset, "CFF2.FDArray", .limitExceeded("\(fdArray.count) Font DICTs"))
        }
        var subrs: [CFFIndex] = []
        var vsIndexes: [Int] = []
        for i in 0..<fdArray.count {
            let fd = try CFFDict(fdArray.item(i, "CFF2.FDArray.item"), "CFF2.fontDict", cff2: true)
            let (local, vsindex) = try Self.privateDict(cff, dict: fd, cff2: true, regionCounts: regionCounts)
            subrs.append(local)
            vsIndexes.append(vsindex)
        }
        localSubrs = subrs
        self.vsIndexes = vsIndexes
        if let fdSelectOffset = try top.offset(1237, "CFF2.topDict.FDSelect") {
            fdSelect = try Self.fdSelect(cff, at: fdSelectOffset, numGlyphs: min(numGlyphs, charStrings.count), fontDicts: fdArray.count)
        } else {
            fdSelect = nil
        }
    }

    /// The Private DICT's local subroutines (an empty INDEX when there are none).
    private static func privateSubrs(_ cff: FontData, dict: CFFDict) throws(ParseFailure) -> CFFIndex {
        try privateDict(cff, dict: dict, cff2: false).subrs
    }

    /// The Private DICT's local subroutines and (CFF2) default vsindex.
    private static func privateDict(_ cff: FontData, dict: CFFDict, cff2: Bool,
                                    regionCounts: [Int] = []) throws(ParseFailure) -> (subrs: CFFIndex, vsindex: Int) {
        guard let p = dict.values[18], p.count == 2 else { return (.empty, 0) }
        let size = try CFFDict.integer(p[0], cff, "CFF.Private.size")
        let offset = try CFFDict.integer(p[1], cff, "CFF.Private.offset")
        guard size > 0 else { return (.empty, 0) }
        let privateData = try cff.sub(offset, length: size, "CFF.Private")
        let priv = try CFFDict(privateData, "CFF.Private", cff2: cff2, regionCounts: regionCounts)
        let vsindex = try priv.values[22].flatMap(\.first).map { (v) throws(ParseFailure) in try CFFDict.integer(v, cff, "CFF2.Private.vsindex") } ?? 0
        guard let subrs = try priv.offset(19, "CFF.Private.Subrs") else { return (.empty, vsindex) }
        // Relative to the Private DICT, but may point past it, within the table.
        return (try CFFIndex(cff, at: offset + subrs, "CFF.Subrs", cff2: cff2), vsindex)
    }

    private static func fdSelect(_ cff: FontData, at offset: Int, numGlyphs: Int, fontDicts: Int) throws(ParseFailure) -> [UInt8] {
        var c = try cff.cursor(at: offset, "CFF.FDSelect")
        let format = try c.u8("CFF.FDSelect.format")
        var map = [UInt8](repeating: 0, count: numGlyphs)
        switch format {
        case 0:
            for g in 0..<numGlyphs { map[g] = try c.u8("CFF.FDSelect.fd") }
        case 3, 4:
            // Format 4 (CFF2): 32-bit glyph ids and range count, 16-bit Font DICT indexes.
            let wide = format == 4
            func glyphID(_ c: inout ByteCursor) throws(ParseFailure) -> Int {
                wide ? Int(try c.u32be("CFF.FDSelect.first")) : Int(try c.u16be("CFF.FDSelect.first"))
            }
            let ranges = wide ? Int(try c.u32be("CFF.FDSelect.nRanges")) : Int(try c.u16be("CFF.FDSelect.nRanges"))
            guard ranges >= 1 else { throw c.fail("CFF.FDSelect.nRanges", .invalid("0")) }
            var first = try glyphID(&c)
            guard first == 0 else { throw c.fail("CFF.FDSelect.first", .invalid("first range starts at \(first)")) }
            for _ in 0..<ranges {
                let fd = wide ? Int(try c.u16be("CFF.FDSelect.fd")) : Int(try c.u8("CFF.FDSelect.fd"))
                guard fd < fontDicts else { throw c.fail("CFF.FDSelect.fd", .invalid("Font DICT \(fd) of \(fontDicts)")) }
                let next = try glyphID(&c)
                guard next > first else { throw c.fail("CFF.FDSelect.first", .invalid("ranges out of order")) }
                if first < numGlyphs { for g in first..<min(next, numGlyphs) { map[g] = UInt8(fd) } }
                first = next
            }
        default:
            throw c.fail("CFF.FDSelect.format", .mismatch(expected: "0, 3 or 4"))
        }
        for fd in map where Int(fd) >= fontDicts {
            throw cff.fail(offset, "CFF.FDSelect.fd", .invalid("Font DICT \(fd) of \(fontDicts)"))
        }
        return map
    }

    /// The glyph's outline; for CFF2, blended with `scalars` (the variation store's region
    /// scalars at an instance: empty for the default).
    func outline(_ glyph: UInt16, scalars: [Float] = []) throws(ParseFailure) -> GlyphOutline {
        try outline(glyph, scalars: scalars, inSeac: false)
    }

    private func outline(_ glyph: UInt16, scalars: [Float], inSeac: Bool) throws(ParseFailure) -> GlyphOutline {
        let g = Int(glyph)
        guard g < charStrings.count else { return .empty }
        let fd = fdSelect.map { g < $0.count ? Int($0[g]) : 0 } ?? 0
        var machine = CharStringMachine(globalSubrs: globalSubrs, localSubrs: localSubrs[fd])
        if isCFF2 {
            machine.blending = CharStringMachine.Blending(store: variationStore, scalars: scalars, vsindex: vsIndexes[fd])
            machine.haveWidth = true
        }
        try machine.run(charStrings.item(g, "CFF.CharString"), depth: 0)
        machine.closeContour()
        guard let seac = machine.seac, !isCFF2 else { return GlyphOutline(contours: machine.contours) }
        // process_seac: the base, then the accent moved by (adx, ady); not inside another seac.
        let base = standardGlyph(seac.base), accent = standardGlyph(seac.accent)
        guard !inSeac, base != 0, accent != 0 else { throw data.fail(0, "CFF.seac", .invalid("glyph \(glyph)")) }
        var contours = machine.contours
        contours += try outline(UInt16(base), scalars: scalars, inSeac: true).contours
        for contour in try outline(UInt16(accent), scalars: scalars, inSeac: true).contours {
            contours.append(contour.map { GlyphPoint(x: $0.x + seac.dx, y: $0.y + seac.dy, onCurve: $0.onCurve, cubic: $0.cubic) })
        }
        return GlyphOutline(contours: contours)
    }

    /// The Standard Encoding code's glyph (std_code_to_glyph): its standard string's glyph by
    /// the charset; with the predefined ISOAdobe charset glyph and SID agree. 0: none.
    func standardGlyph(_ code: Int) -> Int {
        guard code >= 0, code < Self.standardEncoding.count else { return 0 }
        let sid = Int(Self.standardEncoding[code])
        guard sid != 0 else { return 0 }
        switch charsetOffset {
        case 0: return code <= 228 ? sid : 0
        case 1, 2: return 0
        default: break
        }
        let n = charStrings.count
        let at = charsetOffset
        guard let format = try? data.u8(at, "CFF.charset.format") else { return 0 }
        switch format {
        case 0:
            for glyph in 1..<max(n, 1) {
                guard let s = try? data.u16(at + 1 + (glyph - 1) * 2, "CFF.charset.sid") else { return 0 }
                if Int(s) == sid { return glyph }
            }
        case 1, 2:
            var glyph = 1
            var p = at + 1
            while glyph < n {
                guard let first = try? Int(data.u16(p, "CFF.charset.first")),
                      let left = try? (format == 1 ? Int(data.u8(p + 2, "CFF.charset.nLeft")) : Int(data.u16(p + 2, "CFF.charset.nLeft")))
                else { return 0 }
                if first <= sid && sid <= first + left { return glyph + (sid - first) }
                glyph += left + 1
                p += format == 1 ? 3 : 4
            }
        default:
            break
        }
        return 0
    }

    /// standard_encoding_to_sid: Standard Encoding code → standard string ID.
    static let standardEncoding: [UInt8] = [
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32,
        33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 64,
        65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83, 84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 96, 97, 98, 99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 0, 111, 112, 113, 114, 0, 115, 116, 117, 118, 119, 120, 121, 122, 0, 123,
        0, 124, 125, 126, 127, 128, 129, 130, 131, 0, 132, 133, 0, 134, 135, 136, 137, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 138, 0, 139, 0, 0, 0, 0, 140, 141, 142, 143, 0, 0, 0, 0, 0, 144, 0, 0, 0, 145, 0, 0, 146, 147, 148, 149, 0, 0, 0, 0,
    ]
}

/// A CFF INDEX, read on demand (CharStrings INDEXes of CJK fonts hold tens of thousands).
struct CFFIndex: Sendable {
    let count: Int
    private let offSize: Int
    private let table: FontData
    private let offsetsStart: Int
    /// Position of the byte before the first item (offsets are 1-based).
    private let dataBase: Int
    /// Table offset just past the INDEX.
    let end: Int

    static let empty = CFFIndex()

    private init() {
        count = 0
        offSize = 1
        table = FontData(ByteSlice([]))
        offsetsStart = 0
        dataBase = 0
        end = 0
    }

    /// `cff2`: the count is a u32.
    init(_ table: FontData, at offset: Int, _ rule: String, cff2: Bool = false) throws(ParseFailure) {
        self.table = table
        let countSize = cff2 ? 4 : 2
        count = cff2 ? Int(try table.u32(offset, rule + ".count")) : Int(try table.u16(offset, rule + ".count"))
        guard count > 0 else {
            offSize = 1
            offsetsStart = offset + countSize
            dataBase = offset + countSize
            end = offset + countSize
            return
        }
        offSize = Int(try table.u8(offset + countSize, rule + ".offSize"))
        guard (1...4).contains(offSize) else { throw table.fail(offset + countSize, rule + ".offSize", .invalid("\(offSize)")) }
        // The offsets must fit in the table (a u32 count could otherwise ask for terabytes).
        guard count < table.count / offSize else { throw table.fail(offset, rule + ".count", .invalid("\(count) items")) }
        offsetsStart = offset + countSize + 1
        dataBase = offsetsStart + (count + 1) * offSize - 1
        let first = try Self.readOffset(table, offsetsStart, offSize, rule)
        let last = try Self.readOffset(table, offsetsStart + count * offSize, offSize, rule)
        guard first == 1, last >= first, dataBase + last <= table.count else {
            throw table.fail(offset, rule, .invalid("offsets \(first)…\(last) for \(table.count - dataBase - 1) data bytes"))
        }
        end = dataBase + last
    }

    private static func readOffset(_ t: FontData, _ at: Int, _ size: Int, _ rule: String) throws(ParseFailure) -> Int {
        var c = try t.cursor(at: at, rule + ".offset")
        var v = 0
        for _ in 0..<size { v = v << 8 | Int(try c.u8(rule + ".offset")) }
        return v
    }

    func item(_ i: Int, _ rule: String) throws(ParseFailure) -> FontData {
        guard i >= 0, i < count else { throw table.fail(offsetsStart, rule, .invalid("item \(i) of \(count)")) }
        let start = try Self.readOffset(table, offsetsStart + i * offSize, offSize, rule)
        let stop = try Self.readOffset(table, offsetsStart + (i + 1) * offSize, offSize, rule)
        guard start >= 1, stop >= start, dataBase + stop <= end else {
            throw table.fail(offsetsStart + i * offSize, rule, .invalid("item \(i) spans \(start)…\(stop)"))
        }
        return try table.sub(dataBase + start, length: stop - start, rule)
    }
}

/// A Top, Font or Private DICT: operator → operands (two-byte operators as 1200 + second byte).
struct CFFDict {
    var values: [Int: [Double]] = [:]

    static let maxOperands = 48
    static let maxRealDigits = 64

    /// `cff2`: vsindex (22), blend (23) and VariationStore (24) are operators, and the stack
    /// holds 513. A blend (n defaults, n × k deltas, n; k the regions of the vsindex's
    /// ItemVariationData in `regionCounts`) leaves its defaults: the deltas only vary hinting.
    init(_ data: FontData, _ rule: String, cff2: Bool = false, regionCounts: [Int] = []) throws(ParseFailure) {
        var c = try data.cursor(at: 0, rule)
        var operands: [Double] = []
        var vsindex = 0
        let maxOperands = cff2 ? CFFTable.maxStackCFF2 : Self.maxOperands
        while !c.isAtEnd {
            let b0 = try c.u8(rule)
            switch b0 {
            case 23 where cff2:
                guard let last = operands.popLast(), last >= 0, last <= Double(maxOperands), last == last.rounded(),
                      vsindex < regionCounts.count else {
                    throw c.fail(rule + ".blend", .invalid("operands"))
                }
                let n = Int(last), k = regionCounts[vsindex]
                guard n * (k + 1) <= operands.count else { throw c.fail(rule + ".blend", .invalid("\(n) values of \(k) regions")) }
                operands.removeLast(n * k)
                continue
            case 22 where cff2:
                guard let v = operands.last, v >= 0, v <= 65535, v == v.rounded() else { throw c.fail(rule + ".vsindex", .invalid("operands")) }
                vsindex = Int(v)
                values[22] = operands
                operands.removeAll(keepingCapacity: true)
                continue
            case 24 where cff2:
                let op = b0 == 12 ? 1200 + Int(try c.u8(rule + ".escape")) : Int(b0)
                values[op] = operands
                operands.removeAll(keepingCapacity: true)
                continue
            case 0...21:
                let op = b0 == 12 ? 1200 + Int(try c.u8(rule + ".escape")) : Int(b0)
                values[op] = operands
                operands.removeAll(keepingCapacity: true)
                continue
            case 28: operands.append(Double(Int16(bitPattern: try c.u16be(rule))))
            case 29: operands.append(Double(Int32(bitPattern: try c.u32be(rule))))
            case 30: operands.append(try Self.real(&c, rule))
            case 32...246: operands.append(Double(Int(b0) - 139))
            case 247...250: operands.append(Double((Int(b0) - 247) * 256 + Int(try c.u8(rule)) + 108))
            case 251...254: operands.append(Double(-(Int(b0) - 251) * 256 - Int(try c.u8(rule)) - 108))
            default: throw c.fail(rule, .invalid("DICT byte \(b0)"))
            }
            guard operands.count <= maxOperands else { throw c.fail(rule, .limitExceeded("DICT operands")) }
        }
    }

    /// A real number: decimal nibbles (0–9 . E E- − end).
    private static func real(_ c: inout ByteCursor, _ rule: String) throws(ParseFailure) -> Double {
        var text = ""
        while true {
            let b = try c.u8(rule + ".real")
            for nibble in [b >> 4, b & 0xF] {
                switch nibble {
                case 0...9: text.unicodeScalars.append(Unicode.Scalar(48 + nibble))
                case 0xA: text += "."
                case 0xB: text += "E"
                case 0xC: text += "E-"
                case 0xE: text += "-"
                case 0xF: return Double(text) ?? 0
                default: throw c.fail(rule + ".real", .invalid("nibble \(nibble)"))
                }
            }
            guard text.utf8.count <= maxRealDigits else { throw c.fail(rule + ".real", .limitExceeded("real digits")) }
        }
    }

    /// A non-negative integer operand.
    static func integer(_ v: Double, _ data: FontData, _ rule: String) throws(ParseFailure) -> Int {
        guard v.isFinite, v >= 0, v <= Double(Int32.max), v == v.rounded() else { throw data.fail(0, rule, .invalid("\(v)")) }
        return Int(v)
    }

    func offset(_ op: Int, _ rule: String) throws(ParseFailure) -> Int? {
        guard let v = values[op] else { return nil }
        guard v.count == 1, v[0].isFinite, v[0] > 0, v[0] <= Double(Int32.max), v[0] == v[0].rounded() else {
            throw ParseFailure(offset: 0, rule: rule, reason: .invalid("operands \(v)"))
        }
        return Int(v[0])
    }
}

/// The Type 2 charstring interpreter.
struct CharStringMachine {
    /// CFF2: the deltas' store, the instance's region scalars and the current vsindex.
    struct Blending {
        let store: ItemVariationStore?
        let scalars: [Float]
        var vsindex: Int
        var seenVsindex = false
        var seenBlend = false

        init(store: ItemVariationStore?, scalars: [Float], vsindex: Int) {
            self.store = store
            self.scalars = scalars
            self.vsindex = vsindex
        }
    }

    let globalSubrs: CFFIndex
    let localSubrs: CFFIndex
    var blending: Blending?
    var contours: [[GlyphPoint]] = []
    var current: [GlyphPoint] = []
    var points = 0
    var stack: [Double] = []
    var x = 0.0, y = 0.0
    var stems = 0
    var haveWidth = false
    var operations = 0
    var finished = false
    var transient = [Double](repeating: 0, count: 32)
    /// endchar's seac arguments: the accent's offset and the base and accent codes.
    var seac: (dx: Double, dy: Double, base: Int, accent: Int)?

    init(globalSubrs: CFFIndex, localSubrs: CFFIndex) {
        self.globalSubrs = globalSubrs
        self.localSubrs = localSubrs
        stack.reserveCapacity(CFFTable.maxStack)
    }

    static func bias(_ count: Int) -> Int { count < 1240 ? 107 : count < 33900 ? 1131 : 32768 }

    // MARK: Path construction

    mutating func closeContour() {
        if current.count > 1, let first = current.first, let last = current.last,
           last.onCurve, first.x == last.x, first.y == last.y {
            current.removeLast()
        }
        if current.count > 1 { contours.append(current) }
        current.removeAll(keepingCapacity: true)
    }

    mutating func moveTo(_ dx: Double, _ dy: Double) throws(ParseFailure) {
        closeContour()
        x += dx
        y += dy
        try add(GlyphPoint(x: x, y: y, onCurve: true))
    }

    mutating func lineTo(_ dx: Double, _ dy: Double) throws(ParseFailure) {
        if current.isEmpty { try add(GlyphPoint(x: x, y: y, onCurve: true)) }  // implicit moveto (0, 0)
        x += dx
        y += dy
        try add(GlyphPoint(x: x, y: y, onCurve: true))
    }

    mutating func curveTo(_ dxa: Double, _ dya: Double, _ dxb: Double, _ dyb: Double, _ dxc: Double, _ dyc: Double) throws(ParseFailure) {
        if current.isEmpty { try add(GlyphPoint(x: x, y: y, onCurve: true)) }
        let x1 = x + dxa, y1 = y + dya
        let x2 = x1 + dxb, y2 = y1 + dyb
        x = x2 + dxc
        y = y2 + dyc
        try add(GlyphPoint(x: x1, y: y1, onCurve: false, cubic: true))
        try add(GlyphPoint(x: x2, y: y2, onCurve: false, cubic: true))
        try add(GlyphPoint(x: x, y: y, onCurve: true))
    }

    private mutating func add(_ p: GlyphPoint) throws(ParseFailure) {
        points += 1
        guard points <= CFFTable.maxPoints else { throw fail(.limitExceeded("\(points) points")) }
        guard p.x.isFinite, p.y.isFinite else { throw fail(.invalid("non-finite coordinate")) }
        current.append(p)
    }

    private func fail(_ reason: ParseFailure.Reason) -> ParseFailure {
        ParseFailure(offset: 0, rule: "CFF.CharString", reason: reason)
    }

    // MARK: Stack

    private mutating func push(_ v: Double) throws(ParseFailure) {
        guard stack.count < (blending == nil ? CFFTable.maxStack : CFFTable.maxStackCFF2) else { throw fail(.limitExceeded("argument stack")) }
        stack.append(v)
    }

    private mutating func pop() throws(ParseFailure) -> Double {
        guard let v = stack.popLast() else { throw fail(.invalid("stack underflow")) }
        return v
    }

    private func need(_ n: Int) throws(ParseFailure) {
        guard stack.count >= n else { throw fail(.invalid("operator needs \(n) arguments, has \(stack.count)")) }
    }

    /// The optional advance width before the first stack-clearing operator's arguments.
    private mutating func dropWidth(if extra: Bool) {
        if !haveWidth && extra && !stack.isEmpty { stack.removeFirst() }
        haveWidth = true
    }

    // MARK: Execution

    mutating func run(_ program: FontData, depth: Int) throws(ParseFailure) {
        guard depth <= CFFTable.maxDepth else { throw fail(.limitExceeded("subroutine nesting")) }
        var c = try program.cursor(at: 0, "CFF.CharString")
        while !c.isAtEnd && !finished {
            operations += 1
            guard operations <= CFFTable.maxOperations else { throw fail(.limitExceeded("charstring operations")) }
            let b0 = try c.u8("CFF.CharString")
            switch b0 {
            case 32...246: try push(Double(Int(b0) - 139))
            case 247...250: try push(Double((Int(b0) - 247) * 256 + Int(try c.u8("CFF.CharString")) + 108))
            case 251...254: try push(Double(-(Int(b0) - 251) * 256 - Int(try c.u8("CFF.CharString")) - 108))
            case 28: try push(Double(Int16(bitPattern: try c.u16be("CFF.CharString"))))
            case 255: try push(Double(Int32(bitPattern: try c.u32be("CFF.CharString"))) / 65536)

            case 1, 3, 18, 23:  // hstem vstem hstemhm vstemhm
                dropWidth(if: stack.count % 2 == 1)
                stems += stack.count / 2
                stack.removeAll(keepingCapacity: true)
            case 19, 20:  // hintmask cntrmask (arguments are implicit vstems)
                dropWidth(if: stack.count % 2 == 1)
                stems += stack.count / 2
                stack.removeAll(keepingCapacity: true)
                try c.skip((stems + 7) / 8, "CFF.CharString.hintmask")

            case 21:  // rmoveto
                dropWidth(if: stack.count > 2)
                try need(2)
                try moveTo(stack[0], stack[1])
                stack.removeAll(keepingCapacity: true)
            case 22:  // hmoveto
                dropWidth(if: stack.count > 1)
                try need(1)
                try moveTo(stack[0], 0)
                stack.removeAll(keepingCapacity: true)
            case 4:  // vmoveto
                dropWidth(if: stack.count > 1)
                try need(1)
                try moveTo(0, stack[0])
                stack.removeAll(keepingCapacity: true)

            case 5:  // rlineto {dx dy}+
                var i = 0
                while i + 1 < stack.count {
                    try lineTo(stack[i], stack[i + 1])
                    i += 2
                }
                stack.removeAll(keepingCapacity: true)
            case 6, 7:  // hlineto / vlineto: alternating
                var horizontal = b0 == 6
                for v in stack {
                    if horizontal { try lineTo(v, 0) } else { try lineTo(0, v) }
                    horizontal.toggle()
                }
                stack.removeAll(keepingCapacity: true)

            case 8:  // rrcurveto {dxa dya dxb dyb dxc dyc}+
                var i = 0
                while i + 5 < stack.count {
                    try curveTo(stack[i], stack[i + 1], stack[i + 2], stack[i + 3], stack[i + 4], stack[i + 5])
                    i += 6
                }
                stack.removeAll(keepingCapacity: true)
            case 24:  // rcurveline {curve}+ dxd dyd
                try need(8)
                var i = 0
                while i + 5 < stack.count - 2 {
                    try curveTo(stack[i], stack[i + 1], stack[i + 2], stack[i + 3], stack[i + 4], stack[i + 5])
                    i += 6
                }
                try lineTo(stack[i], stack[i + 1])
                stack.removeAll(keepingCapacity: true)
            case 25:  // rlinecurve {line}+ curve
                try need(8)
                var i = 0
                while i + 1 < stack.count - 6 {
                    try lineTo(stack[i], stack[i + 1])
                    i += 2
                }
                try curveTo(stack[i], stack[i + 1], stack[i + 2], stack[i + 3], stack[i + 4], stack[i + 5])
                stack.removeAll(keepingCapacity: true)
            case 26:  // vvcurveto dx1? {dya dxb dyb dyc}+
                var i = 0
                var dx1 = 0.0
                if stack.count % 2 == 1 { dx1 = stack[0]; i = 1 }
                while i + 3 < stack.count {
                    try curveTo(dx1, stack[i], stack[i + 1], stack[i + 2], 0, stack[i + 3])
                    dx1 = 0
                    i += 4
                }
                stack.removeAll(keepingCapacity: true)
            case 27:  // hhcurveto dy1? {dxa dxb dyb dxc}+
                var i = 0
                var dy1 = 0.0
                if stack.count % 2 == 1 { dy1 = stack[0]; i = 1 }
                while i + 3 < stack.count {
                    try curveTo(stack[i], dy1, stack[i + 1], stack[i + 2], stack[i + 3], 0)
                    dy1 = 0
                    i += 4
                }
                stack.removeAll(keepingCapacity: true)
            case 30, 31:  // vhcurveto / hvcurveto: alternating, optional last df
                var horizontal = b0 == 31
                var i = 0
                while i + 3 < stack.count {
                    let last = stack.count - i == 5 ? stack[i + 4] : 0
                    if horizontal {
                        try curveTo(stack[i], 0, stack[i + 1], stack[i + 2], last, stack[i + 3])
                    } else {
                        try curveTo(0, stack[i], stack[i + 1], stack[i + 2], stack[i + 3], last)
                    }
                    horizontal.toggle()
                    i += 4
                }
                stack.removeAll(keepingCapacity: true)

            case 15 where blending != nil:  // vsindex (once, before any blend)
                let v = try pop()
                guard var b = blending, !b.seenVsindex, !b.seenBlend, v >= 0, v <= 65535, v == v.rounded() else {
                    throw fail(.invalid("vsindex"))
                }
                b.vsindex = Int(v)
                b.seenVsindex = true
                blending = b
            case 16 where blending != nil:  // blend: n defaults, n × k deltas, n
                try blend()

            case 10, 29:  // callsubr / callgsubr
                let subrs = b0 == 10 ? localSubrs : globalSubrs
                let v = try pop()
                guard v.isFinite, abs(v) < 65536 else { throw fail(.invalid("subroutine \(v)")) }
                let index = Int(v) + Self.bias(subrs.count)
                guard index >= 0, index < subrs.count else { throw fail(.invalid("subroutine \(index) of \(subrs.count)")) }
                try run(subrs.item(index, "CFF.Subr"), depth: depth + 1)
            case 11:  // return
                return
            case 14:  // endchar; with four more arguments, seac (an accented glyph)
                dropWidth(if: stack.count & 1 == 1)
                if stack.count >= 4 {
                    let n = stack.count
                    // to_int truncates; codes outside Standard Encoding find no glyph.
                    func code(_ v: Double) -> Int { v.isFinite && abs(v) < 65536 ? Int(v) : -1 }
                    seac = (stack[n - 4], stack[n - 3], code(stack[n - 2]), code(stack[n - 1]))
                }
                stack.removeAll(keepingCapacity: true)
                closeContour()
                finished = true

            case 12:
                try escape(try c.u8("CFF.CharString.escape"))
            default:
                throw fail(.invalid("charstring operator \(b0)"))
            }
        }
    }

    /// HarfBuzz's blend: each default plus Σ scalar × delta over the vsindex's regions.
    private mutating func blend() throws(ParseFailure) {
        guard var b = blending else { return }
        let nv = try pop()
        guard nv >= 0, nv <= Double(CFFTable.maxStackCFF2), nv == nv.rounded() else { throw fail(.invalid("blend count \(nv)")) }
        let regions: [Int]
        if let store = b.store, b.vsindex < store.data.count {
            regions = store.data[b.vsindex].regionIndexes
        } else {
            throw fail(.invalid("blend without variation data \(b.vsindex)"))
        }
        let n = Int(nv), k = regions.count
        try need(n * (k + 1))
        let base = stack.count - n * (k + 1)
        if !b.scalars.isEmpty {
            for i in 0..<n {
                var delta = 0.0
                for j in 0..<k where regions[j] < b.scalars.count {
                    delta += Double(b.scalars[regions[j]]) * stack[base + n + i * k + j]
                }
                stack[base + i] += delta
            }
        }
        stack.removeLast(n * k)
        b.seenBlend = true
        blending = b
    }

    private mutating func escape(_ op: UInt8) throws(ParseFailure) {
        switch op {
        case 35:  // flex: two curves, then fd
            try need(13)
            let s = stack
            try curveTo(s[0], s[1], s[2], s[3], s[4], s[5])
            try curveTo(s[6], s[7], s[8], s[9], s[10], s[11])
            stack.removeAll(keepingCapacity: true)
        case 34:  // hflex dx1 dx2 dy2 dx3 dx4 dx5 dx6
            try need(7)
            let s = stack
            try curveTo(s[0], 0, s[1], s[2], s[3], 0)
            try curveTo(s[4], 0, s[5], -s[2], s[6], 0)
            stack.removeAll(keepingCapacity: true)
        case 36:  // hflex1 dx1 dy1 dx2 dy2 dx3 dx4 dx5 dy5 dx6
            try need(9)
            let s = stack
            try curveTo(s[0], s[1], s[2], s[3], s[4], 0)
            try curveTo(s[5], 0, s[6], s[7], s[8], -(s[1] + s[3] + s[7]))
            stack.removeAll(keepingCapacity: true)
        case 37:  // flex1 dx1 dy1 … dx5 dy5 d6
            try need(11)
            let s = stack
            let dx = s[0] + s[2] + s[4] + s[6] + s[8], dy = s[1] + s[3] + s[5] + s[7] + s[9]
            let horizontal = abs(dx) > abs(dy)
            try curveTo(s[0], s[1], s[2], s[3], s[4], s[5])
            try curveTo(s[6], s[7], s[8], s[9], horizontal ? s[10] : -dx, horizontal ? -dy : s[10])
            stack.removeAll(keepingCapacity: true)
        case 0:  // dotsection (deprecated)
            stack.removeAll(keepingCapacity: true)

        // Arithmetic and storage (rare; kept for completeness).
        case 3: let b = try pop(), a = try pop(); try push(a != 0 && b != 0 ? 1 : 0)
        case 4: let b = try pop(), a = try pop(); try push(a != 0 || b != 0 ? 1 : 0)
        case 5: let a = try pop(); try push(a == 0 ? 1 : 0)
        case 9: let a = try pop(); try push(abs(a))
        case 10: let b = try pop(), a = try pop(); try push(a + b)
        case 11: let b = try pop(), a = try pop(); try push(a - b)
        case 12:
            let b = try pop(), a = try pop()
            try push(b == 0 ? 0 : a / b)
        case 14: let a = try pop(); try push(-a)
        case 15: let b = try pop(), a = try pop(); try push(a == b ? 1 : 0)
        case 18: _ = try pop()
        case 20:
            let i = try pop(), v = try pop()
            guard i >= 0, i < 32 else { throw fail(.invalid("put \(i)")) }
            transient[Int(i)] = v
        case 21:
            let i = try pop()
            guard i >= 0, i < 32 else { throw fail(.invalid("get \(i)")) }
            try push(transient[Int(i)])
        case 22:
            let v2 = try pop(), v1 = try pop(), s2 = try pop(), s1 = try pop()
            try push(v1 <= v2 ? s1 : s2)
        case 23: try push(0.5)  // random: deterministic here
        case 24: let b = try pop(), a = try pop(); try push(a * b)
        case 26: let a = try pop(); try push(a >= 0 ? a.squareRoot() : 0)
        case 27: let a = try pop(); try push(a); try push(a)
        case 28: let b = try pop(), a = try pop(); try push(b); try push(a)
        case 29:
            let i = try pop()
            guard i.isFinite else { throw fail(.invalid("index \(i)")) }
            let k = max(0, Int(i))
            guard k < stack.count else { throw fail(.invalid("index \(k) of \(stack.count)")) }
            try push(stack[stack.count - 1 - k])
        case 30:
            let jv = try pop(), nv = try pop()
            guard nv.isFinite, jv.isFinite, nv >= 0, nv <= Double(stack.count) else { throw fail(.invalid("roll \(nv)")) }
            let n = Int(nv)
            if n > 0 {
                let j = ((Int(jv.truncatingRemainder(dividingBy: Double(n))) % n) + n) % n
                let top = Array(stack.suffix(n))
                stack.removeLast(n)
                stack.append(contentsOf: top.suffix(j) + top.prefix(n - j))
            }
        default:
            throw fail(.invalid("charstring operator 12 \(op)"))
        }
    }
}
