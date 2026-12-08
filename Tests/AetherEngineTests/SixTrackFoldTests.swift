import XCTest
@testable import AetherEngine

/// The 70mm six-track fold: a track the host lists in `AudioShaping.sixTrackFoldStreams` whose layout
/// is 6.0 (front left, right and centre, a back centre and a side pair, the side pair really the
/// left-centre and right-centre screen channels) is folded into 5.1 with the pair back on the screen
/// (`SixTrackFold`).
///
/// Channels are FFmpeg's `AVChannel` numbers. 6.0 in FFmpeg's own order is FL FR FC BC SL SR; 5.1 is
/// FL FR FC LFE BL BR and 5.1(side) is FL FR FC LFE SL SR.
final class SixTrackFoldTests: XCTestCase {

    private let sixPointZero: [Int32] = [0, 1, 2, 8, 9, 10]
    private let fivePointOneBack: [Int32] = [0, 1, 2, 3, 4, 5]
    private let fivePointOneSide: [Int32] = [0, 1, 2, 3, 9, 10]
    private let half = 0.5.squareRoot()

    private func gain(_ m: [Double], out: Int, in column: Int, width: Int = 6) -> Double {
        m[out * width + column]
    }

    // MARK: - Which tracks

    func testOnlyAListedSixChannelStreamIsFolded() {
        let shaping = AudioShaping(sixTrackFoldStreams: [1])
        XCTAssertTrue(shaping.isActive)
        XCTAssertTrue(shaping.resolved(forStream: 1).foldsSixTrack(forSourceChannels: 6))
        XCTAssertTrue(shaping.resolved(forStream: 1).isActive(forSourceChannels: 6))
        XCTAssertFalse(shaping.resolved(forStream: 2).foldsSixTrack(forSourceChannels: 6))
        XCTAssertFalse(shaping.resolved(forStream: 2).isActive(forSourceChannels: 6))
        XCTAssertFalse(shaping.resolved(forStream: 1).foldsSixTrack(forSourceChannels: 8))
        XCTAssertFalse(shaping.resolved(forStream: 1).foldsSixTrack(forSourceChannels: 2))
        XCTAssertFalse(shaping.resolved(forStream: nil).foldsSixTrack(forSourceChannels: 6))
        // The session's own value is never resolved, so it never folds.
        XCTAssertFalse(shaping.foldsSixTrack(forSourceChannels: 6))
    }

    func testACapBelowFivePointOneOrBinauralTurnsTheFoldOff() {
        XCTAssertFalse(AudioShaping(maxChannels: 2, sixTrackFoldStreams: [1])
            .resolved(forStream: 1).foldsSixTrack(forSourceChannels: 6))
        XCTAssertFalse(AudioShaping(binaural: true, sixTrackFoldStreams: [1])
            .resolved(forStream: 1).foldsSixTrack(forSourceChannels: 6))
        XCTAssertTrue(AudioShaping(maxChannels: 6, sixTrackFoldStreams: [1])
            .resolved(forStream: 1).foldsSixTrack(forSourceChannels: 6))
    }

    func testTheFoldKeepsSixChannels() {
        let shaping = AudioShaping(sixTrackFoldStreams: [1]).resolved(forStream: 1)
        XCTAssertEqual(shaping.outputChannels(forSource: 6), 6)
    }

    func testAListIsClampedAndNamedInTheSummary() {
        let shaping = AudioShaping(sixTrackFoldStreams: [-1, 3])
        XCTAssertEqual(shaping.clamped.sixTrackFoldStreams, [3])
        XCTAssertEqual(shaping.summary, "six-track fold streams 3")
        XCTAssertEqual(shaping.resolved(forStream: 3).summary, "six-track fold")
        XCTAssertEqual(AudioShaping().summary, "off")
    }

    func testAFoldListAloneIsNotReportedForATrackItDoesNotName() {
        let shaping = AudioShaping(sixTrackFoldStreams: [3])
        XCTAssertEqual(AudioShapingState.derive(shaping: shaping, pipelineApplies: false), .off)
        XCTAssertEqual(AudioShapingState.derive(shaping: shaping, pipelineApplies: true), .applied)
    }

    // MARK: - The matrix

    func testTheCentrePairGoesHalfIntoEachNeighbouringFrontChannel() throws {
        let m = try XCTUnwrap(SixTrackFold.coefficients(input: sixPointZero, output: fivePointOneBack, trimDB: 0))
        // Rows: FL FR FC LFE BL BR. Columns: FL FR FC BC SL(left-centre) SR(right-centre).
        XCTAssertEqual(gain(m, out: 0, in: 0), 1)
        XCTAssertEqual(gain(m, out: 0, in: 4), half, accuracy: 1e-12)
        XCTAssertEqual(gain(m, out: 1, in: 1), 1)
        XCTAssertEqual(gain(m, out: 1, in: 5), half, accuracy: 1e-12)
        XCTAssertEqual(gain(m, out: 2, in: 2), 1)
        XCTAssertEqual(gain(m, out: 2, in: 4), half, accuracy: 1e-12)
        XCTAssertEqual(gain(m, out: 2, in: 5), half, accuracy: 1e-12)
        // The left-centre never reaches the right, nor the right-centre the left.
        XCTAssertEqual(gain(m, out: 0, in: 5), 0)
        XCTAssertEqual(gain(m, out: 1, in: 4), 0)
    }

