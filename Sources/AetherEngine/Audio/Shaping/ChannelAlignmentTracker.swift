import Foundation

/// Lines up the two channels of a matrixed stereo track whose left and right are a few samples
/// apart, before `MatrixSurroundDecoder` steers it. `MonoCentreAligner` runs it the same way on a dual-mono
/// 2.0 track before it sums the two channels into the centre.
///
/// **Why.** A playback head's azimuth error in a film's transfer leaves one channel a few samples late
/// (Raise the Red Lantern's left 5.1 samples, To Live and Die in L.A.'s left 3.4, Braindead's right 2.9,
/// at 48 kHz). A centre sound in such a pair turns out of phase towards high frequencies, and the matrix
/// decode reads out of phase as surround: the s and t sounds of the dialogue came from the rear speakers,
/// 60% to 75% of the 4.5 to 9 kHz band. Lined up first, they stay in front (0% to 1%).
///
/// **How, per STFT frame** (the decoder's own spectra, before any steering):
/// - Averages over the band (`bandHz`): left times the conjugate of right, and each channel's power,
///   exponential with `averagingSeconds` (a running mean until that much has passed).
/// - Every `readingFrames` frames, a reading: the delay that maximises the real part of the averaged
///   cross-spectrum turned by that delay, over `searchSamples` either way in `stepSamples` steps, divided
///   by the summed geometric mean of the two powers. Positive is left late. The peak's height is the
///   reading's confidence (at most 1).
/// - A reading counts when its confidence is `minimumConfidence` or more, it is not at the edge of the
///   search, `warmUpSeconds` of frames have passed, and the peak of the cross-spectrum's magnitude (where
///   its phases line up, whatever their sign) lies within `envelopeToleranceSamples` of it. That last
///   test turns away out-of-phase sound, a matrix's own surround: its magnitude peaks at 0, while the real
///   part peaks 4 to 5 samples off, where the phase has turned half a cycle across the band (a sidelobe
///   that reached 0.39 confidence on surround-only noise and set a false target).
/// - `agreeingReadings` counting readings in a row that agree within `agreementSamples` set a new target,
///   their median. A target under `deadbandSamples` is 0, so a track that is in time plays exactly as it
///   did.
/// - A second set of averages, `fastAveragingSeconds` long, is read the same way. When its readings agree
///   on a delay more than `jumpSamples` from the target, the long averages restart from the short ones and
///   the target moves there at once: a reel transferred with another offset, or a seek into one, is lined
///   up within about 3 s instead of the 5 to 10 s the long averages alone take to forget the old one.
/// - The applied delay moves towards the target by at most `slewSamplesPerSecond`, frame by frame, so a
///   change is never heard as a jump. The decoder turns each bin's phase by it: left forward and right
///   back by half the delay each.
///
/// Sample counts are given at 48 kHz (`referenceRate`) and scaled with the rate, so the tracker behaves
/// the same in time at 44.1, 96 and 192 kHz; the STFT already scales with the rate.
///
/// **Seeks.** The decoder's `reset()` keeps the tracker: its averages and its delay belong to the track,
/// so a seek does not learn the delay again. A new decoder (a new track, a new format) starts from
/// scratch, or from the host's starting value (`AudioShaping.matrixAlignmentMicroseconds`). The same holds
/// for the mono centre's aligner.
///
/// Not thread safe: the decoder or aligner that owns it serialises every call.
final class ChannelAlignmentTracker {

