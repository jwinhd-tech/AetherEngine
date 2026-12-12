import CoreVideo
import Testing
import AetherLibavutil
@testable import AetherEngine

/// Branch `exact-heights`: an untagged SD stream is BT.601, on the demuxer's marking and on the software
/// path's presented tags alike.
struct UntaggedStandardDefinitionColorTests {

    private func described(
        _ primaries: AVColorPrimaries = AVCOL_PRI_UNSPECIFIED,
        _ transfer: AVColorTransferCharacteristic = AVCOL_TRC_UNSPECIFIED,
        _ matrix: AVColorSpace = AVCOL_SPC_UNSPECIFIED,
        _ range: AVColorRange = AVCOL_RANGE_UNSPECIFIED
    ) -> ColorDescription {
        ColorDescription(primaries: primaries, transfer: transfer, matrix: matrix, range: range)
    }

    @Test("SD is narrower than 1280 and no taller than 576 lines, so an HD scope crop is not SD")
    func standardDefinitionBySize() {
        #expect(ColorDescription.isStandardDefinition(width: 720, height: 480))
        #expect(ColorDescription.isStandardDefinition(width: 720, height: 576))
        #expect(ColorDescription.isStandardDefinition(width: 1024, height: 576))
        #expect(ColorDescription.isStandardDefinition(width: 960, height: 540))
        #expect(!ColorDescription.isStandardDefinition(width: 1280, height: 536))
        #expect(!ColorDescription.isStandardDefinition(width: 1280, height: 720))
        #expect(!ColorDescription.isStandardDefinition(width: 720, height: 580))
        #expect(!ColorDescription.isStandardDefinition(width: 720, height: 0))
        #expect(ColorDescription.isStandardDefinition(width: nil, height: 480), "an unknown width leaves it to the height")
    }

    @Test("an untagged NTSC DVD is marked SMPTE-C, SMPTE 170M, the BT.709 curve and limited range")
    func ntscIsMarkedSMPTEC() throws {
        let marked = try #require(ColorDescription.standardDefinition(
            for: .unspecified, width: 720, height: 480, isDolbyVision: false))
        #expect(marked == described(AVCOL_PRI_SMPTE170M, AVCOL_TRC_BT709, AVCOL_SPC_SMPTE170M, AVCOL_RANGE_MPEG))
    }

    @Test("an untagged PAL DVD is marked EBU primaries with the BT.470BG matrix")
    func palIsMarkedEBU() throws {
        let marked = try #require(ColorDescription.standardDefinition(
            for: .unspecified, width: 720, height: 576, isDolbyVision: false))
        #expect(marked.primaries == AVCOL_PRI_BT470BG)
        #expect(marked.matrix == AVCOL_SPC_BT470BG)
    }

    @Test("a declared transfer and range are kept")
    func declaredTransferAndRangeKept() throws {
        let marked = try #require(ColorDescription.standardDefinition(
            for: described(AVCOL_PRI_UNSPECIFIED, AVCOL_TRC_SMPTE170M, AVCOL_SPC_UNSPECIFIED, AVCOL_RANGE_JPEG),
            width: 720, height: 480, isDolbyVision: false))
        #expect(marked.transfer == AVCOL_TRC_SMPTE170M)
        #expect(marked.range == AVCOL_RANGE_JPEG)
    }

    @Test("a stream that declares primaries or a matrix, an HD picture and Dolby Vision are left alone")
    func declaredHDAndDolbyVisionLeftAlone() {
        #expect(ColorDescription.standardDefinition(
            for: described(AVCOL_PRI_BT709), width: 720, height: 480, isDolbyVision: false) == nil)
        #expect(ColorDescription.standardDefinition(
            for: described(AVCOL_PRI_UNSPECIFIED, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709),
            width: 720, height: 480, isDolbyVision: false) == nil)
        #expect(ColorDescription.standardDefinition(
            for: .unspecified, width: 1280, height: 536, isDolbyVision: false) == nil)
        #expect(ColorDescription.standardDefinition(
            for: .unspecified, width: 720, height: 480, isDolbyVision: true) == nil)
    }

    @Test("the software path presents an untagged SD picture as BT.601 and an HD scope crop as BT.709")
    func presentedFollowsTheSameRule() {
        let sd = ColorAttachments.presented(.unspecified, width: 720, height: 480)
        #expect(sd == ColorAttachments.Tags(
            primaries: kCVImageBufferColorPrimaries_SMPTE_C,
            transfer: kCVImageBufferTransferFunction_ITU_R_709_2,
            matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4))
        #expect(ColorAttachments.presented(.unspecified, width: 720, height: 576).primaries
                == kCVImageBufferColorPrimaries_EBU_3213)
        let hdCrop = ColorAttachments.presented(.unspecified, width: 1280, height: 536)
        #expect(hdCrop.matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        #expect(hdCrop.primaries == kCVImageBufferColorPrimaries_ITU_R_709_2)
    }
}
