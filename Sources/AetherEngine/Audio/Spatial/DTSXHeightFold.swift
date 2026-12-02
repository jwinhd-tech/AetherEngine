import Foundation

/// The four DTS:X heights taken back out of the 7.1 bed, on the dca decoder's integer samples.
///
/// The encoder folds each height of the standard presentation into the bed speaker under it at -3 dB
/// (gain code 23170/32768): the front heights into L and R, the rear heights into the rear surrounds,
/// so a 7.1 player still hears them. FFmpegBuild 3.9 to 3.12 removed that fold inside the decoder.
/// From 3.13 the decoder hands over the bed as coded, fold included, next to the four heights. This
/// branch renders every channel on its own speaker (the exact render), so the fold comes out here,
/// with FFmpeg's own `mul15` rounding and the same clip. On every sample of the DTS:X tracks checked
/// that gives the samples FFmpegBuild 3.12.1's decoder gave (`docs/formats.md`, DTS:X).
///
/// Only for the standard presentation. The alternate presentations ("DTS:X IMAX" among them) fold their
/// heights at other gains and keep their 7.1 bed on this branch.
public enum DTSXHeightFold {

    /// The fold's gain code, in 1/32768 (-3 dB).
    public static let gainCode: Int32 = 23170

    /// FFmpeg's `mul15` (libavcodec/dcamath.h): the 64-bit product plus half, shifted down 15 bits.
    @inline(__always)
    static func mul15(_ a: Int32, _ b: Int32) -> Int32 {
        Int32(truncatingIfNeeded: (Int64(a) * Int64(b) + (1 << 14)) >> 15)
    }

    /// Takes one height out of its bed channel in place: `count` samples of the decoder's 32-bit planar
    /// output (`AV_SAMPLE_FMT_S32P`), which carries 24 bits in the top bits.
    public static func removeFold(bed: UnsafeMutablePointer<Int32>, height: UnsafePointer<Int32>, count: Int) {
        for n in 0..<count {
            let value = (bed[n] >> 8) &- mul15(height[n] >> 8, gainCode)
            bed[n] = min(max(value, -8_388_608), 8_388_607) << 8
        }
    }

    /// The same for the decoder's 16-bit planar output (`AV_SAMPLE_FMT_S16P`).
    public static func removeFold(bed: UnsafeMutablePointer<Int16>, height: UnsafePointer<Int16>, count: Int) {
        for n in 0..<count {
            let value = Int32(bed[n]) &- mul15(Int32(height[n]), gainCode)
            bed[n] = Int16(min(max(value, -32_768), 32_767))
        }
    }

    /// `removeFold` on arrays of equal length, returning the bed without the height.
    public static func removingFold(bed: [Int32], height: [Int32]) -> [Int32] {
        precondition(bed.count == height.count, "bed and height differ in length")
        var out = bed
        out.withUnsafeMutableBufferPointer { b in
            height.withUnsafeBufferPointer { h in
                if let bb = b.baseAddress, let hb = h.baseAddress { removeFold(bed: bb, height: hb, count: b.count) }
            }
        }
        return out
    }

    /// `removeFold` on 16-bit arrays of equal length, returning the bed without the height.
    public static func removingFold(bed: [Int16], height: [Int16]) -> [Int16] {
        precondition(bed.count == height.count, "bed and height differ in length")
        var out = bed
        out.withUnsafeMutableBufferPointer { b in
            height.withUnsafeBufferPointer { h in
                if let bb = b.baseAddress, let hb = h.baseAddress { removeFold(bed: bb, height: hb, count: b.count) }
            }
        }
        return out
    }
}
