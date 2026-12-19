import Foundation
import AetherLibavutil
import AetherLibavcodec

/// A stream's colour description, held in one place because it arrives from two (AE#499).
///
/// A decoded `AVFrame` carries what the BITSTREAM declared: libavcodec writes the VUI, and a VUI that
/// says nothing leaves the fields `unspecified` rather than falling back to anything. `AVCodecParameters`
/// carries what the CONTAINER declared (Matroska's Colour element, MP4's `colr`), which for a remux is
/// routinely the only place the description exists at all. Neither is authoritative alone, and reading
/// one where the other was meant is what made an HDR still lose its tone map: the extractor gated on
/// `codecpar` (PQ) and handed zscale the frame (unspecified), and zimg has no path to linear from
/// nothing.
///
/// Same shape as `SoftwareVideoDecoder.declaredStreamSAR(bitstream:container:)`, and for the same
/// reason: two declarations of one fact, resolved once so every consumer sees the same answer.
struct ColorDescription: Equatable {
    var primaries: AVColorPrimaries
    var transfer: AVColorTransferCharacteristic
    var matrix: AVColorSpace
    var range: AVColorRange

    static let unspecified = ColorDescription(
        primaries: AVCOL_PRI_UNSPECIFIED,
        transfer: AVCOL_TRC_UNSPECIFIED,
        matrix: AVCOL_SPC_UNSPECIFIED,
        range: AVCOL_RANGE_UNSPECIFIED)

    init(primaries: AVColorPrimaries,
         transfer: AVColorTransferCharacteristic,
         matrix: AVColorSpace,
         range: AVColorRange) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.range = range
    }

    init(frame: UnsafePointer<AVFrame>) {
        self.init(primaries: frame.pointee.color_primaries,
                  transfer: frame.pointee.color_trc,
                  matrix: frame.pointee.colorspace,
                  range: frame.pointee.color_range)
    }

    init(codecpar: UnsafePointer<AVCodecParameters>) {
        self.init(primaries: codecpar.pointee.color_primaries,
                  transfer: codecpar.pointee.color_trc,
                  matrix: codecpar.pointee.color_space,
                  range: codecpar.pointee.color_range)
    }

    /// The description to act on: the bitstream wherever it committed to a value, the container for the
    /// fields it left open. Per field, because a partially filled VUI is the common case and the one
    /// that fails silently (a matrix without a transfer reads HDR to a gate and reads nothing to zimg).
    /// Two silences stay silent: an untagged stream is not improved by inventing BT.709 for it here.
    /// The BT.709 a display needs is chosen where the buffer meets CoreVideo, see
    /// `ColorAttachments.presented` (AE#654), so the HDR gate and the tone mapper still see the gap.
    static func resolved(bitstream: ColorDescription, container: ColorDescription) -> ColorDescription {
        ColorDescription(
            primaries: bitstream.primaries == AVCOL_PRI_UNSPECIFIED ? container.primaries : bitstream.primaries,
            transfer: bitstream.transfer == AVCOL_TRC_UNSPECIFIED ? container.transfer : bitstream.transfer,
            matrix: bitstream.matrix == AVCOL_SPC_UNSPECIFIED ? container.matrix : bitstream.matrix,
            range: bitstream.range == AVCOL_RANGE_UNSPECIFIED ? container.range : bitstream.range)
    }

    /// Write the resolved description back onto a freshly decoded frame, so every consumer downstream
    /// (tone mapper, sws conversion, DV still converter, CoreVideo attachments) reads one answer instead
    /// of each picking a source. Returns whether anything was filled in, which is also what makes it
    /// safe to call per frame: the second pass over an already complete frame is a comparison and no
    /// write.
    @discardableResult
    static func backfill(frame: UnsafeMutablePointer<AVFrame>, container: ColorDescription) -> Bool {
        let current = ColorDescription(frame: frame)
        let resolved = resolved(bitstream: current, container: container)
        guard resolved != current else { return false }
        frame.pointee.color_primaries = resolved.primaries
        frame.pointee.color_trc = resolved.transfer
        frame.pointee.colorspace = resolved.matrix
        frame.pointee.color_range = resolved.range
        return true
    }
}

