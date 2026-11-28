#if os(Linux)
import CodecCore
import Foundation

/// Converts already-decoded planar video to straight RGBA for the Qt window.
public enum VideoRenderer {
    private static let pq = HDRToneMap(pq: true, bt2020: true), hlg = HDRToneMap(pq: false, bt2020: true)

    /// Fast fixed-point 8-bit limited-range NV12 → RGBA (or native Qt RGB32 BGRA when `bgra` is true).
    static func nv12Image(width: Int, height: Int, nv12: [UInt8], mirrored: Bool = false, bgra: Bool = false) -> RGBAImage? {
        let w = width & ~1, h = height & ~1
        let ySize = width * height
        guard w >= 2, h >= 2, nv12.count >= ySize + (h >> 1) * w else { return nil }
        let bt709 = height >= 720
        let rv: Int32 = bt709 ? 459 : 409
        let gu: Int32 = bt709 ? 55 : 100
        let gv: Int32 = bt709 ? 136 : 208
        let bu: Int32 = bt709 ? 541 : 516
        let rOff = bgra ? 2 : 0
        let bOff = bgra ? 0 : 2
        @inline(__always) func clamp(_ v: Int32) -> UInt8 {
            v <= 0 ? 0 : (v >= 255 ? 255 : UInt8(truncatingIfNeeded: v))
        }
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for cy in 0..<(h >> 1) {
            let y0 = cy << 1
            let y1 = y0 + 1
            let yRow0 = y0 * width
            let yRow1 = y1 * width
            let uvRow = ySize + cy * w
            let outRow0 = y0 * w * 4
            let outRow1 = y1 * w * 4
            for cx in 0..<(w >> 1) {
                let x0 = cx << 1
                let u = Int32(nv12[uvRow + x0]) &- 128
                let v = Int32(nv12[uvRow + x0 + 1]) &- 128
                let dr = rv &* v &+ 128
                let dg = -(gu &* u &+ gv &* v) &+ 128
                let db = bu &* u &+ 128

                let mx0 = mirrored ? (w - 1 - x0) : x0
                let mx1 = mirrored ? (mx0 - 1) : (x0 + 1)

                let o00 = outRow0 + mx0 * 4
                let c00 = (Int32(nv12[yRow0 + x0]) &- 16) &* 298
                rgba[o00 + rOff] = clamp((c00 &+ dr) >> 8)
                rgba[o00 + 1] = clamp((c00 &+ dg) >> 8)
                rgba[o00 + bOff] = clamp((c00 &+ db) >> 8)

                let o01 = outRow0 + mx1 * 4
                let c01 = (Int32(nv12[yRow0 + x0 + 1]) &- 16) &* 298
                rgba[o01 + rOff] = clamp((c01 &+ dr) >> 8)
                rgba[o01 + 1] = clamp((c01 &+ dg) >> 8)
                rgba[o01 + bOff] = clamp((c01 &+ db) >> 8)

                let o10 = outRow1 + mx0 * 4
                let c10 = (Int32(nv12[yRow1 + x0]) &- 16) &* 298
                rgba[o10 + rOff] = clamp((c10 &+ dr) >> 8)
                rgba[o10 + 1] = clamp((c10 &+ dg) >> 8)
                rgba[o10 + bOff] = clamp((c10 &+ db) >> 8)

                let o11 = outRow1 + mx1 * 4
                let c11 = (Int32(nv12[yRow1 + x0 + 1]) &- 16) &* 298
                rgba[o11 + rOff] = clamp((c11 &+ dr) >> 8)
                rgba[o11 + 1] = clamp((c11 &+ dg) >> 8)
                rgba[o11 + bOff] = clamp((c11 &+ db) >> 8)
            }
        }
        return RGBAImage(width: w, height: h, pixels: Data(rgba))
    }

