import XCTest
import AetherLibavutil
@testable import AetherEngine

/// The ES matrix decode: a 5.1 track the host lists in `AudioShaping.esMatrixStreams` (DTS-ES Matrix,
/// Dolby Digital EX) has its matrixed back centre taken back out of the surround pair and plays as 7.1
/// (`EsMatrixDecoder`).
///
/// The signals are encoded the way ES Matrix and EX encode them: the back centre at -3 dB into both
/// surrounds, in phase. Levels are read as power over a window that starts after the steering has settled.
final class EsMatrixDecodeTests: XCTestCase {

    // MARK: - Which tracks

    func testOnlyAListedSixChannelStreamIsDecoded() {
        let shaping = AudioShaping(esMatrixStreams: [1])
        XCTAssertTrue(shaping.isActive)
        XCTAssertTrue(shaping.resolved(forStream: 1).decodesEsMatrix(forSourceChannels: 6))
        XCTAssertFalse(shaping.resolved(forStream: 2).decodesEsMatrix(forSourceChannels: 6))
        XCTAssertFalse(shaping.resolved(forStream: 1).decodesEsMatrix(forSourceChannels: 2))
        XCTAssertFalse(shaping.resolved(forStream: 1).decodesEsMatrix(forSourceChannels: 8))
        XCTAssertFalse(shaping.resolved(forStream: nil).decodesEsMatrix(forSourceChannels: 6))
        // The session's own value is never resolved, so it never decodes.
        XCTAssertFalse(shaping.decodesEsMatrix(forSourceChannels: 6))
    }

    func testAListedFivePointOneLeavesAsSevenPointOne() {
        let shaping = AudioShaping(esMatrixStreams: [1])
        XCTAssertTrue(shaping.resolved(forStream: 1).isActive(forSourceChannels: 6))
        XCTAssertFalse(shaping.resolved(forStream: 3).isActive(forSourceChannels: 6))
        XCTAssertEqual(shaping.resolved(forStream: 1).outputChannels(forSource: 6), 8)
        XCTAssertEqual(shaping.resolved(forStream: 3).outputChannels(forSource: 6), 6)
        XCTAssertEqual(shaping.resolved(forStream: 1).outputChannels(forSource: 2), 2)
    }

    func testACapBelowSevenPointOneOrBinauralLeavesTheFivePointOneAlone() {
        XCTAssertFalse(AudioShaping(maxChannels: 6, esMatrixStreams: [1])
            .resolved(forStream: 1).decodesEsMatrix(forSourceChannels: 6))
        XCTAssertFalse(AudioShaping(binaural: true, esMatrixStreams: [1])
            .resolved(forStream: 1).decodesEsMatrix(forSourceChannels: 6))
        XCTAssertTrue(AudioShaping(maxChannels: 8, esMatrixStreams: [1])
            .resolved(forStream: 1).decodesEsMatrix(forSourceChannels: 6))
    }

    func testTheSixTrackFoldWinsAStreamOnBothLists() {
        let both = AudioShaping(sixTrackFoldStreams: [1], esMatrixStreams: [1]).resolved(forStream: 1)
        XCTAssertTrue(both.foldsSixTrack(forSourceChannels: 6))
        XCTAssertFalse(both.decodesEsMatrix(forSourceChannels: 6))
        XCTAssertEqual(both.outputChannels(forSource: 6), 6)
    }

    func testTheStateIsOffForATrackTheListDoesNotName() {
        let list = AudioShaping(esMatrixStreams: [1])
        XCTAssertFalse(list.shapesBeyondMatrix)
        XCTAssertEqual(AudioShapingState.derive(shaping: list, pipelineApplies: true), .applied)
        XCTAssertEqual(AudioShapingState.derive(shaping: list, pipelineApplies: false), .off)
        XCTAssertTrue(AudioShaping(binaural: true, esMatrixStreams: [1]).isBinauralOnly)
    }

    func testClampingKeepsTheListAndTheResolution() {
        let resolved = AudioShaping(esMatrixStreams: [1, -4]).resolved(forStream: 1)
        XCTAssertEqual(resolved.clamped.esMatrixStreams, [1])
        XCTAssertTrue(resolved.clamped.decodesEsMatrix(forSourceChannels: 6))
        XCTAssertEqual(AudioShaping(esMatrixStreams: [3]).summary, "ES matrix streams 3")
        XCTAssertEqual(AudioShaping(esMatrixStreams: [3]).resolved(forStream: 3).summary, "ES matrix decode")
    }

