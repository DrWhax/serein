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
// The CJK and Indic system fonts on macOS (Hiragino, Apple SD Gothic Neo, Kohinoor) and Noto
// CJK on Linux are CFF. Charstrings run in a bounded interpreter: an argument stack of 48,
// subroutine nesting of 10, an operation budget and a point budget per glyph. Hints are
// skipped (only their count matters, for hintmask lengths); widths come from hmtx. `seac`
// (accented glyphs built from Standard Encoding names) is deprecated in OpenType and drawn as
// the base outline only.

import CodecCore

struct CFFTable: Sendable {
    let charStrings: CFFIndex
    let globalSubrs: CFFIndex
    /// Local subroutines of each Font DICT (one for name-keyed fonts).
    let localSubrs: [CFFIndex]
    /// Font DICT of each glyph, for CID-keyed fonts; nil means all use localSubrs[0].
    let fdSelect: [UInt8]?

    static let maxStack = 48
    static let maxDepth = 10
    static let maxOperations = 1 << 17
    static let maxPoints = 1 << 16
    static let maxFontDicts = 256

    init(_ cff: FontData, numGlyphs: Int) throws(ParseFailure) {
        let major = try cff.u8(0, "CFF.major")
        guard major == 1 else { throw cff.fail(0, "CFF.major", .mismatch(expected: "1")) }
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

    /// The Private DICT's local subroutines (an empty INDEX when there are none).
    private static func privateSubrs(_ cff: FontData, dict: CFFDict) throws(ParseFailure) -> CFFIndex {
        guard let p = dict.values[18], p.count == 2 else { return .empty }
        let size = try CFFDict.integer(p[0], cff, "CFF.Private.size")
        let offset = try CFFDict.integer(p[1], cff, "CFF.Private.offset")
        guard size > 0 else { return .empty }
        let privateData = try cff.sub(offset, length: size, "CFF.Private")
        let priv = try CFFDict(privateData, "CFF.Private")
        guard let subrs = try priv.offset(19, "CFF.Private.Subrs") else { return .empty }
        // Relative to the Private DICT, but may point past it, within the table.
        return try CFFIndex(cff, at: offset + subrs, "CFF.Subrs")
    }

    private static func fdSelect(_ cff: FontData, at offset: Int, numGlyphs: Int, fontDicts: Int) throws(ParseFailure) -> [UInt8] {
        var c = try cff.cursor(at: offset, "CFF.FDSelect")
        let format = try c.u8("CFF.FDSelect.format")
        var map = [UInt8](repeating: 0, count: numGlyphs)
        switch format {
        case 0:
            for g in 0..<numGlyphs { map[g] = try c.u8("CFF.FDSelect.fd") }
        case 3:
            let ranges = Int(try c.u16be("CFF.FDSelect.nRanges"))
            guard ranges >= 1 else { throw c.fail("CFF.FDSelect.nRanges", .invalid("0")) }
            var first = Int(try c.u16be("CFF.FDSelect.first"))
            guard first == 0 else { throw c.fail("CFF.FDSelect.first", .invalid("first range starts at \(first)")) }
            for _ in 0..<ranges {
                let fd = try c.u8("CFF.FDSelect.fd")
                let next = Int(try c.u16be("CFF.FDSelect.first"))
                guard next > first else { throw c.fail("CFF.FDSelect.first", .invalid("ranges out of order")) }
                for g in first..<min(next, numGlyphs) { map[g] = fd }
                first = next
            }
        default:
            throw c.fail("CFF.FDSelect.format", .mismatch(expected: "0 or 3"))
        }
        for fd in map where Int(fd) >= fontDicts {
            throw cff.fail(offset, "CFF.FDSelect.fd", .invalid("Font DICT \(fd) of \(fontDicts)"))
        }
        return map
    }

    func outline(_ glyph: UInt16) throws(ParseFailure) -> GlyphOutline {
        let g = Int(glyph)
        guard g < charStrings.count else { return .empty }
        let fd = fdSelect.map { g < $0.count ? Int($0[g]) : 0 } ?? 0
        var machine = CharStringMachine(globalSubrs: globalSubrs, localSubrs: localSubrs[fd])
        try machine.run(charStrings.item(g, "CFF.CharString"), depth: 0)
        machine.closeContour()
        return GlyphOutline(contours: machine.contours)
    }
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

    init(_ table: FontData, at offset: Int, _ rule: String) throws(ParseFailure) {
        self.table = table
        count = Int(try table.u16(offset, rule + ".count"))
        guard count > 0 else {
            offSize = 1
            offsetsStart = offset + 2
            dataBase = offset + 2
            end = offset + 2
            return
        }
        offSize = Int(try table.u8(offset + 2, rule + ".offSize"))
        guard (1...4).contains(offSize) else { throw table.fail(offset + 2, rule + ".offSize", .invalid("\(offSize)")) }
        offsetsStart = offset + 3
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

    init(_ data: FontData, _ rule: String) throws(ParseFailure) {
        var c = try data.cursor(at: 0, rule)
        var operands: [Double] = []
        while !c.isAtEnd {
            let b0 = try c.u8(rule)
            switch b0 {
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
            guard operands.count <= Self.maxOperands else { throw c.fail(rule, .limitExceeded("DICT operands")) }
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
    let globalSubrs: CFFIndex
    let localSubrs: CFFIndex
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
        guard stack.count < CFFTable.maxStack else { throw fail(.limitExceeded("argument stack")) }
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

            case 10, 29:  // callsubr / callgsubr
                let subrs = b0 == 10 ? localSubrs : globalSubrs
                let v = try pop()
                guard v.isFinite, abs(v) < 65536 else { throw fail(.invalid("subroutine \(v)")) }
                let index = Int(v) + Self.bias(subrs.count)
                guard index >= 0, index < subrs.count else { throw fail(.invalid("subroutine \(index) of \(subrs.count)")) }
                try run(subrs.item(index, "CFF.Subr"), depth: depth + 1)
            case 11:  // return
                return
            case 14:  // endchar (4 more arguments: seac, base drawn only)
                dropWidth(if: stack.count == 1 || stack.count == 5)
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
