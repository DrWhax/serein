// The AAT tracking table: size-dependent extra advance per glyph, in font units.
//
//   trak := version:Fixed format:u16 horizOffset:Offset16 vertOffset:Offset16 reserved:u16
//   trackData := nTracks:u16 nSizes:u16 sizeTableOffset:Offset32 trackEntry{nTracks}
//     trackEntry := track:Fixed nameIndex:u16 offset:Offset16 (→ per-size values:i16{nSizes})
//   sizeTable := size:Fixed{nSizes}
// Offsets are from the start of the table. Only horizontal data is read.

import CodecCore

struct TrackingTable: Sendable {
    /// Sizes in points, ascending, and per track (value, per-size font units).
    let sizes: [Double]
    let tracks: [(track: Double, values: [Double])]

    init?(_ t: FontData) {
        guard (try? t.u32(0, "trak.version")) == 0x0001_0000, let horiz = try? Int(t.u16(6, "trak.horizOffset")), horiz > 0,
              let nTracks = try? Int(t.u16(horiz, "trak.nTracks")), let nSizes = try? Int(t.u16(horiz + 2, "trak.nSizes")),
              let sizeOffset = try? Int(t.u32(horiz + 4, "trak.sizeTableOffset")), nTracks > 0, nSizes > 0, nSizes <= 256, nTracks <= 64 else { return nil }
        var sizes: [Double] = []
        for i in 0..<nSizes {
            guard let s = try? t.u32(sizeOffset + 4 * i, "trak.size") else { return nil }
            sizes.append(Double(Int32(bitPattern: s)) / 65536)
        }
        var tracks: [(Double, [Double])] = []
        for k in 0..<nTracks {
            let at = horiz + 8 + 8 * k
            guard let track = try? t.u32(at, "trak.track"), let offset = try? Int(t.u16(at + 6, "trak.offset")) else { return nil }
            var values: [Double] = []
            for i in 0..<nSizes {
                guard let v = try? t.i16(offset + 2 * i, "trak.value") else { return nil }
                values.append(Double(v))
            }
            tracks.append((Double(Int32(bitPattern: track)) / 65536, values))
        }
        self.sizes = sizes
        self.tracks = tracks
    }

    /// TrackData::get_tracking for the normal track (0) at `ptem` points, in font units, with
    /// HarfBuzz's single-precision arithmetic: the extra advance HarfBuzz's `trak` step adds.
    func harfBuzzTracking(ptem: Float) -> Float {
        func value(_ v: [Double]) -> Float {
            let sizes = self.sizes.map(Float.init), values = v.map(Float.init)
            if sizes.count == 1 { return values[0] }
            var i = 0
            while i < sizes.count && sizes[i] < ptem { i += 1 }
            if i == 0 { return values[0] }
            if i == sizes.count { return values[sizes.count - 1] }
            if sizes[i] == ptem { return values[i] }
            var s0 = sizes[i - 1], s1 = sizes[i], v0 = values[i - 1], v1 = values[i]
            if s1 < s0 { swap(&s0, &s1); swap(&v0, &v1) }
            if ptem < s0 { return v0 }
            if ptem > s1 { return v1 }
            if s0 == s1 { return (v0 + v1) * 0.5 }
            let t = (ptem - s0) / (s1 - s0)
            return v0 + t * (v1 - v0)
        }
        if tracks.count == 1 { return value(tracks[0].values) }
        let track: Float = 0
        var i = 0, j = tracks.count - 1
        while i + 1 < tracks.count && Float(tracks[i + 1].track) <= track { i += 1 }
        while j > 0 && Float(tracks[j - 1].track) >= track { j -= 1 }
        if i == j { return value(tracks[i].values) }
        let t0 = Float(tracks[i].track), t1 = Float(tracks[j].track)
        let a = value(tracks[i].values), b = value(tracks[j].values)
        if t0 == t1 { return (a + b) * 0.5 }
        let t = (track - t0) / (t1 - t0)
        return a + t * (b - a)
    }

    /// The tracking of the track nearest to normal (0) at `size`, interpolated between sizes
    /// and held at the end values.
    func value(atSize size: Double) -> Double {
        guard let track = tracks.min(by: { abs($0.track) < abs($1.track) }) else { return 0 }
        let v = track.values
        if size <= sizes[0] { return v[0] }
        for i in 1..<sizes.count where size <= sizes[i] {
            let t = (size - sizes[i - 1]) / (sizes[i] - sizes[i - 1])
            return v[i - 1] + t * (v[i] - v[i - 1])
        }
        return v[v.count - 1]
    }
}