    // MARK: - The decode

    private let rate = 48_000
    private let g = Float(0.5.squareRoot())
    /// Output positions in FFmpeg's 7.1 (FL FR FC LFE BL BR SL SR).
    private let fl = 0, fc = 2, lfe = 3, bl = 4, br = 5, sl = 6, sr = 7

    /// `seconds` of 5.1(side), FL FR FC LFE SL SR. Each argument is a sine at its own frequency: `ls` and
    /// `rs` in one surround, `cs` (the back centre) at -3 dB in both, `opposite` in both at opposite
    /// polarity, `front` in the front left.
    private func encode(front: Double? = nil, ls: Double? = nil, rs: Double? = nil, cs: Double? = nil,
                        opposite: Double? = nil, seconds: Double = 2) -> [Float] {
        let n = Int(seconds * Double(rate))
        var out = [Float](repeating: 0, count: 6 * n)
        for i in 0..<n {
            let t = Double(i) / Double(rate)
            func sine(_ f: Double?) -> Float { f.map { Float(sin(2 * Double.pi * $0 * t)) } ?? 0 }
            out[6 * i] = 0.25 * sine(front)
            out[6 * i + 4] = 0.25 * (sine(ls) + g * sine(cs) + sine(opposite))
            out[6 * i + 5] = 0.25 * (sine(rs) + g * sine(cs) - sine(opposite))
        }
        return out
    }

    /// Runs 5.1 frames through a decoder in uneven chunks and drains it; returns the 7.1 output and every
    /// chunk's (pts, count).
    private func decode(_ input: [Float], firstPTS: Int64 = 0) -> (frames: [Float], chunks: [(Int64?, Int)]) {
        let decoder = EsMatrixDecoder(sampleRate: rate)!
        var out: [Float] = []
        var chunks: [(Int64?, Int)] = []
        let total = input.count / 6
        var at = 0, step = 1
        input.withUnsafeBufferPointer { buf in
            while at < total {
                let n = min(step, total - at)
                decoder.process(buf.baseAddress! + 6 * at, frames: n, pts: firstPTS + Int64(at)) { o, count, pts in
                    out.append(contentsOf: UnsafeBufferPointer(start: o, count: count * 8))
                    chunks.append((pts, count))
                }
                at += n
                step = step % 4000 + 997
            }
        }
        decoder.drain { o, count, pts in
            out.append(contentsOf: UnsafeBufferPointer(start: o, count: count * 8))
            chunks.append((pts, count))
        }
        return (out, chunks)
    }

    /// Power of each output channel over 0.5...1.5 s, in dB relative to a full-scale-quarter sine.
    private func levels(_ frames: [Float]) -> [Double] {
        let lo = rate / 2, hi = 3 * rate / 2
        return (0..<8).map { c in
            var p = 0.0
            for i in lo..<hi { let v = Double(frames[i * 8 + c]); p += v * v }
            p /= Double(hi - lo)
            return 10 * log10(max(p / (0.25 * 0.25 * 0.5), 1e-30))
        }
    }

    func testTheBackCentreComesOutOfTheBackPairAtMinusThreeDBInEach() {
        let db = levels(decode(encode(cs: 1000)).frames)
        XCTAssertEqual(db[bl], -3, accuracy: 0.2)
        XCTAssertEqual(db[br], -3, accuracy: 0.2)
        XCTAssertLessThan(db[sl], -60, "back centre left in the side")
        XCTAssertLessThan(db[sr], -60, "back centre left in the side")
    }

    func testASurroundAloneStaysInItsSideChannel() {
        for (side, other, signal) in [(sl, sr, encode(ls: 440)), (sr, sl, encode(rs: 659))] {
            let db = levels(decode(signal).frames)
            XCTAssertEqual(db[side], 0, accuracy: 0.2)
            XCTAssertLessThan(db[other], -60)
            XCTAssertLessThan(db[bl], -60, "a one-sided surround leaked into the back")
            XCTAssertLessThan(db[br], -60, "a one-sided surround leaked into the back")
        }
    }