    /// The rate the sample counts below are given at.
    static let referenceRate = 48_000.0
    /// The band the delay is read in, in Hz: where a centre sound's phase turns fastest while the
    /// matrix still carries it.
    static let bandHz: ClosedRange<Double> = 1000 ... 8000
    /// Time constant of the averages, in seconds.
    static let averagingSeconds = 4.0
    /// Frames from one reading to the next: 0.17 s at 48 kHz.
    static let readingFrames = 16
    /// The search, either way, in samples at 48 kHz (167 µs).
    static let searchSamples = 8.0
    /// The search's step, in samples at 48 kHz (about 1 µs).
    static let stepSamples = 0.05
    /// A reading within this of the search's edge does not count: the true delay may lie beyond it.
    static let edgeMarginSamples = 0.1
    /// The lowest confidence a reading counts at.
    static let minimumConfidence = 0.35
    /// No reading counts before this much of the track has passed, in seconds.
    static let warmUpSeconds = 1.0
    /// Counting readings in a row a new target takes.
    static let agreeingReadings = 3
    /// How far apart those readings may be, in samples at 48 kHz.
    static let agreementSamples = 0.3
    /// A target smaller than this is 0, in samples at 48 kHz (10 µs).
    static let deadbandSamples = 0.5
    /// The fastest the applied delay moves, in samples at 48 kHz a second (333 µs a second): a 5-sample
    /// change takes 0.3 s, a pitch change of 0.6 cents while it lasts. 4 a second, the prototype's, left
    /// dialogue out of line for longer after a scene whose music sat at another delay.
    static let slewSamplesPerSecond = 16.0
    /// How far apart the peaks of the cross-spectrum's real part and of its magnitude may be for a reading
    /// to count, in samples at 48 kHz (31 µs).
    static let envelopeToleranceSamples = 1.5
    /// Time constant of the short averages that catch a jump, in seconds.
    static let fastAveragingSeconds = 0.75
    /// How far the short averages' agreed delay has to be from the target to restart the long averages,
    /// in samples at 48 kHz (21 µs).
    static let jumpSamples = 1.0
    /// How far a target has to move from the one last reported before it is reported again, in samples
    /// at 48 kHz (5 µs). Readings wander by a few hundredths of a sample from target to target.
    static let reportStepSamples = 0.25

    /// The delay as the decoder last reported it, for its log line.
    struct Report: Equatable {
        /// Positive when the left channel is late.
        var microseconds: Double
        /// In samples at the stream's rate.
        var samples: Double
        /// True for the host's starting value, false for one the tracker found.
        var isStart: Bool
    }

    let sampleRate: Int
    let fftSize: Int
    /// Samples at the stream's rate per sample at 48 kHz.
    let scale: Double
    /// The search's reach, in samples at the stream's rate.
    let limit: Double

    private let hop: Int
    private let firstBin: Int
    private let binCount: Int
    private let gridCount: Int
    private let averaging: Double
    private let fastAveraging: Double
    private let slewPerFrame: Double
    // The averages over the band, long and short: the cross-spectrum (re, im interleaved) and the two powers.
    private let cross: UnsafeMutablePointer<Double>
    private let powerL: UnsafeMutablePointer<Double>
    private let powerR: UnsafeMutablePointer<Double>
    private let fastCross: UnsafeMutablePointer<Double>
    private let fastPowerL: UnsafeMutablePointer<Double>
    private let fastPowerR: UnsafeMutablePointer<Double>
    private var frames = 0
    private var recent: [Double] = []
    private var recentFast: [Double] = []
    private var reported: Double
    private var pendingReport: Report?

    /// The delay the tracker is moving towards, in samples at the stream's rate; positive when the left
    /// channel is late.
    private(set) var target: Double
    /// The delay applied to the frame last fed, in samples at the stream's rate.
    private(set) var applied: Double

