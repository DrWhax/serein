// An OpenType / TrueType font (ISO/IEC 14496-22), or one face of a collection.
//
//   sfnt      := sfntVersion:u32{0x00010000 | 'true' | 'OTTO'} numTables:u16 searchRange:u16
//                entrySelector:u16 rangeShift:u16 tableRecord{numTables}
//   tableRecord := tag:u32 checksum:u32 offset:u32 length:u32
//   ttc       := 'ttcf' majorVersion:u16 minorVersion:u16 numFonts:u32 offset:u32{numFonts} …
//
// Only fonts Serein ships or reads from fixed system paths are parsed here (trusted input);
// the untrusted input is the text. Parsing is still bounded and total: a malformed font is a
// `ParseFailure`, never a trap.

public import CodecCore

public final class OpenTypeFont: Sendable {
    public let unitsPerEm: Int
    public let numGlyphs: Int
    /// hhea metrics, font units (descender is negative).
    public let ascender: Int
    public let descender: Int
    public let lineGap: Int
    /// OS/2 metrics when present (CSS normal line-height uses hhea on macOS and typo/win elsewhere).
    public let os2: OS2?
    public let postScriptName: String?

    let tables: [FontTag: FontData]
    let advances: [UInt16]
    let leftSideBearings: [Int16]
    let cmap: CharacterMap
    public let gdef: GlyphDefinitions
    let gsub: LayoutTable?
    let kern: KernTable?
    let gpos: LayoutTable?
    /// AAT `morx` and `kerx` (Apple fonts; HarfBuzz prefers morx over GSUB when present).
    let morx: MorxTable?
    let kerx: KernTable?
    let ankr: AnchorPointTable?
    let glyphs: GlyphOutlines?
    let cff: CFFTable?
    let bitmaps: SbixTable?
    let variations: FontVariations?
    let trak: TrackingTable?
    /// Whether the font has a `STAT` table (with `trak`, HarfBuzz's sign of a modern font
    /// whose tracking applies by default).
    let hasStyleAttributes: Bool
    /// Normalised variation coordinates, one per fvar axis (empty: the default instance).
    public let coordinates: [Double]
    /// HVAR's region scalars at `coordinates` (empty without HVAR or at the default instance).
    let advanceScalars: [Float]
    /// CFF2's region scalars at `coordinates` (empty likewise).
    let outlineScalars: [Float]
    /// GDEF's store and region scalars at `coordinates`, for GPOS deltas (nil likewise).
    let layoutVariations: LayoutVariations?

    public struct OS2: Sendable {
        public let typoAscender: Int
        public let typoDescender: Int
        public let typoLineGap: Int
        public let winAscent: Int
        public let winDescent: Int
        public let useTypoMetrics: Bool
        /// usWeightClass (CSS font-weight, 1–1000).
        public var weightClass = 400
        public let xHeight: Int?
        public let capHeight: Int?
    }

    /// Faces in a font file: numFonts of a collection, else 1.
    public static func faceCount(bytes: [UInt8]) -> Int {
        let file = FontData(ByteSlice(bytes))
        guard (try? file.tag(0, "sfntVersion")) == FontTag("ttcf"), let n = try? file.u32(8, "ttc.numFonts") else { return 1 }
        return Int(min(n, 4096))
    }

    public convenience init(bytes: [UInt8], index: Int = 0) throws(ParseFailure) {
        try self.init(data: FontData(ByteSlice(bytes)), index: index)
    }

