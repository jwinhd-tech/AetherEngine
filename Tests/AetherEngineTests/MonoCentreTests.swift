import XCTest
@testable import AetherEngine

/// The mono centre: a track the host lists in `AudioShaping.monoCentreStreams` that is mono (1.0) or the
/// front pair (2.0 carrying dual mono) plays from the centre of a 5.1 alone (`MonoCentre`).
///
/// Channels are FFmpeg's `AVChannel` numbers. FFmpeg's mono is the front centre (2); stereo is FL FR
/// (0, 1); 5.1 is FL FR FC LFE BL BR and 5.1(side) is FL FR FC LFE SL SR.
final class MonoCentreTests: XCTestCase {

    private let mono: [Int32] = [2]
    private let stereo: [Int32] = [0, 1]
    private let fivePointOneBack: [Int32] = [0, 1, 2, 3, 4, 5]
    private let fivePointOneSide: [Int32] = [0, 1, 2, 3, 9, 10]

    // MARK: - Which tracks

    func testOnlyAListedMonoOrStereoStreamIsCentred() {
        let shaping = AudioShaping(monoCentreStreams: [1])
        XCTAssertTrue(shaping.isActive)
        XCTAssertTrue(shaping.resolved(forStream: 1).centresMono(forSourceChannels: 1))
        XCTAssertTrue(shaping.resolved(forStream: 1).centresMono(forSourceChannels: 2))
        XCTAssertTrue(shaping.resolved(forStream: 1).isActive(forSourceChannels: 2))
        XCTAssertFalse(shaping.resolved(forStream: 2).centresMono(forSourceChannels: 2))
        XCTAssertFalse(shaping.resolved(forStream: 2).isActive(forSourceChannels: 2))
        XCTAssertFalse(shaping.resolved(forStream: 1).centresMono(forSourceChannels: 6))
        XCTAssertFalse(shaping.resolved(forStream: nil).centresMono(forSourceChannels: 2))
        // The session's own value is never resolved, so it never centres.
        XCTAssertFalse(shaping.centresMono(forSourceChannels: 2))
    }

    func testACapBelowFivePointOneOrBinauralTurnsTheCentreOff() {
        XCTAssertFalse(AudioShaping(maxChannels: 2, monoCentreStreams: [1])
            .resolved(forStream: 1).centresMono(forSourceChannels: 2))
        XCTAssertFalse(AudioShaping(binaural: true, monoCentreStreams: [1])
            .resolved(forStream: 1).centresMono(forSourceChannels: 1))
        XCTAssertTrue(AudioShaping(maxChannels: 6, monoCentreStreams: [1])
            .resolved(forStream: 1).centresMono(forSourceChannels: 2))
    }

    func testAStreamOnTheMatrixListIsDecodedNotCentred() {
        let both = AudioShaping(matrixSurroundStreams: [1], monoCentreStreams: [1]).resolved(forStream: 1)
        XCTAssertTrue(both.decodesMatrix(forSourceChannels: 2))
        XCTAssertFalse(both.centresMono(forSourceChannels: 2))
    }

    func testACentredSourceLeavesAsFivePointOne() {
        let shaping = AudioShaping(monoCentreStreams: [1]).resolved(forStream: 1)
        XCTAssertEqual(shaping.outputChannels(forSource: 1), AudioShaping.monoCentredChannels)
        XCTAssertEqual(shaping.outputChannels(forSource: 2), 6)
        XCTAssertEqual(AudioShaping(monoCentreStreams: [1]).resolved(forStream: 2).outputChannels(forSource: 2), 2)
    }

    func testTheListAloneShapesNothingElse() {
        let shaping = AudioShaping(monoCentreStreams: [1])
        XCTAssertFalse(shaping.shapesBeyondMatrix)
        XCTAssertEqual(AudioShapingState.derive(shaping: shaping, pipelineApplies: false), .off)
        XCTAssertEqual(AudioShapingState.derive(shaping: shaping, pipelineApplies: true), .applied)
    }

    func testClampingKeepsTheListAndDropsNegativeIndices() {
        let c = AudioShaping(monoCentreStreams: [3, -1]).clamped
        XCTAssertEqual(c.monoCentreStreams, [3])
        XCTAssertTrue(AudioShaping(monoCentreStreams: [3]).resolved(forStream: 3).clamped.centresMono)
    }

    func testTheSummaryNamesTheCentre() {
        XCTAssertEqual(AudioShaping(monoCentreStreams: [4, 2]).summary, "mono centre streams 2,4")
        XCTAssertEqual(AudioShaping(monoCentreStreams: [2]).resolved(forStream: 2).summary, "mono centre")
    }

    // MARK: - The matrix

    func testMonoGoesToTheCentreAtItsOwnLevel() throws {
        let m = try XCTUnwrap(MonoCentre.coefficients(input: mono, output: fivePointOneBack))
        XCTAssertEqual(m, [0, 0, 1, 0, 0, 0])
    }

    func testStereoIsAveragedIntoTheCentre() throws {
        let m = try XCTUnwrap(MonoCentre.coefficients(input: stereo, output: fivePointOneSide))
        // Row-major [output][input], two inputs per row: only the centre row (2) carries anything.
        XCTAssertEqual(m, [0, 0,  0, 0,  0.5, 0.5,  0, 0,  0, 0,  0, 0])
    }

    func testEqualSidesComeOutAtTheirOwnLevel() throws {
        let m = try XCTUnwrap(MonoCentre.coefficients(input: stereo, output: fivePointOneBack))
        let sample = 0.8
        let centre = m[2 * 2 + 0] * sample + m[2 * 2 + 1] * sample
        XCTAssertEqual(centre, sample, accuracy: 1e-12)
    }

    func testTheSideOrderDoesNotMatter() throws {
        let m = try XCTUnwrap(MonoCentre.coefficients(input: [1, 0], output: fivePointOneBack))
        XCTAssertEqual(m[2 * 2 + 0], MonoCentre.stereoWeight)
        XCTAssertEqual(m[2 * 2 + 1], MonoCentre.stereoWeight)
    }

    func testOtherLayoutsAndAnOutputWithoutACentreAreRefused() {
        XCTAssertNil(MonoCentre.coefficients(input: [0, 1, 2], output: fivePointOneBack))
        XCTAssertNil(MonoCentre.coefficients(input: [0, 3], output: fivePointOneBack))
        XCTAssertNil(MonoCentre.coefficients(input: [0, 1, 2, 3, 4, 5], output: fivePointOneBack))
        XCTAssertNil(MonoCentre.coefficients(input: stereo, output: [0, 1]))
        XCTAssertFalse(MonoCentre.takes([0]))
        XCTAssertTrue(MonoCentre.takes(mono))
        XCTAssertTrue(MonoCentre.takes(stereo))
    }
}