    /// `startMicroseconds` is where the target and the applied delay start (nil or 0 for in time),
    /// clamped to the search and to 0 under the deadband. nil for an FFT size or rate the band does not
    /// fit in.
    init?(sampleRate: Int, fftSize: Int, startMicroseconds: Double? = nil) {
        guard sampleRate > 0, fftSize >= 16, fftSize & (fftSize - 1) == 0 else { return nil }
        self.sampleRate = sampleRate
        self.fftSize = fftSize
        hop = fftSize / 4
        scale = Double(sampleRate) / Self.referenceRate
        limit = Self.searchSamples * scale
        let bins = fftSize / 2 + 1
        var first = -1, last = -1
        for k in 0..<bins {
            let f = Double(k) * Double(sampleRate) / Double(fftSize)
            if f >= Self.bandHz.lowerBound, f <= Self.bandHz.upperBound {
                if first < 0 { first = k }
                last = k
            }
        }
        guard first >= 0 else { return nil }
        firstBin = first
        binCount = last - first + 1
        gridCount = 2 * Int((Self.searchSamples / Self.stepSamples).rounded()) + 1
        let hopSeconds = Double(fftSize / 4) / Double(sampleRate)
        averaging = exp(-hopSeconds / Self.averagingSeconds)
        fastAveraging = exp(-hopSeconds / Self.fastAveragingSeconds)
        slewPerFrame = Self.slewSamplesPerSecond * scale * Double(fftSize / 4) / Double(sampleRate)
        cross = .allocate(capacity: 2 * binCount)
        powerL = .allocate(capacity: binCount)
        powerR = .allocate(capacity: binCount)
        fastCross = .allocate(capacity: 2 * binCount)
        fastPowerL = .allocate(capacity: binCount)
        fastPowerR = .allocate(capacity: binCount)
        for p in [cross, fastCross] { p.update(repeating: 0, count: 2 * binCount) }
        for p in [powerL, powerR, fastPowerL, fastPowerR] { p.update(repeating: 0, count: binCount) }

        var start = 0.0
        if let us = startMicroseconds, us.isFinite {
            start = min(max(us * 1e-6 * Double(sampleRate), -limit), limit)
            if abs(start) < Self.deadbandSamples * scale { start = 0 }
        }
        target = start
        applied = start
        reported = start
        if start != 0 {
            pendingReport = Report(microseconds: start / Double(sampleRate) * 1e6, samples: start, isStart: true)
        }
    }

    deinit {
        for p in [cross, powerL, powerR, fastCross, fastPowerL, fastPowerR] { p.deallocate() }
    }

    /// The target in microseconds; positive when the left channel is late.
    var targetMicroseconds: Double { target / Double(sampleRate) * 1e6 }
    /// The applied delay in microseconds.
    var appliedMicroseconds: Double { applied / Double(sampleRate) * 1e6 }

    /// The report due since the last call, if any: the starting value, or a target that moved by
    /// `reportStepSamples` or more, or to or from 0.
    func takeReport() -> Report? {
        defer { pendingReport = nil }
        return pendingReport
    }

    /// Feeds one frame's spectra (`fftSize / 2 + 1` bins, re and im interleaved) and returns the delay
    /// to apply to that frame, in samples at the stream's rate.
    func frame(left: UnsafePointer<Double>, right: UnsafePointer<Double>) -> Double {
        frames += 1
        let a = min(averaging, Double(frames - 1) / Double(frames))
        let b = 1 - a
        let fa = min(fastAveraging, Double(frames - 1) / Double(frames))
        let fb = 1 - fa
        for i in 0..<binCount {
            let k = firstBin + i
            let lr = left[2 * k], li = left[2 * k + 1]
            let rr = right[2 * k], ri = right[2 * k + 1]
            // left * conj(right), and the two powers
            let cre = lr * rr + li * ri, cim = li * rr - lr * ri
            let pl = lr * lr + li * li, pr = rr * rr + ri * ri
            cross[2 * i] = a * cross[2 * i] + b * cre
            cross[2 * i + 1] = a * cross[2 * i + 1] + b * cim
            powerL[i] = a * powerL[i] + b * pl
            powerR[i] = a * powerR[i] + b * pr
            fastCross[2 * i] = fa * fastCross[2 * i] + fb * cre
            fastCross[2 * i + 1] = fa * fastCross[2 * i + 1] + fb * cim
            fastPowerL[i] = fa * fastPowerL[i] + fb * pl
            fastPowerR[i] = fa * fastPowerR[i] + fb * pr
        }
        if frames % Self.readingFrames == 0 { read() }
        let step = min(max(target - applied, -slewPerFrame), slewPerFrame)
        applied += step
        return applied
    }

