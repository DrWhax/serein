// sbix: per-strike glyph bitmaps (Serein's emoji fonts embed PNGs).
//
//   sbix   := version:u16{1} flags:u16 numStrikes:u32 strikeOffset:Offset32{numStrikes}
//   strike := ppem:u16 ppi:u16 glyphDataOffset:Offset32{numGlyphs+1}
//   glyph  := originOffsetX:i16 originOffsetY:i16 graphicType:FontTag data:u8{…}
//
// The image bytes are returned as-is; ImagePNG decodes them.

public import CodecCore

struct SbixTable: Sendable {
    struct Strike: Sendable {
        let ppem: Int
        let data: FontData
        let offsets: [Int]
    }
    let strikes: [Strike]

    init(_ t: FontData, numGlyphs: Int) throws(ParseFailure) {
        let n = Int(try t.u32(4, "sbix.numStrikes"))
        guard n <= 64 else { throw t.fail(4, "sbix.numStrikes", .limitExceeded("\(n)")) }
        var strikes: [Strike] = []
        for i in 0..<n {
            let s = try t.sub(Int(try t.u32(8 + 4 * i, "sbix.strikeOffset")), "sbix.strike")
            let ppem = Int(try s.u16(0, "sbix.ppem"))
            var c = try s.cursor(at: 4, "sbix.glyphDataOffsets")
            var offsets: [Int] = []
            offsets.reserveCapacity(numGlyphs + 1)
            for _ in 0...numGlyphs { offsets.append(Int(try c.u32be("sbix.glyphDataOffset"))) }
            strikes.append(Strike(ppem: ppem, data: s, offsets: offsets))
        }
        self.strikes = strikes.sorted { $0.ppem < $1.ppem }
    }
}

/// A glyph's bitmap from the sbix strike best suited to a pixel size.
public struct GlyphBitmap: Sendable {
    /// The strike's pixels per em.
    public let ppem: Int
    /// The image's bottom-left corner relative to the glyph origin, in strike pixels.
    public let originX: Int
    public let originY: Int
    public let graphicType: FontTag
    public let data: [UInt8]
}

extension OpenTypeFont {
    /// The bitmap for `glyph` from the smallest strike at least `pixelsPerEm` (or the largest),
    /// following 'dupe' references once.
    public func bitmap(_ glyph: UInt16, pixelsPerEm: Double) throws(ParseFailure) -> GlyphBitmap? {
        guard let sbix = bitmaps, !sbix.strikes.isEmpty else { return nil }
        let strike = sbix.strikes.first { Double($0.ppem) >= pixelsPerEm } ?? sbix.strikes[sbix.strikes.count - 1]
        var g = Int(glyph)
        for _ in 0..<2 {
            guard g + 1 < strike.offsets.count else { return nil }
            let start = strike.offsets[g], end = strike.offsets[g + 1]
            guard end - start > 8 else { return nil }
            let d = try strike.data.sub(start, length: end - start, "sbix.glyphData")
            let type = try d.tag(4, "sbix.graphicType")
            if type == FontTag("dupe") {
                g = Int(try d.u16(8, "sbix.dupe"))
                continue
            }
            return GlyphBitmap(ppem: strike.ppem, originX: Int(try d.i16(0, "sbix.originOffsetX")),
                               originY: Int(try d.i16(2, "sbix.originOffsetY")), graphicType: type,
                               data: try d.sub(8, "sbix.data").slice.copyBytes())
        }
        return nil
    }
}