    func testTheOneSurroundGoesToBothRearsAndTheLFEStaysSilent() throws {
        let m = try XCTUnwrap(SixTrackFold.coefficients(input: sixPointZero, output: fivePointOneBack, trimDB: 0))
        XCTAssertEqual(gain(m, out: 4, in: 3), half, accuracy: 1e-12)
        XCTAssertEqual(gain(m, out: 5, in: 3), half, accuracy: 1e-12)
        for column in 0..<6 { XCTAssertEqual(gain(m, out: 3, in: column), 0, "LFE from column \(column)") }
        // Nothing of the screen reaches the rears.
        for column in [0, 1, 2, 4, 5] {
            XCTAssertEqual(gain(m, out: 4, in: column), 0)
            XCTAssertEqual(gain(m, out: 5, in: column), 0)
        }
    }

    func testASidePairOutputTakesTheSurroundOnItsSidePair() throws {
        let m = try XCTUnwrap(SixTrackFold.coefficients(input: sixPointZero, output: fivePointOneSide, trimDB: 0))
        XCTAssertEqual(gain(m, out: 4, in: 3), half, accuracy: 1e-12)
        XCTAssertEqual(gain(m, out: 5, in: 3), half, accuracy: 1e-12)
        // The output's side pair is the surround, so the source's side pair (the screen) stays off it.
        XCTAssertEqual(gain(m, out: 4, in: 4), 0)
        XCTAssertEqual(gain(m, out: 5, in: 5), 0)
    }

    func testEveryCoefficientIsLoweredByTheTrim() throws {
        let plain = try XCTUnwrap(SixTrackFold.coefficients(input: sixPointZero, output: fivePointOneBack, trimDB: 0))
        let trimmed = try XCTUnwrap(SixTrackFold.coefficients(input: sixPointZero, output: fivePointOneBack,
                                                              trimDB: AudioShaping.sixTrackFoldTrimDB))
        let factor = pow(10, AudioShaping.sixTrackFoldTrimDB / 20)
        for (a, b) in zip(plain, trimmed) { XCTAssertEqual(b, a * factor, accuracy: 1e-12) }
        // A positive or broken trim never raises the level.
        XCTAssertEqual(SixTrackFold.coefficients(input: sixPointZero, output: fivePointOneBack, trimDB: 6), plain)
        XCTAssertEqual(SixTrackFold.coefficients(input: sixPointZero, output: fivePointOneBack, trimDB: .nan), plain)
    }

    func testTheFoldFollowsTheChannelsNotTheirOrder() throws {
        let shuffled: [Int32] = [9, 8, 1, 2, 10, 0]   // SL BC FR FC SR FL
        let m = try XCTUnwrap(SixTrackFold.coefficients(input: shuffled, output: fivePointOneBack, trimDB: 0))
        XCTAssertEqual(gain(m, out: 0, in: 5), 1)            // FL
        XCTAssertEqual(gain(m, out: 0, in: 0), half, accuracy: 1e-12)  // left-centre into left
        XCTAssertEqual(gain(m, out: 4, in: 1), half, accuracy: 1e-12)  // surround into the rear
    }

    func testOtherLayoutsAreNotFolded() {
        XCTAssertNil(SixTrackFold.coefficients(input: fivePointOneSide, output: fivePointOneBack, trimDB: 0))
        XCTAssertNil(SixTrackFold.coefficients(input: [0, 1, 6, 7, 9, 10], output: fivePointOneBack, trimDB: 0),
                     "6.0(front) names its centre pair")
        XCTAssertNil(SixTrackFold.coefficients(input: [0, 1, 2, 4, 5, 8], output: fivePointOneBack, trimDB: 0),
                     "hexagonal has a real rear pair")
        XCTAssertNil(SixTrackFold.coefficients(input: [0, 1, 2, 8, 9], output: fivePointOneBack, trimDB: 0))
        XCTAssertFalse(SixTrackFold.takes([0, 1, 2, 3, 9, 10]))
        XCTAssertTrue(SixTrackFold.takes(sixPointZero))
    }

    func testAnOutputWithoutAFrontCentreOrASurroundPairGetsNoFold() {
        XCTAssertNil(SixTrackFold.coefficients(input: sixPointZero, output: [0, 1], trimDB: 0))
        XCTAssertNil(SixTrackFold.coefficients(input: sixPointZero, output: [0, 1, 2], trimDB: 0))
        XCTAssertNil(SixTrackFold.coefficients(input: sixPointZero, output: [0, 1, 3, 4, 5], trimDB: 0))
    }

    // MARK: - The software decoder's width

    func testThreeToFiveChannelsLeaveTheSoftwareDecoderAsFivePointOne() {
        XCTAssertEqual(RendererOutputWidth.channels(forSource: 3), 6)
        XCTAssertEqual(RendererOutputWidth.channels(forSource: 4), 6)
        XCTAssertEqual(RendererOutputWidth.channels(forSource: 5), 6)
        for width: Int32 in [1, 2, 6, 7, 8] {
            XCTAssertEqual(RendererOutputWidth.channels(forSource: width), width, "\(width) keeps its own count")
        }
    }
}