    func testOppositePhaseSurroundsStayOnTheSides() {
        // Out of phase is no back centre: it goes back to the sides as it sat.
        let db = levels(decode(encode(opposite: 800)).frames)
        XCTAssertEqual(db[sl], 0, accuracy: 0.2)
        XCTAssertEqual(db[sr], 0, accuracy: 0.2)
        XCTAssertLessThan(db[bl], -60)
    }

    func testTheBackCentreAndASideSourceComeApart() {
        let db = levels(decode(encode(ls: 440, cs: 1000)).frames)
        XCTAssertEqual(db[sl], 0, accuracy: 0.3)
        XCTAssertEqual(db[bl], -3, accuracy: 0.3)
        XCTAssertLessThan(db[sr], -60)
    }

    func testTheFrontChannelsAndTheLFEPassUntouched() {
        var input = encode(front: 300, ls: 440, cs: 1000, seconds: 1.1)
        for i in 0..<(input.count / 6) {
            input[6 * i + 1] = Float(i % 977) / 4000
            input[6 * i + 2] = -Float(i % 613) / 3000
            input[6 * i + 3] = Float((i * 7) % 101) / 500
        }
        let out = decode(input).frames
        XCTAssertEqual(out.count / 8, input.count / 6)
        for i in 0..<(input.count / 6) {
            XCTAssertEqual(out[8 * i + fl], input[6 * i])
            XCTAssertEqual(out[8 * i + 1], input[6 * i + 1])
            XCTAssertEqual(out[8 * i + fc], input[6 * i + 2])
            XCTAssertEqual(out[8 * i + lfe], input[6 * i + 3])
        }
    }

    func testEveryInputSampleComesOutOnceWithItsOwnTimestamp() {
        let signal = encode(ls: 440, cs: 1000, seconds: 1.3)
        let (frames, chunks) = decode(signal, firstPTS: 90_000)
        XCTAssertEqual(frames.count / 8, signal.count / 6)
        var expected: Int64 = 90_000
        for (pts, count) in chunks {
            XCTAssertEqual(pts, expected)
            expected += Int64(count)
        }
    }

    func testTheSTFTLatencyIsTakenBackOut() {
        // A click in both surrounds lands on the same sample in the back pair, a front click on its own.
        let n = rate
        var input = [Float](repeating: 0, count: 6 * n)
        input[6 * 20_000 + 4] = 0.5 * g
        input[6 * 20_000 + 5] = 0.5 * g
        input[6 * 30_000] = 0.5
        let frames = decode(input).frames
        var peak = 0, best: Float = 0
        for i in 0..<n where abs(frames[i * 8 + bl]) > best { best = abs(frames[i * 8 + bl]); peak = i }
        XCTAssertEqual(peak, 20_000)
        XCTAssertEqual(frames[30_000 * 8 + fl], 0.5)
    }