    init(data file: FontData, index: Int) throws(ParseFailure) {
        var header = 0
        if try file.tag(0, "sfntVersion") == FontTag("ttcf") {
            let count = Int(try file.u32(8, "ttc.numFonts"))
            guard index >= 0, index < count else { throw file.fail(8, "ttc.numFonts", .invalid("face \(index) of \(count)")) }
            header = Int(try file.u32(12 + 4 * index, "ttc.offset"))
        } else if index != 0 {
            throw file.fail(0, "sfntVersion", .invalid("face \(index) of a single font"))
        }
        let version = try file.u32(header, "sfntVersion")
        guard version == 0x0001_0000 || version == FontTag("true").value || version == FontTag("OTTO").value else {
            throw file.fail(header, "sfntVersion", .mismatch(expected: "0x00010000, 'true' or 'OTTO'"))
        }
        let numTables = Int(try file.u16(header + 4, "numTables"))
        var tables: [FontTag: FontData] = [:]
        for i in 0..<numTables {
            let record = header + 12 + 16 * i
            let tag = try file.tag(record, "tableRecord.tag")
            let offset = Int(try file.u32(record + 8, "tableRecord.offset"))
            let length = Int(try file.u32(record + 12, "tableRecord.length"))
            tables[tag] = try file.sub(offset, length: length, "table \(tag)")
        }
        func required(_ tag: String) throws(ParseFailure) -> FontData {
            guard let t = tables[FontTag(tag)] else { throw file.fail(header, "tableDirectory", .invalid("no '\(tag)' table")) }
            return t
        }

        // head
        let head = try required("head")
        unitsPerEm = Int(try head.u16(18, "head.unitsPerEm"))
        guard (16...16384).contains(unitsPerEm) else { throw head.fail(18, "head.unitsPerEm", .invalid("\(unitsPerEm)")) }
        let indexToLocFormat = try head.i16(50, "head.indexToLocFormat")

        // maxp
        numGlyphs = Int(try required("maxp").u16(4, "maxp.numGlyphs"))

        // hhea + hmtx
        let hhea = try required("hhea")
        ascender = Int(try hhea.i16(4, "hhea.ascender"))
        descender = Int(try hhea.i16(6, "hhea.descender"))
        lineGap = Int(try hhea.i16(8, "hhea.lineGap"))
        let numberOfHMetrics = Int(try hhea.u16(34, "hhea.numberOfHMetrics"))
        guard numberOfHMetrics >= 1, numberOfHMetrics <= numGlyphs else {
            throw hhea.fail(34, "hhea.numberOfHMetrics", .invalid("\(numberOfHMetrics) of \(numGlyphs) glyphs"))
        }
        let hmtx = try required("hmtx")
        var advances: [UInt16] = []
        var lsbs: [Int16] = []
        advances.reserveCapacity(numGlyphs)
        lsbs.reserveCapacity(numGlyphs)
        var c = try hmtx.cursor(at: 0, "hmtx")
        for _ in 0..<numberOfHMetrics {
            advances.append(try c.u16be("hmtx.advanceWidth"))
            lsbs.append(Int16(bitPattern: try c.u16be("hmtx.lsb")))
        }
        let last = advances[numberOfHMetrics - 1]
        for _ in numberOfHMetrics..<numGlyphs {
            advances.append(last)
            lsbs.append(c.remaining >= 2 ? Int16(bitPattern: try c.u16be("hmtx.leftSideBearings")) : 0)
        }
        self.advances = advances
        self.leftSideBearings = lsbs

        // OS/2
        var fontPage: UInt16 = 0
        if let t = tables[FontTag("OS/2")], t.count >= 78 {
            let version = try t.u16(0, "OS/2.version")
            let selection = try t.u16(62, "OS/2.fsSelection")
            if version == 0 { fontPage = selection & 0xFF00 }
            var o = OS2(typoAscender: Int(try t.i16(68, "OS/2.sTypoAscender")),
                      typoDescender: Int(try t.i16(70, "OS/2.sTypoDescender")),
                      typoLineGap: Int(try t.i16(72, "OS/2.sTypoLineGap")),
                      winAscent: Int(try t.u16(74, "OS/2.usWinAscent")),
                      winDescent: Int(try t.u16(76, "OS/2.usWinDescent")),
                      useTypoMetrics: selection & 0x80 != 0,
                      xHeight: version >= 2 && t.count >= 90 ? Int(try t.i16(86, "OS/2.sxHeight")) : nil,
                      capHeight: version >= 2 && t.count >= 90 ? Int(try t.i16(88, "OS/2.sCapHeight")) : nil)
            o.weightClass = Int(try t.u16(4, "OS/2.usWeightClass"))
            os2 = o
        } else {
            os2 = nil
        }

        cmap = try CharacterMap(required("cmap"), fontPage: fontPage)
        postScriptName = tables[FontTag("name")].flatMap { try? NameTable.postScriptName($0) }
        gdef = try tables[FontTag("GDEF")].map { (t) throws(ParseFailure) in try GlyphDefinitions(t) } ?? GlyphDefinitions()
        gsub = try tables[FontTag("GSUB")].map { (t) throws(ParseFailure) in try LayoutTable(t, kind: .substitution) }
        gpos = try tables[FontTag("GPOS")].map { (t) throws(ParseFailure) in try LayoutTable(t, kind: .positioning) }
        kern = tables[FontTag("kern")].flatMap { KernTable($0) }
        if let loca = tables[FontTag("loca")], let glyf = tables[FontTag("glyf")] {
            glyphs = try GlyphOutlines(loca: loca, glyf: glyf, longOffsets: indexToLocFormat == 1, numGlyphs: numGlyphs)
        } else {
            glyphs = nil
        }
        let glyphCount = numGlyphs
        // glyf, then CFF2, then CFF (HarfBuzz's order).
        cff = glyphs != nil ? nil : try (tables[FontTag("CFF2")] ?? tables[FontTag("CFF ")]).map { (t) throws(ParseFailure) in try CFFTable(t, numGlyphs: glyphCount) }
        bitmaps = try tables[FontTag("sbix")].map { (t) throws(ParseFailure) in try SbixTable(t, numGlyphs: glyphCount) }
        morx = tables[FontTag("morx")].flatMap { MorxTable($0, feat: tables[FontTag("feat")], ltag: tables[FontTag("ltag")], numGlyphs: glyphCount) }
        kerx = tables[FontTag("kerx")].flatMap { KernTable(kerx: $0, numGlyphs: glyphCount) }
        ankr = tables[FontTag("ankr")].flatMap { AnchorPointTable($0, numGlyphs: glyphCount) }
        variations = FontVariations(tables: tables)
        trak = tables[FontTag("trak")].flatMap(TrackingTable.init)
        hasStyleAttributes = tables[FontTag("STAT")] != nil
        coordinates = []
        advanceScalars = []
        outlineScalars = []
        layoutVariations = nil
        self.tables = tables
    }