    /// One reading of each set of averages, and the target they may set.
    private func read() {
        let slow = reading(cross: cross, powerL: powerL, powerR: powerR)
        if let estimate = slow {
            recent.append(estimate)
            if recent.count > Self.agreeingReadings { recent.removeFirst(recent.count - Self.agreeingReadings) }
            if let median = agreed(recent) { target = median }
        } else {
            recent.removeAll(keepingCapacity: true)
        }
        if let estimate = reading(cross: fastCross, powerL: fastPowerL, powerR: fastPowerR) {
            recentFast.append(estimate)
            if recentFast.count > Self.agreeingReadings {
                recentFast.removeFirst(recentFast.count - Self.agreeingReadings)
            }
            if let median = agreed(recentFast), abs(median - target) > Self.jumpSamples * scale {
                // A jump: the long averages restart from the short ones.
                cross.update(from: fastCross, count: 2 * binCount)
                powerL.update(from: fastPowerL, count: binCount)
                powerR.update(from: fastPowerR, count: binCount)
                recent.removeAll(keepingCapacity: true)
                target = median
            }
        } else {
            recentFast.removeAll(keepingCapacity: true)
        }
        let moved = abs(target - reported) >= Self.reportStepSamples * scale || (target == 0) != (reported == 0)
        if moved {
            reported = target
            pendingReport = Report(microseconds: targetMicroseconds, samples: target, isStart: false)
        }
    }

    /// The median of `readings` when there are `agreeingReadings` of them within `agreementSamples`,
    /// brought to 0 under the deadband; nil otherwise.
    private func agreed(_ readings: [Double]) -> Double? {
        guard readings.count == Self.agreeingReadings, let lo = readings.min(), let hi = readings.max(),
              hi - lo <= Self.agreementSamples * scale else { return nil }
        let median = readings.sorted()[Self.agreeingReadings / 2]
        return abs(median) >= Self.deadbandSamples * scale ? median : 0
    }

    /// The delay a set of averages reads, in samples at the stream's rate; nil when the reading does not
    /// count (too little confidence, at the edge, out of phase, or too early).
    private func reading(cross: UnsafeMutablePointer<Double>, powerL: UnsafeMutablePointer<Double>,
                         powerR: UnsafeMutablePointer<Double>) -> Double? {
        var norm = 1e-30
        for i in 0..<binCount { norm += (powerL[i] * powerR[i]).squareRoot() }
        let half = gridCount / 2
        var bestReal = -Double.infinity, realIndex = 0
        var bestMagnitude = -Double.infinity, magnitudeIndex = 0
        for g in 0..<gridCount {
            let tau = Double(g - half) * Self.stepSamples * scale
            // e^(j 2 pi k tau / n) along the band, by recurrence from its first bin.
            let delta = 2 * Double.pi * tau / Double(fftSize)
            let theta0 = delta * Double(firstBin)
            var c = cos(theta0), s = sin(theta0)
            let cd = cos(delta), sd = sin(delta)
            var re = 0.0, im = 0.0
            for i in 0..<binCount {
                let gr = cross[2 * i], gi = cross[2 * i + 1]
                re += gr * c - gi * s
                im += gr * s + gi * c
                let nc = c * cd - s * sd
                s = c * sd + s * cd
                c = nc
            }
            if re > bestReal { bestReal = re; realIndex = g }
            let magnitude = re * re + im * im
            if magnitude > bestMagnitude { bestMagnitude = magnitude; magnitudeIndex = g }
        }
        let estimate = Double(realIndex - half) * Self.stepSamples * scale
        let envelope = Double(magnitudeIndex - half) * Self.stepSamples * scale
        let confidence = bestReal / norm
        let counts = confidence >= Self.minimumConfidence
            && abs(estimate) < limit - Self.edgeMarginSamples * scale
            && abs(estimate - envelope) <= Self.envelopeToleranceSamples * scale
            && Double(frames) * Double(hop) / Double(sampleRate) >= Self.warmUpSeconds
        return counts ? estimate : nil
    }

    /// The log line's words for a report: "left channel 70.6 µs late", or "left and right in time".
    static func describe(_ report: Report, sampleRate: Int) -> String {
        guard report.samples != 0 else { return "left and right in time" }
        let side = report.samples > 0 ? "left" : "right"
        let late = String(format: "%.1f µs late (%.2f samples at ", abs(report.microseconds), abs(report.samples))
        return "\(side) channel " + late + "\(sampleRate) Hz)"
            + (report.isStart ? " to start, the host's value" : ", lining it up")
    }
}