    func testADiffuseSurroundKeepsItsPower() {
        // Independent noise in each surround: spread over the sides and the back, about its own power.
        let n = 2 * rate
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func noise() -> Float {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Int64(seed >> 11) % 2_000_001 - 1_000_000) / 4_000_000
        }
        var input = [Float](repeating: 0, count: 6 * n)
        for i in 0..<n { input[6 * i + 4] = noise(); input[6 * i + 5] = noise() }
        let out = decode(input).frames
        var inPower = 0.0, outPower = 0.0, backPower = 0.0
        for i in (rate / 2)..<(3 * rate / 2) {
            inPower += Double(input[6 * i + 4] * input[6 * i + 4] + input[6 * i + 5] * input[6 * i + 5])
            for c in [sl, sr, bl, br] { outPower += Double(out[8 * i + c] * out[8 * i + c]) }
            backPower += Double(out[8 * i + bl] * out[8 * i + bl] + out[8 * i + br] * out[8 * i + br])
        }
        XCTAssertEqual(10 * log10(outPower / inPower), 0, accuracy: 0.5)
        XCTAssertLessThan(backPower / outPower, 0.4, "a diffuse field moved to the back")
    }

    func testADrainedDecoderTakesInputAgainAfterAReset() {
        let decoder = EsMatrixDecoder(sampleRate: rate)!
        let input = encode(cs: 1000, seconds: 0.2)
        var emitted = 0
        input.withUnsafeBufferPointer { buf in
            decoder.process(buf.baseAddress!, frames: input.count / 6, pts: 0) { _, count, _ in emitted += count }
            decoder.drain { _, count, _ in emitted += count }
            XCTAssertEqual(emitted, input.count / 6)
            XCTAssertTrue(decoder.hasEnded)
            decoder.process(buf.baseAddress!, frames: 100, pts: 0) { _, count, _ in emitted += count }
            XCTAssertEqual(emitted, input.count / 6, "a drained decoder takes no input")
            decoder.reset()
            decoder.process(buf.baseAddress!, frames: input.count / 6, pts: 0) { _, count, _ in emitted += count }
            decoder.drain { _, count, _ in emitted += count }
        }
        XCTAssertEqual(emitted, 2 * (input.count / 6))
    }

    func testALayoutMustNameEverySourceAndOutputChannelOnce() {
        XCTAssertNotNil(EsMatrixDecoder(sampleRate: rate, layout: .sideToSevenOne))
        XCTAssertNil(EsMatrixDecoder(sampleRate: rate, layout: .init(
            inputChannels: 6, input: [0, 1, 2, 3, 4, 4], outputChannels: 8, output: [0, 1, 2, 3, 6, 7, 4, 5])))
        XCTAssertNil(EsMatrixDecoder(sampleRate: rate, layout: .init(
            inputChannels: 6, input: [0, 1, 2, 3, 4, 5], outputChannels: 6, output: [0, 1, 2, 3, 4, 5])))
        XCTAssertNil(EsMatrixDecoder(sampleRate: 4000))
    }

    func testTheNumbersAreTheDocumentedOnes() {
        XCTAssertEqual(EsMatrixDecoder.backGain, Float(0.5.squareRoot()))
        XCTAssertEqual(AudioShaping.esMatrixDecodedChannels, 8)
        XCTAssertEqual(EsMatrixDecoder(sampleRate: 48_000)?.latency, 1536)
        let leftCentreRight = MatrixSurroundDecoder(sampleRate: 48_000, surroundBand: nil)
        XCTAssertNotNil(leftCentreRight)
        XCTAssertNil(leftCentreRight?.surroundBand)
        XCTAssertEqual(MatrixSurroundDecoder(sampleRate: 48_000)?.surroundBand, 100 ... 7000)
    }

    // MARK: - The stage

    private func layout(_ name: String) -> AVChannelLayout {
        var l = AVChannelLayout()
        _ = av_channel_layout_from_string(&l, name)
        return l
    }

    func testTheStageDecodesA51IntoTheSevenPointOneItWasSizedFor() {
        var side = layout("5.1(side)"), back = layout("5.1"), hexa = layout("6.0"), seven = layout("7.1")
        var written = AVChannelLayout()
        defer { for case var l in [side, back, hexa, seven, written] { av_channel_layout_uninit(&l) } }

        XCTAssertEqual(AudioShapingStage.esLayout(source: &side, output: &seven), .sideToSevenOne)
        // A 5.1 with its surround pair at the back is read from that pair.
        XCTAssertEqual(AudioShapingStage.esLayout(source: &back, output: &seven)?.input, [0, 1, 2, 3, 4, 5])
        // A 6.0 has no LFE: no ES source.
        XCTAssertNil(AudioShapingStage.esLayout(source: &hexa, output: &seven))

        let shaping = AudioShaping(esMatrixStreams: [1]).resolved(forStream: 1)
        let stage = AudioShapingStage(shaping: shaping, outputFormat: AV_SAMPLE_FMT_FLT)
        XCTAssertTrue(stage.configure(sampleRate: 48_000, outputLayout: &seven, sourceLayout: &side, emit: nil))
        XCTAssertNotNil(stage.esDecoder)
        stage.resamplerLayout(source: &side, output: &seven, into: &written)
        XCTAssertEqual(av_channel_layout_compare(&written, &side), 0, "the resampler writes the source's own 5.1")

        let other = AudioShapingStage(shaping: shaping, outputFormat: AV_SAMPLE_FMT_FLT)
        XCTAssertTrue(other.configure(sampleRate: 48_000, outputLayout: &seven, sourceLayout: &hexa, emit: nil))
        XCTAssertNil(other.esDecoder)
        other.resamplerLayout(source: &hexa, output: &seven, into: &written)
        XCTAssertEqual(av_channel_layout_compare(&written, &seven), 0, "a 6.0 goes out as 7.1 by the resampler's map")
    }
}