    private init(_ b: OpenTypeFont, coordinates: [Double]) {
        unitsPerEm = b.unitsPerEm
        numGlyphs = b.numGlyphs
        // MVAR deltas, rounded to font units. As HarfBuzz, 'hasc'/'hdsc'/'hlgp' vary hhea's
        // values as well as OS/2's typo ones.
        let mvar = coordinates.isEmpty ? nil : b.variations?.mvar
        let metricScalars = mvar?.store.scalars(coordinates) ?? []
        func delta(_ tag: String) -> Int { mvar.map { Int($0.delta(tag, scalars: metricScalars).rounded()) } ?? 0 }
        ascender = b.ascender + delta("hasc")
        descender = b.descender + delta("hdsc")
        lineGap = b.lineGap + delta("hlgp")
        os2 = b.os2.map { o in
            var v = OS2(typoAscender: o.typoAscender + delta("hasc"), typoDescender: o.typoDescender + delta("hdsc"),
                        typoLineGap: o.typoLineGap + delta("hlgp"), winAscent: o.winAscent + delta("hcla"),
                        winDescent: o.winDescent + delta("hcld"), useTypoMetrics: o.useTypoMetrics,
                        xHeight: o.xHeight.map { $0 + delta("xhgt") }, capHeight: o.capHeight.map { $0 + delta("cpht") })
            v.weightClass = o.weightClass
            return v
        }
        advanceScalars = coordinates.isEmpty ? [] : b.variations?.hvar?.store.scalars(coordinates) ?? []
        outlineScalars = coordinates.isEmpty ? [] : b.cff?.variationStore?.scalars(coordinates) ?? []
        layoutVariations = coordinates.isEmpty ? nil : b.gdef.variationStore.map { LayoutVariations(store: $0, scalars: $0.scalars(coordinates)) }
        postScriptName = b.postScriptName
        tables = b.tables
        advances = b.advances
        leftSideBearings = b.leftSideBearings
        cmap = b.cmap
        gdef = b.gdef
        gsub = b.gsub
        kern = b.kern
        gpos = b.gpos
        morx = b.morx
        kerx = b.kerx
        ankr = b.ankr
        glyphs = b.glyphs
        cff = b.cff
        bitmaps = b.bitmaps
        variations = b.variations
        trak = b.trak
        hasStyleAttributes = b.hasStyleAttributes
        self.coordinates = coordinates
    }

    /// Variation axes (fvar): tag, minimum, default, maximum.
    public var axes: [(tag: FontTag, min: Double, defaultValue: Double, max: Double)] {
        (variations?.axes ?? []).map { ($0.tag, $0.min, $0.defaultValue, $0.max) }
    }

