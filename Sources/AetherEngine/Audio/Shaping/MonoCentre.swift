import Foundation

/// The mono centre (`AudioShaping.monoCentreStreams`) as a remix matrix for libswresample.
///
/// A mono film was mixed for one speaker behind the screen. On disc it comes as 1.0, or as 2.0 with
/// the same sound in both channels (dual mono). Either way a player sends it to the left and right
/// speakers: a 1.0 track keeps CoreAudio's Mono tag, whose up-mix fills both sides, and a dual-mono
/// 2.0 track is ordinary stereo to a soundbar, which spreads it with its own upmix. The centre speaker,
/// the one made for dialogue, stays silent.
///
/// The fold puts the whole mix in the centre and leaves every other channel silent:
///
/// | Source | Centre |
/// | --- | --- |
/// | 1.0 | the one channel, at its own level |
/// | 2.0 | half of left plus half of right |
///
/// The gain is unity: the centre carries the mono master at the level it was recorded at, and since
/// half of each side never sums past the louder side, nothing can clip. Two speakers playing the
/// same sound add about 3 dB of acoustic power, so the centre alone sounds a little quieter than the
/// pair did. Half and half rather than one side alone, so a dual-mono transfer whose sides differ
/// slightly (noise) keeps both.
///
/// A 2.0 source with a shaping graph does not get this matrix: `MonoCentreAligner` makes the same sum after
/// lining up a late left or right channel, which the matrix would sum half a cycle apart at
/// fs / (2 x delay) (a notch at 8 kHz for 3 samples at 48 kHz). A 1.0 source, and a session without a graph,
/// keep the matrix.
///
/// Channels are FFmpeg's `AVChannel` numbers (libavutil's channel_layout.h), so this file builds without
/// FFmpeg and its tests run anywhere. `AudioShapingMatrix` reads the layouts and calls it.
enum MonoCentre {

    static let frontLeft: Int32 = 0
    static let frontRight: Int32 = 1
    static let frontCentre: Int32 = 2

    /// The weight of each side of a 2.0 source in the centre.
    static let stereoWeight = 0.5

    /// Whether `channels` is a layout the fold takes: mono (FFmpeg's mono is the front centre) or the
    /// front pair.
    static func takes(_ channels: [Int32]) -> Bool {
        channels == [frontCentre] || (channels.count == 2 && Set(channels) == [frontLeft, frontRight])
    }

    /// Row-major `[output][input]` coefficients for `input` played from the centre of `output`, or nil
    /// when `input` is not mono or the front pair, or `output` has no front centre.
    static func coefficients(input: [Int32], output: [Int32]) -> [Double]? {
        guard takes(input), let centre = output.firstIndex(of: frontCentre) else { return nil }
        let width = input.count
        var matrix = [Double](repeating: 0, count: output.count * width)
        let weight = width == 1 ? 1 : stereoWeight
        for column in 0..<width {
            matrix[centre * width + column] = weight
        }
        return matrix
    }
}
