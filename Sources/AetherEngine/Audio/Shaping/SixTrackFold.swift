import Foundation

/// The 70mm six-track fold (`AudioShaping.sixTrackFoldStreams`) as a remix matrix for libswresample.
///
/// A 70mm six-track print carries five screen channels (left, left-centre, centre, right-centre,
/// right) and one surround. Some discs label the left-centre and right-centre pair as the side
/// surrounds, so the track reads as 6.0 (FL FR FC BC SL SR) and every player sends the pair to the
/// surround speakers. On The Dirty Dozen (Arrow UHD) the pair follows the front channels (correlation
/// 0.65 to 0.97 with its front neighbour) and carries a third of the sound in the finale.
///
/// The fold puts the pair back on the screen, where a cinema played it:
///
/// | Output | Content |
/// | --- | --- |
/// | Front left | left, plus the left-centre at -3 dB |
/// | Front right | right, plus the right-centre at -3 dB |
/// | Centre | centre, plus the left-centre and the right-centre at -3 dB each |
/// | Surround pair | the back centre (the one surround) at -3 dB in each |
/// | LFE | silent: a 70mm six-track carries its bass in the mains |
///
/// -3 dB on each side is a constant-power pan to the midpoint, so a sound on the left-centre comes
/// out between left and centre at its own power. Everything is lowered by `trimDB` first: folding five
/// screen channels into three sums correlated sound, and the sum needs the headroom.
///
/// Channels are FFmpeg's `AVChannel` numbers (libavutil's channel_layout.h), so this file builds without
/// FFmpeg and its tests run anywhere. `AudioShapingMatrix` reads the layouts and calls it.
enum SixTrackFold {

    static let frontLeft: Int32 = 0
    static let frontRight: Int32 = 1
    static let frontCentre: Int32 = 2
    static let lowFrequency: Int32 = 3
    static let backLeft: Int32 = 4
    static let backRight: Int32 = 5
    static let backCentre: Int32 = 8
    static let sideLeft: Int32 = 9
    static let sideRight: Int32 = 10

    /// The six channels the fold takes, in any order: FFmpeg's 6.0.
    static let sourceChannels: Set<Int32> = [frontLeft, frontRight, frontCentre, backCentre, sideLeft, sideRight]

    /// The gain of each half of a centre-pair channel, and of the surround in each rear: -3 dB.
    static let panGain = 0.5.squareRoot()

    /// Whether `channels` is the six-track layout the fold takes.
    static func takes(_ channels: [Int32]) -> Bool {
        channels.count == sourceChannels.count && Set(channels) == sourceChannels
    }

    /// Row-major `[output][input]` coefficients for `input` folded into `output`, or nil when `input`
    /// is not the six-track layout or `output` lacks a front left, right or centre or a surround pair
    /// (the side pair, else the back pair). A trim above 0 dB or not finite counts as 0 dB.
    static func coefficients(input: [Int32], output: [Int32], trimDB: Double) -> [Double]? {
        guard takes(input) else { return nil }
        func out(_ channel: Int32) -> Int? { output.firstIndex(of: channel) }
        guard let left = out(frontLeft), let right = out(frontRight), let centre = out(frontCentre) else { return nil }
        let surround: (left: Int, right: Int)
        if let sl = out(sideLeft), let sr = out(sideRight) {
            surround = (sl, sr)
        } else if let bl = out(backLeft), let br = out(backRight) {
            surround = (bl, br)
        } else {
            return nil
        }
        let width = input.count
        var matrix = [Double](repeating: 0, count: output.count * width)
        let trim = trimDB.isFinite ? pow(10, min(trimDB, 0) / 20) : 1
        let half = panGain * trim
        func add(_ row: Int, _ channel: Int32, _ gain: Double) {
            guard let column = input.firstIndex(of: channel) else { return }
            matrix[row * width + column] += gain
        }
        add(left, frontLeft, trim)
        add(left, sideLeft, half)
        add(right, frontRight, trim)
        add(right, sideRight, half)
        add(centre, frontCentre, trim)
        add(centre, sideLeft, half)
        add(centre, sideRight, half)
        add(surround.left, backCentre, half)
        add(surround.right, backCentre, half)
        return matrix
    }
}