    /// The instance at user coordinates (e.g. ["wght": 600]); self when nothing varies.
    public func instance(_ user: [FontTag: Double]) -> OpenTypeFont {
        guard let variations else { return self }
        let coords = variations.normalize(user)
        guard coords.contains(where: { $0 != 0 }) else { return variations.axes.isEmpty || coordinates.isEmpty ? self : OpenTypeFont(self, coordinates: []) }
        return OpenTypeFont(self, coordinates: coords)
    }

    var vary: GlyphOutlines.Vary? {
        guard coordinates.contains(where: { $0 != 0 }), let gvar = variations?.gvar else { return nil }
        return GlyphOutlines.Vary(gvar: gvar, coords: coordinates)
    }

    /// The nominal glyph for a code point (0, .notdef, when the font lacks it).
    public func glyph(for scalar: Unicode.Scalar) -> UInt16 { cmap.glyph(scalar.value) }

    /// The glyph for a code point followed by a variation selector (cmap format 14), if any.
    public func glyph(for scalar: Unicode.Scalar, variationSelector: Unicode.Scalar) -> UInt16? {
        cmap.variant(scalar.value, selector: variationSelector.value)
    }

    public func hasGlyph(for scalar: Unicode.Scalar) -> Bool { cmap.glyph(scalar.value) != 0 }

    /// Horizontal advance, font units.
    public func advance(_ glyph: UInt16) -> Int {
        let base = Int(glyph) < advances.count ? Int(advances[Int(glyph)]) : 0
        guard !coordinates.isEmpty else { return base }
        if let hvar = variations?.hvar {
            // The varied advance rounds as a whole (hb-shape: 500 − 4.5 → 496).
            return Int((Float(base) + hvar.advanceDelta(glyph, scalars: advanceScalars)).rounded())
        }
        guard let vary, let glyphs else { return base }
        return base + Int(glyphs.advanceDelta(glyph, vary: vary).rounded())
    }

    public var hasColorBitmaps: Bool { bitmaps != nil }

    /// CoreText draws Apple Color Emoji larger at text sizes (CTFont's own metrics, so Chromium
    /// on macOS too): 1.25× up to 16 pt, easing back to 1× at 24 pt.
    var isAppleColorEmoji: Bool { postScriptName == "AppleColorEmoji" && bitmaps != nil }

    /// The size glyphs are drawn and measured at for a requested size.
    public func renderedSize(_ size: Double) -> Double {
        guard isAppleColorEmoji else { return size }
        if size <= 16 { return size * 1.25 }
        if size < 24 { return 20 + (size - 16) / 2 }
        return size
    }

    /// A shaped advance (font units) at `size`, in points. Apple Color Emoji, as CTFont: at the
    /// rendered size, with its `trak` tracking for the requested size, rounded to a whole point.
    public func scaledAdvance(_ units: Int, size: Double) -> Double {
        guard isAppleColorEmoji else { return Double(units) * size / Double(unitsPerEm) }
        let tracking = trak?.value(atSize: size) ?? 0
        return ((Double(units) + tracking) * renderedSize(size) / Double(unitsPerEm)).rounded()
    }

    public func hasTable(_ tag: String) -> Bool { tables[FontTag(tag)] != nil }
}

enum NameTable {
    /// nameID 6 (PostScript name), from a Macintosh Roman or Windows Unicode record.
    static func postScriptName(_ t: FontData) throws(ParseFailure) -> String? {
        let count = Int(try t.u16(2, "name.count"))
        let storage = Int(try t.u16(4, "name.storageOffset"))
        for i in 0..<count {
            let r = 6 + 12 * i
            let platform = try t.u16(r, "name.platformID")
            let nameID = try t.u16(r + 6, "name.nameID")
            guard nameID == 6 else { continue }
            let length = Int(try t.u16(r + 8, "name.length"))
            let offset = Int(try t.u16(r + 10, "name.offset"))
            let bytes = try t.sub(storage + offset, length: length, "name.string").slice.copyBytes()
            if platform == 1 {
                return String(decoding: bytes, as: UTF8.self)
            }
            if platform == 3 || platform == 0 {
                var units: [UInt16] = []
                var j = 0
                while j + 1 < bytes.count {
                    units.append(UInt16(bytes[j]) << 8 | UInt16(bytes[j + 1]))
                    j += 2
                }
                return String(decoding: units, as: UTF16.self)
            }
        }
        return nil
    }
}