// MARK: - AE#1103: a host-supplied reading of an untagged stream

extension ColorDescription {

    /// The description `LoadOptions.untaggedVideoColor` gives a stream, or nil when it does not apply.
    ///
    /// Only a stream that says nothing about primaries, transfer and matrix is touched; one field is
    /// enough to keep the stream's own word, so the option can sit on a whole library. Under 10 bit a
    /// PQ or HLG reading is a guess the stream contradicts by its depth, and a Dolby Vision stream is
    /// described by its record (a recordless Profile 5 has one by now, see `DolbyVisionRecordAudit`).
    /// The range is kept when declared and limited otherwise, which is what an HDR10 encode carries.
    static func assumed(
        _ assumption: UntaggedVideoColor, for declared: ColorDescription, bitDepth: Int, isDolbyVision: Bool
    ) -> ColorDescription? {
        let transfer: AVColorTransferCharacteristic
        switch assumption {
        case .standard: return nil
        case .hdr10: transfer = AVCOL_TRC_SMPTE2084
        case .hlg: transfer = AVCOL_TRC_ARIB_STD_B67
        }
        guard bitDepth >= 10, !isDolbyVision,
              declared.primaries == AVCOL_PRI_UNSPECIFIED,
              declared.transfer == AVCOL_TRC_UNSPECIFIED,
              declared.matrix == AVCOL_SPC_UNSPECIFIED else { return nil }
        return ColorDescription(
            primaries: AVCOL_PRI_BT2020, transfer: transfer, matrix: AVCOL_SPC_BT2020_NCL,
            range: declared.range == AVCOL_RANGE_UNSPECIFIED ? AVCOL_RANGE_MPEG : declared.range)
    }

    /// Bits per luma sample. The pixel format's when the probe resolved one, the container's figure
    /// otherwise, 0 when neither is known (which `assumed` treats as too shallow). `VideoStreamFormat`
    /// reports the same number, so the gate and the host never see two depths for one stream.
    static func bitDepth(pixelFormat: Int32, bitsPerRawSample: Int32) -> Int {
        if pixelFormat >= 0, let desc = av_pix_fmt_desc_get(AVPixelFormat(rawValue: pixelFormat)),
           desc.pointee.nb_components > 0 {
            return Int(desc.pointee.comp.0.depth)
        }
        return max(0, Int(bitsPerRawSample))
    }
}

// MARK: - Branch `exact-heights`: untagged standard definition is BT.601

extension ColorDescription {

    /// Whether a picture is standard definition: narrower than 1280 and no taller than 576 lines. This
    /// is mpv's rule for guessing an untagged picture's colour (Kodi and Infuse read SD the same way),
    /// and the width keeps a 1280x536 scope crop of an HD film out of it. A width that is not known
    /// leaves the height to decide.
    static func isStandardDefinition(width: Int32?, height: Int32) -> Bool {
        guard height > 0, height <= 576 else { return false }
        guard let width, width > 0 else { return true }
        return width < 1280
    }

    /// Whether an SD picture of `height` lines is NTSC (486 lines or fewer): SMPTE-C primaries rather
    /// than EBU.
    static func isNTSC(height: Int32) -> Bool { height <= 486 }