    static func image(_ frame: VideoPlanes, rotation: Int = 0, mirrored: Bool = false, bgra: Bool = false) -> RGBAImage? {
        guard frame.isValid else { return nil }
        let w = frame.width, h = frame.height, cw = (w + 1) / 2, ch = (h + 1) / 2
        let turn = ((rotation / 90) % 4 + 4) % 4
        let (ow, oh) = turn.isMultiple(of: 2) ? (w, h) : (h, w)
        let deep = frame.bitDepth > 8
        let full = frame.fullRange, mode = colour(matrix: frame.matrix, transfer: frame.transfer, height: frame.decodedHeight)
        let tone: HDRToneMap? = mode == .pq ? pq : mode == .hlg ? hlg : nil
        let rOff = bgra ? 2 : 0
        let bOff = bgra ? 0 : 2
        // Fast fixed-point integer path for 8-bit SDR video (the common case for playback).
        if !deep, tone == nil {
            let yOff: Int32 = full ? 0 : 16
            let yMul: Int32 = full ? 256 : 298
            let (rv, gu, gv, bu): (Int32, Int32, Int32, Int32) = switch (mode, full) {
            case (.bt601, true): (359, 88, 183, 454)
            case (.bt601, false): (409, 100, 208, 516)
            case (.bt709, true): (403, 48, 120, 475)
            case (.bt709, false): (459, 55, 136, 541)
            case (_, true): (378, 42, 146, 482)
            case (_, false): (430, 48, 167, 548)
            }
            @inline(__always) func clamp(_ v: Int32) -> UInt8 {
                v <= 0 ? 0 : (v >= 255 ? 255 : UInt8(truncatingIfNeeded: v))
            }
            var rgba = [UInt8](repeating: 255, count: ow * oh * 4)
            let yPlane = frame.y, uPlane = frame.u, vPlane = frame.v
            for y in 0..<h {
                let yRow = y * w
                let cRow = (y >> 1) * cw
                for x in 0..<w {
                    let cIdx = cRow + (x >> 1)
                    let c = (Int32(yPlane[yRow + x]) &- yOff) &* yMul
                    let u = Int32(uPlane[cIdx]) &- 128
                    let v = Int32(vPlane[cIdx]) &- 128
                    let mx = mirrored ? w - 1 - x : x
                    let offset: Int = switch turn {
                    case 1: mx * ow + h - 1 - y
                    case 2: (h - 1 - y) * ow + w - 1 - mx
                    case 3: (w - 1 - mx) * ow + y
                    default: y * ow + mx
                    }
                    let o = offset * 4
                    rgba[o + rOff] = clamp((c &+ rv &* v &+ 128) >> 8)
                    rgba[o + 1] = clamp((c &- gu &* u &- gv &* v &+ 128) >> 8)
                    rgba[o + bOff] = clamp((c &+ bu &* u &+ 128) >> 8)
                }
            }
            return RGBAImage(width: ow, height: oh, pixels: Data(rgba))
        }
        let scale = Double(1 << (frame.bitDepth - 8))
        let yOffset = full ? 0.0 : 16.0, yScale = full ? 255.0 : 219.0, cScale = full ? 255.0 : 224.0
        let coefficients: (r: Double, gu: Double, gv: Double, b: Double) = switch mode {
        case .bt601: (1.402, 0.344136, 0.714136, 1.772)
        case .bt709: (1.5748, 0.1873, 0.4681, 1.8556)
        default: (1.4746, 0.16455, 0.57135, 1.8814)
        }
        func sample(_ plane: [UInt8], _ index: Int) -> Double {
            if deep { return Double(Int(plane[2 * index]) | Int(plane[2 * index + 1]) << 8) / scale }
            return Double(plane[index])
        }
        // Match the Metal sampler's center-aligned, bilinear chroma upsampling.
        func taps(_ i: Int, _ source: Int, _ target: Int) -> (Int, Int, Double) {
            let x = (Double(i) + 0.5) * Double(source) / Double(target) - 0.5
            let lo = Int(floor(x))
            return (min(source - 1, max(0, lo)), min(source - 1, max(0, lo + 1)), x - Double(lo))
        }
        let horizontal = (0..<w).map { taps($0, cw, w) }
        func byte(_ v: Double) -> UInt8 { UInt8((min(1, max(0, v)) * 255).rounded()) }
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            let (top, bottom, fy) = taps(y, ch, h)
            for x in 0..<w {
                let (left, right, fx) = horizontal[x]
                func chroma(_ plane: [UInt8]) -> Double {
                    let a = sample(plane, top * cw + left) * (1 - fx) + sample(plane, top * cw + right) * fx
                    let b = sample(plane, bottom * cw + left) * (1 - fx) + sample(plane, bottom * cw + right) * fx
                    return (a * (1 - fy) + b * fy - 128) / cScale
                }
                let l = (sample(frame.y, y * w + x) - yOffset) / yScale
                let u = chroma(frame.u), v = chroma(frame.v)
                var r = l + coefficients.r * v, g = l - coefficients.gu * u - coefficients.gv * v, b = l + coefficients.b * u
                if let tone { (r, g, b) = tone.map(r, g, b) }
                let mx = mirrored ? w - 1 - x : x
                let offset: Int = switch turn {
                case 1: mx * ow + h - 1 - y
                case 2: (h - 1 - y) * ow + w - 1 - mx
                case 3: (w - 1 - mx) * ow + y
                default: y * ow + mx
                }
                rgba[offset * 4 + rOff] = byte(r)
                rgba[offset * 4 + 1] = byte(g)
                rgba[offset * 4 + bOff] = byte(b)
            }
        }
        return RGBAImage(width: ow, height: oh, pixels: Data(rgba))
    }
}
#endif