    /// The BT.601 description an untagged SD stream is marked with, or nil when it does not apply.
    ///
    /// DVDs and SD broadcast are made in BT.601, and a stream that declares neither primaries nor
    /// matrix played as BT.709 (AE#654), the HD reading, so its colours were off. Only such a stream is
    /// touched: SMPTE-C primaries and the SMPTE 170M matrix up to 486 lines (NTSC), EBU primaries and
    /// the BT.470BG matrix above (PAL; the two matrices are the same BT.601 coefficients). A declared
    /// transfer and range are kept; otherwise the BT.709 curve (BT.601's) and limited range. A Dolby
    /// Vision stream is described by its record and is left alone.
    static func standardDefinition(for declared: ColorDescription, width: Int32, height: Int32,
                                   isDolbyVision: Bool) -> ColorDescription? {
        guard !isDolbyVision, isStandardDefinition(width: width, height: height),
              declared.primaries == AVCOL_PRI_UNSPECIFIED || declared.primaries == AVCOL_PRI_RESERVED
                || declared.primaries == AVCOL_PRI_RESERVED0,
              declared.matrix == AVCOL_SPC_UNSPECIFIED || declared.matrix == AVCOL_SPC_RESERVED else { return nil }
        let ntsc = isNTSC(height: height)
        return ColorDescription(
            primaries: ntsc ? AVCOL_PRI_SMPTE170M : AVCOL_PRI_BT470BG,
            transfer: declared.transfer == AVCOL_TRC_UNSPECIFIED || declared.transfer == AVCOL_TRC_RESERVED
                || declared.transfer == AVCOL_TRC_RESERVED0 ? AVCOL_TRC_BT709 : declared.transfer,
            matrix: ntsc ? AVCOL_SPC_SMPTE170M : AVCOL_SPC_BT470BG,
            range: declared.range == AVCOL_RANGE_UNSPECIFIED ? AVCOL_RANGE_MPEG : declared.range)
    }
}

// MARK: - AE#1263: a standard gamut with no transfer

extension ColorDescription {

    /// The description a stream gets when it names a standard-dynamic-range system for its primaries
    /// or matrix (BT.709, or BT.601's EBU and SMPTE-C) and leaves the transfer out, which is how x264
    /// writes a Blu-ray encode made with `--colorprim bt709 --colormatrix bt709` and no `--transfer`.
    /// AVPlayer picks its own curve for such a track: QuickTime drew one at median luma 117 against 105
    /// with the transfer tagged, and pushed 19% of the pixels to 215 or above against 15%. Only the
    /// transfer is filled: BT.709's for a BT.709 system, BT.601's for the other two (the same curve,
    /// which CoreVideo names BT.709). A side left out stays out, since a stream tagged with BT.709
    /// primaries alone can still be BT.601-coded SD, and the player's own pick by size is right there.
    /// nil when the transfer is declared, when either side names anything else (BT.2020 stays a
    /// question for the HDR gates), and when both sides are silent, which the SD guess, the host's
    /// `untaggedVideoColor` or `ColorAttachments.presented` answer.
    static func standardGamutTransferGuess(for declared: ColorDescription) -> ColorDescription? {
        let primaries: Set<AVColorPrimaries> = [AVCOL_PRI_BT709, AVCOL_PRI_BT470BG, AVCOL_PRI_SMPTE170M]
        let matrices: Set<AVColorSpace> = [AVCOL_SPC_BT709, AVCOL_SPC_BT470BG, AVCOL_SPC_SMPTE170M]
        let namesPrimaries = primaries.contains(declared.primaries)
        let namesMatrix = matrices.contains(declared.matrix)
        guard declared.transfer == AVCOL_TRC_UNSPECIFIED,
              namesPrimaries || declared.primaries == AVCOL_PRI_UNSPECIFIED,
              namesMatrix || declared.matrix == AVCOL_SPC_UNSPECIFIED,
              namesPrimaries || namesMatrix else { return nil }
        let isBT709 = namesPrimaries ? declared.primaries == AVCOL_PRI_BT709 : declared.matrix == AVCOL_SPC_BT709
        var guess = declared
        guess.transfer = isBT709 ? AVCOL_TRC_BT709 : AVCOL_TRC_SMPTE170M
        return guess
    }
}
