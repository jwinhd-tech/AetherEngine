import Foundation

/// Decodes a 4:2 matrix back into its four channels: left, centre, right and one surround, folded
/// into two by Dolby Stereo, Dolby Surround and Ultra Stereo (Lt/Rt). What
/// `AudioShaping.matrixSurroundStreams` runs, and usable on its own (offline, or to test it).
///
/// How, per STFT bin (2048-point frames at 48 kHz, 4096 at 96 kHz, 75% overlap, sqrt-Hann):
/// - The smoothed 2x2 covariance of Lt and Rt is split into its principal component and the one
///   orthogonal to it. Where each points on the L-C-R-S circle comes from the covariance: the
///   left/right balance and the in-phase/out-of-phase balance, the encoder's own geometry.
/// - The principal component is panned between its two neighbouring outputs at constant power,
///   divided by the matrix's own gain there, so a sound panned between two speakers comes back at
///   its level.
/// - The second component is steered the opposite way only as far as a long-term confidence says it
///   is a second source (dialogue with surround ambience) rather than a diffuse field.
/// - Whatever is not steered goes to all four outputs at equal power: the passive matrix.
/// - The surround keeps the encoder's 100 Hz to 7 kHz band. Outside it, what was steered to the
///   surround goes back to left and right as it sat in Lt/Rt.
///
/// The output is cinema playback of the four channels: the surround 15 ms late
/// (`surroundDelaySeconds`), split -3 dB into each rear of a pair, and the LFE silent (35 mm Dolby
/// Stereo has none). A `Layout` with one surround output takes it at full level.
///
/// With no surround band (`surroundBand` nil) there is no surround leg at all: what is steered to it
/// goes back to left and right as it sat in Lt/Rt at every frequency, so the decoder is a 3:2
/// left-centre-right decoder and its surround output stays silent. That is what `EsMatrixDecoder` runs
/// on a 5.1's surround pair to take a matrixed back centre back out.
///
/// **Channel alignment** (`alignsChannels`, on by default). A transfer whose left and right are a few
/// samples apart turns a centre sound out of phase towards high frequencies, which the steering reads as
/// surround. `ChannelAlignmentTracker` measures the delay from the spectra the decoder already has and
/// each frame is turned back into line before it is steered. A track that is in time comes out bit for
/// bit as without it. `reset()` keeps what the tracker has learned; `alignmentStartMicroseconds` is where a
/// new decoder starts. The ES matrix decode runs without it: a 5.1's surrounds are not one transfer's pair.
///
/// **Timing.** The STFT delays its content by `latency` samples. The decoder drops that priming and
/// carries the caller's timestamps itself, so output sample k is input sample k and carries that
/// sample's pts, and `drain` pushes the held tail out. Same contract as `AudioShapingGraph`.
///
/// Measured on synthetic Lt/Rt (each channel encoded alone, a source panned around the circle, a
/// diffuse field), the same numbers as the Python model this was ported from: each channel comes
/// back at 0.0 dB with more than 90 dB isolation, pans at 45 degrees within 0.1 dB of their total,
/// centre dialogue under room tone 20 dB down leaks into left and right about 39 dB down.
///
/// Not thread safe: the owner serialises every call, as for the shaping graph.
public final class MatrixSurroundDecoder {

    /// Where each decoded channel goes in the interleaved output frame.
    public struct Layout: Sendable, Equatable, Hashable {
        /// Width of an output frame.
        public var channels: Int
        public var left: Int
        public var right: Int
        public var centre: Int
        /// Written as silence; nil when the output has no LFE.
        public var lfe: Int?
        /// The surround goes to both. The same index twice means one surround output, at full level.
        public var surroundLeft: Int
        public var surroundRight: Int

        public init(channels: Int, left: Int, right: Int, centre: Int, lfe: Int?,
                    surroundLeft: Int, surroundRight: Int) {
            self.channels = channels
            self.left = left
            self.right = right
            self.centre = centre
            self.lfe = lfe
            self.surroundLeft = surroundLeft
            self.surroundRight = surroundRight
        }

        /// 5.1 in FFmpeg's and CoreAudio's default order: L R C LFE Ls Rs.
        public static let fivePointOne = Layout(channels: 6, left: 0, right: 1, centre: 2, lfe: 3,
                                                surroundLeft: 4, surroundRight: 5)

        /// The four decoded channels as they are, L R C S, one surround at full level.
        public static let fourChannel = Layout(channels: 4, left: 0, right: 1, centre: 2, lfe: nil,
                                               surroundLeft: 3, surroundRight: 3)

        var isValid: Bool {
            let used = [left, right, centre, surroundLeft, surroundRight] + (lfe.map { [$0] } ?? [])
            return channels > 0 && channels <= 8 && used.allSatisfy { $0 >= 0 && $0 < channels }
        }
    }

    /// How late the surround leaves, as a Dolby Stereo cinema processor plays it: leakage of the
    /// front into the surround is then heard from the front (precedence effect).
    public static let surroundDelaySeconds: Double = 0.015
    /// The band the encoder carries the surround in, in Hz.
    public static let surroundBandHz: ClosedRange<Double> = 100 ... 7000

    public let sampleRate: Int
    public let layout: Layout
    /// Content delay of the STFT, in samples; the decoder takes it back out of the timeline.
    public let latency: Int
    /// The band the surround keeps; nil when it keeps none (a left-centre-right decode).
    public let surroundBand: ClosedRange<Double>?
    /// Lines up a late left or right channel before the steering; nil when the decoder doesn't.
    let alignment: ChannelAlignmentTracker?
    let fftSize: Int
    let hop: Int
    let surroundDelay: Int

    // Steering parameters (the Python model's defaults).
    private let tauMilliseconds = 30.0
    private let tauLongMilliseconds = 250.0
    private let frequencySmoothing = 2
    private let betaLowDB = 3.0
    private let betaHighDB = 9.0

    private let bins: Int
    private let alpha: Double
    private let alphaLong: Double
    private let fft: MatrixSurroundFFT
    private let window: UnsafeMutablePointer<Float>
    private let surroundWeight: UnsafeMutablePointer<Double>
    private let surroundFold: UnsafeMutablePointer<Double>

    // Analysis history (the last fftSize input samples) and the hop being filled.
    private let historyL: UnsafeMutablePointer<Float>
    private let historyR: UnsafeMutablePointer<Float>
    private var staged = 0
    // Scratch for one frame.
    private let zRe: UnsafeMutablePointer<Float>
    private let zIm: UnsafeMutablePointer<Float>
    private let wRe: UnsafeMutablePointer<Float>
    private let wIm: UnsafeMutablePointer<Float>
    private let specL: UnsafeMutablePointer<Double>   // re, im interleaved per bin
    private let specR: UnsafeMutablePointer<Double>
    private let instant: UnsafeMutablePointer<Double> // 4 quantities x bins
    private let smoothed: UnsafeMutablePointer<Double>
    private let covariance: UnsafeMutablePointer<Double>
    private let covarianceLong: UnsafeMutablePointer<Double>
    private let outSpec: UnsafeMutablePointer<Double> // 4 channels x bins x (re, im)
    // Overlap-add of the four decoded channels.
    private let accumulator: UnsafeMutablePointer<Float>
    // Surround delay line.
    private let delayLine: UnsafeMutablePointer<Float>
    private var delayIndex = 0
    // Output frames waiting to be emitted, interleaved at `layout.channels`.
    private var output: [Float] = []
    private var outputCount = 0

    private var trimRemaining: Int
    private var inputSamples: Int64 = 0
    private var emittedSamples: Int64 = 0
    private var pending: [(pts: Int64?, count: Int)] = []
    private var ended = false

    /// True after `drain` until `reset()`.
    var hasEnded: Bool { ended }

    /// nil for a rate the decoder does not take (below 8 kHz or above 384 kHz) or an invalid layout.
    /// `surroundDelaySeconds` is clamped to 0...0.1; 0 leaves the surround undelayed. `surroundBand` is the
    /// band the surround keeps (`surroundBandHz` by default); nil keeps none, so everything steered to the
    /// surround goes back to left and right (a band that is not positive and rising counts as nil).
    /// `alignsChannels` lines up a late left or right channel first (`ChannelAlignmentTracker`), starting
    /// from `alignmentStartMicroseconds` (positive when the left channel is late; nil or 0 for in time).
    public init?(sampleRate: Int, layout: Layout = .fivePointOne,
                 surroundDelaySeconds delay: Double = MatrixSurroundDecoder.surroundDelaySeconds,
                 surroundBand: ClosedRange<Double>? = MatrixSurroundDecoder.surroundBandHz,
                 alignsChannels: Bool = true, alignmentStartMicroseconds: Double? = nil) {
        guard sampleRate >= 8000, sampleRate <= 384_000, layout.isValid else { return nil }
        self.sampleRate = sampleRate
        self.layout = layout
        let n = Self.fftSize(sampleRate: sampleRate)
        fftSize = n
        alignment = alignsChannels
            ? ChannelAlignmentTracker(sampleRate: sampleRate, fftSize: n, startMicroseconds: alignmentStartMicroseconds)
            : nil
        hop = n / 4
        latency = n - n / 4
        bins = n / 2 + 1
        let clampedDelay = delay.isFinite ? min(max(delay, 0), 0.1) : Self.surroundDelaySeconds
        surroundDelay = Int((clampedDelay * Double(sampleRate)).rounded())
        let hopSeconds = Double(n / 4) / Double(sampleRate)
        alpha = exp(-hopSeconds / (tauMilliseconds / 1000))
        alphaLong = exp(-hopSeconds / (tauLongMilliseconds / 1000))
        fft = MatrixSurroundFFT(size: n)

        window = .allocate(capacity: n)
        for t in 0..<n { window[t] = Float((0.5 - 0.5 * cos(2 * Double.pi * Double(t) / Double(n))).squareRoot()) }

        surroundWeight = .allocate(capacity: n / 2 + 1)
        surroundFold = .allocate(capacity: n / 2 + 1)
        let band = surroundBand.flatMap { b in
            b.lowerBound.isFinite && b.upperBound.isFinite && b.lowerBound > 0 && b.upperBound > b.lowerBound ? b : nil
        }
        self.surroundBand = band
        func raisedCosine(_ x: Double, _ a: Double, _ b: Double) -> Double {
            let t = min(max((x - a) / (b - a), 0), 1)
            return 0.5 - 0.5 * cos(Double.pi * t)
        }
        for k in 0...(n / 2) {
            let f = Double(k) * Double(sampleRate) / Double(n)
            let w = band.map { raisedCosine(f, 0.6 * $0.lowerBound, $0.lowerBound)
                * (1 - raisedCosine(f, $0.upperBound, 1.3 * $0.upperBound)) } ?? 0
            surroundWeight[k] = w
            surroundFold[k] = max(0, 1 - w * w).squareRoot()
        }

        historyL = .allocate(capacity: n)
        historyR = .allocate(capacity: n)
        zRe = .allocate(capacity: n)
        zIm = .allocate(capacity: n)
        wRe = .allocate(capacity: n)
        wIm = .allocate(capacity: n)
        specL = .allocate(capacity: 2 * (n / 2 + 1))
        specR = .allocate(capacity: 2 * (n / 2 + 1))
        instant = .allocate(capacity: 4 * (n / 2 + 1))
        smoothed = .allocate(capacity: 4 * (n / 2 + 1))
        covariance = .allocate(capacity: 4 * (n / 2 + 1))
        covarianceLong = .allocate(capacity: 4 * (n / 2 + 1))
        outSpec = .allocate(capacity: 8 * (n / 2 + 1))
        accumulator = .allocate(capacity: 4 * n)
        delayLine = .allocate(capacity: max(surroundDelay, 1))
        trimRemaining = n - n / 4
        reset()
    }

    deinit {
        for p in [window, historyL, historyR, zRe, zIm, wRe, wIm, accumulator, delayLine] { p.deallocate() }
        for p in [surroundWeight, surroundFold, specL, specR, instant, smoothed, covariance,
                  covarianceLong, outSpec] { p.deallocate() }
    }

    /// The STFT size for a rate: the window spans about 43 ms at any rate.
    static func fftSize(sampleRate: Int) -> Int {
        sampleRate > 100_000 ? 8192 : sampleRate > 50_000 ? 4096 : 2048
    }

    /// Drops everything in flight, for a seek or a restart. The channel alignment stays: its averages
    /// and its delay belong to the track, so a seek does not learn them again.
    public func reset() {
        historyL.update(repeating: 0, count: fftSize)
        historyR.update(repeating: 0, count: fftSize)
        accumulator.update(repeating: 0, count: 4 * fftSize)
        delayLine.update(repeating: 0, count: max(surroundDelay, 1))
        // The smoothing starts from silence, as the model's all-zero first frame leaves it.
        covariance.update(repeating: 0, count: 4 * bins)
        covarianceLong.update(repeating: 0, count: 4 * bins)
        delayIndex = 0
        staged = 0
        trimRemaining = latency
        inputSamples = 0
        emittedSamples = 0
        pending.removeAll(keepingCapacity: true)
        outputCount = 0
        ended = false
    }

    /// Hands `frames` frames of interleaved stereo Float32 (Lt, Rt) in, and every output frame that
    /// is ready out. `emit` gets interleaved frames `layout.channels` wide (valid only during the
    /// call), their count, and the caller pts of the first (in samples), nil where the caller had none.
    public func process(_ samples: UnsafePointer<Float>, frames: Int, pts: Int64?,
                        emit: (UnsafePointer<Float>, Int, Int64?) -> Void) {
        guard frames > 0, !ended else { return }
        pending.append((pts, frames))
        inputSamples += Int64(frames)
        var i = 0
        while i < frames {
            let take = min(hop - staged, frames - i)
            let base = fftSize - hop + staged
            for s in 0..<take {
                historyL[base + s] = samples[2 * (i + s)]
                historyR[base + s] = samples[2 * (i + s) + 1]
            }
            staged += take
            i += take
            if staged == hop { runFrame() }
        }
        flush(emit: emit)
    }

    /// Pushes the held tail out (silence through the STFT), then takes no input until `reset()`.
    public func drain(emit: (UnsafePointer<Float>, Int, Int64?) -> Void) {
        guard !ended else { return }
        ended = true
        // Pad the hop being filled with silence, then whole silent hops, until every real input
        // sample has left the overlap-add.
        while emittedSamples + Int64(outputCount) < inputSamples {
            let base = fftSize - hop + staged
            for s in 0..<(hop - staged) {
                historyL[base + s] = 0
                historyR[base + s] = 0
            }
            staged = hop
            runFrame()
        }
        let owed = Int(inputSamples - emittedSamples)
        if outputCount > owed { outputCount = owed }
        flush(emit: emit)
    }

    // MARK: - Frame

    private func runFrame() {
        let n = fftSize
        // Analysis: Lt in the real part, Rt in the imaginary part, one complex FFT.
        for t in 0..<n {
            zRe[t] = historyL[t] * window[t]
            zIm[t] = historyR[t] * window[t]
        }
        fft.forward(re: zRe, im: zIm)
        for k in 0..<bins {
            let kr = (n - k) & (n - 1)
            let a = Double(zRe[k]), b = Double(zIm[k]), c = Double(zRe[kr]), d = Double(zIm[kr])
            specL[2 * k] = (a + c) / 2; specL[2 * k + 1] = (b - d) / 2
            specR[2 * k] = (b + d) / 2; specR[2 * k + 1] = (c - a) / 2
        }
        if let alignment { align(with: alignment) }
        for k in 0..<bins {
            let lr = specL[2 * k], li = specL[2 * k + 1]
            let rr = specR[2 * k], ri = specR[2 * k + 1]
            instant[k] = lr * lr + li * li
            instant[bins + k] = rr * rr + ri * ri
            // Lt * conj(Rt)
            instant[2 * bins + k] = lr * rr + li * ri
            instant[3 * bins + k] = li * rr - lr * ri
        }
        smoothAcrossFrequency()
        let a = alpha, al = alphaLong
        for j in 0..<(4 * bins) {
            covariance[j] = a * covariance[j] + (1 - a) * smoothed[j]
            covarianceLong[j] = al * covarianceLong[j] + (1 - al) * smoothed[j]
        }
        for k in 0..<bins { steer(bin: k) }
        synthesize()
        // The first hop of the overlap-add is final.
        finalizeHop()
        // Slide the analysis history and the overlap-add by one hop.
        historyL.update(from: historyL + hop, count: n - hop)
        historyR.update(from: historyR + hop, count: n - hop)
        staged = 0
    }

    /// Feeds the frame's spectra to the tracker and turns them by the delay it applies: left forward and
    /// right back by half of it each, bin by bin (e^(+j pi f tau / fs) and its conjugate). A delay of 0
    /// leaves the frame untouched. A target the tracker reports goes to the log.
    private func align(with tracker: ChannelAlignmentTracker) {
        let tau = tracker.frame(left: specL, right: specR)
        if tau != 0 {
            let n = Double(fftSize)
            for k in 0..<bins {
                let angle = Double.pi * tau * Double(k) / n
                let c = cos(angle), s = sin(angle)
                let lr = specL[2 * k], li = specL[2 * k + 1]
                specL[2 * k] = lr * c - li * s
                specL[2 * k + 1] = lr * s + li * c
                let rr = specR[2 * k], ri = specR[2 * k + 1]
                specR[2 * k] = rr * c + ri * s
                specR[2 * k + 1] = ri * c - rr * s
            }
        }
        if let report = tracker.takeReport() {
            EngineLog.emit("[AudioShaping] matrix surround decode: "
                           + ChannelAlignmentTracker.describe(report, sampleRate: sampleRate), category: .session)
        }
    }

    /// Centred moving average over 2 * `frequencySmoothing` + 1 bins, edges repeated.
    private func smoothAcrossFrequency() {
        let m = frequencySmoothing, width = Double(2 * m + 1)
        for q in 0..<4 {
            let src = instant + q * bins, dst = smoothed + q * bins
            for k in 0..<bins {
                var sum = 0.0
                for j in -m...m { sum += src[min(max(k + j, 0), bins - 1)] }
                dst[k] = sum / width
            }
        }
    }

    private static let sq = 0.5.squareRoot()

    /// The pan of the direction (`cosPhi`, `sinPhi`) on the L-C-R-S circle (phi 0 L, pi/2 C, pi R,
    /// 3pi/2 S) with the unit phases `ph`, and the matrix gain there. Channels are L, R, C, S; a
    /// quadrant pans between two of them at constant power. The angle stays a cosine and a sine
    /// (no atan2, cos or sin per bin): each quadrant's own angle is the direction rotated back.
    private static func target(cosPhi c: Double, sinPhi s: Double, _ ph: MatrixQuad) -> (MatrixQuad, Double) {
        let ca: Double, sb: Double, sectorGain: Double
        let weights: (Double, Double, Double, Double)
        if s >= 0, c > 0 || (c == 0 && s == 0) {        // [0, pi/2): L-C
            ca = c; sb = s; sectorGain = sq
            weights = (ca, 0, sb, 0)
        } else if s > 0 {                               // [pi/2, pi): C-R
            ca = s; sb = -c; sectorGain = sq
            weights = (0, sb, ca, 0)
        } else if c < 0 {                               // [pi, 3pi/2): R-S
            ca = -c; sb = -s; sectorGain = 0
            weights = (0, ca, 0, sb)
        } else {                                        // [3pi/2, 2pi): S-L
            ca = -s; sb = c; sectorGain = 0
            weights = (sb, 0, 0, ca)
        }
        let g = 1 + 2 * ca * sb * sectorGain
        let gs = 1 / g.squareRoot()
        let t = MatrixQuad(weights.0 * gs * ph.l, weights.1 * gs * ph.r,
                           weights.2 * gs * ph.c, weights.3 * gs * ph.s)
        return (t, g)
    }

    /// Passive decodes of an Lt/Rt direction: L = Lt, R = Rt, C = (Lt + Rt) / sqrt2,
    /// S = -j (Lt - Rt) / sqrt2 (the -j undoes the encoder's +90 degrees on the surround).
    private static func passive(_ u0: MatrixComplex, _ u1: MatrixComplex) -> MatrixQuad {
        MatrixQuad(u0, u1, sq * (u0 + u1), (sq * (u1 - u0)).timesJ)
    }

    private func steer(bin k: Int) {
        let n4 = bins
        let rll = covariance[k], rrr = covariance[n4 + k]
        let rlr = MatrixComplex(covariance[2 * n4 + k], covariance[3 * n4 + k])
        let s0 = rll + rrr + 1e-20
        let s1 = rll - rrr, s2 = 2 * rlr.re, s3 = 2 * rlr.im
        let mag = min((s1 * s1 + s2 * s2 + s3 * s3).squareRoot(), s0)
        let lam1 = (s0 + mag) / 2, lam2 = (s0 - mag) / 2

        // Long-term eigenvalue ratio: confidence that the second component is a source of its own.
        let lll = covarianceLong[k], lrr = covarianceLong[n4 + k]
        let ls0 = lll + lrr + 1e-20
        let ls1 = lll - lrr, ls2 = 2 * covarianceLong[2 * n4 + k], ls3 = 2 * covarianceLong[3 * n4 + k]
        let lmag = min((ls1 * ls1 + ls2 * ls2 + ls3 * ls3).squareRoot(), ls0)
        let l1l = (ls0 + lmag) / 2, l2l = (ls0 - lmag) / 2
        let rdb = 10 * log10(max(l1l, 1e-30) / max(l2l, 1e-30 + 1e-6 * l1l))
        let beta = min(max((rdb - betaLowDB) / (betaHighDB - betaLowDB), 0), 1)

        // Principal eigenvector, from whichever of its two forms is better conditioned.
        let a0 = rlr, a1 = MatrixComplex(lam1 - rll, 0)
        let b0 = MatrixComplex(lam1 - rrr, 0), b1 = rlr.conj
        let na = a0.abs2 + a1.abs2, nb = b0.abs2 + b1.abs2
        let useB = nb > na
        var u0 = useB ? b0 : a0, u1 = useB ? b1 : a1
        let nn = max(useB ? nb : na, 1e-30).squareRoot()
        let degenerate = nn <= 1e-6 * s0
        if degenerate {
            u0 = MatrixComplex(1, 0); u1 = MatrixComplex(0, 0)
        } else {
            u0 = (1 / nn) * u0; u1 = (1 / nn) * u1
        }
        let w0 = MatrixComplex(-u1.re, u1.im), w1 = u0.conj
        let rho2 = degenerate ? 0 : min((s1 * s1 + s2 * s2) / max(mag * mag, 1e-30), 1)
        // The direction on the L-C-R-S circle (atan2(s2, s1)), and the opposite one.
        let radius = (s1 * s1 + s2 * s2).squareRoot()
        let cosPhi = radius > 0 ? s1 / radius : 1, sinPhi = radius > 0 ? s2 / radius : 0

        let wu = Self.passive(u0, u1), ww = Self.passive(w0, w1)
        var (t1, g1) = Self.target(cosPhi: cosPhi, sinPhi: sinPhi, wu.unitPhases)
        var (t2, g2) = Self.target(cosPhi: -cosPhi, sinPhi: -sinPhi, ww.unitPhases)

        let st1 = min(max((lam1 - (1 - beta) * lam2) * rho2, 0), lam1)
        let st2 = min(max(beta * lam2 * rho2, 0), lam2)

        var v1 = Self.sq * wu, v2 = Self.sq * ww
        let sw = surroundWeight[k], fold = surroundFold[k]
        // Outside the surround band the steered surround share goes back to L and R as it sat in
        // Lt/Rt (+j / -j at -3 dB); the passive spread's share is dropped (mix renormalises).
        func band(_ t: inout MatrixQuad, _ v: inout MatrixQuad) {
            let folded = (Self.sq * fold * t.s).timesJ
            t.l = t.l + folded
            t.r = t.r - folded
            t.s = sw * t.s
            v.s = sw * v.s
        }
        band(&t1, &v1)
        band(&t2, &v2)
        func mix(_ t: MatrixQuad, _ g: Double, _ v: MatrixQuad, _ lam: Double, _ st: Double) -> MatrixQuad {
            let gt = (st / max(lam, 1e-30)).squareRoot()
            let gr = (max(lam - st, 0) / max(lam, 1e-30)).squareRoot()
            let m = gt * t + gr * v
            let scale = (gt * gt / g + gr * gr).squareRoot() / max(m.power.squareRoot(), 1e-30)
            return scale * m
        }
        let m1 = mix(t1, g1, v1, lam1, st1)
        let m2 = mix(t2, g2, v2, lam2, st2)

        let xl = MatrixComplex(specL[2 * k], specL[2 * k + 1])
        let xr = MatrixComplex(specR[2 * k], specR[2 * k + 1])
        let p = u0.conj * xl + u1.conj * xr
        let q = w0.conj * xl + w1.conj * xr
        let y = MatrixQuad(m1.l * p + m2.l * q, m1.r * p + m2.r * q,
                           m1.c * p + m2.c * q, m1.s * p + m2.s * q)
        let base = 2 * k, stride = 2 * n4
        outSpec[base] = y.l.re; outSpec[base + 1] = y.l.im
        outSpec[stride + base] = y.r.re; outSpec[stride + base + 1] = y.r.im
        outSpec[2 * stride + base] = y.c.re; outSpec[2 * stride + base + 1] = y.c.im
        outSpec[3 * stride + base] = y.s.re; outSpec[3 * stride + base + 1] = y.s.im
    }

    /// Inverse FFTs of the four channels, two at a time (one as the real part, one as the
    /// imaginary), windowed into the overlap-add.
    private func synthesize() {
        let n = fftSize, half = n / 2
        for pair in 0..<2 {
            let ca = pair * 2, cb = pair * 2 + 1
            func spec(_ c: Int, _ k: Int) -> (Double, Double) {
                let re = outSpec[(c * bins + k) * 2]
                // DC and Nyquist are real in a real signal; their imaginary parts are dropped.
                let im = (k == 0 || k == half) ? 0 : outSpec[(c * bins + k) * 2 + 1]
                return (re, im)
            }
            for k in 0...half {
                let (ar, ai) = spec(ca, k), (br, bi) = spec(cb, k)
                // W = A + jB; conjugated for the inverse through the forward transform.
                wRe[k] = Float(ar - bi)
                wIm[k] = Float(-(ai + br))
            }
            for k in (half + 1)..<n {
                let (ar, ai) = spec(ca, n - k), (br, bi) = spec(cb, n - k)
                // W[k] = conj(A[n-k]) + j conj(B[n-k]), conjugated.
                wRe[k] = Float(ar + bi)
                wIm[k] = Float(-(br - ai))
            }
            fft.forward(re: wRe, im: wIm)
            // ifft(W) = conj(fft(conj(W))) / n: the real part is channel A, the imaginary part B.
            let scale = 0.5 / Float(n)
            let accA = accumulator + ca * n, accB = accumulator + cb * n
            for t in 0..<n {
                let w = window[t] * scale
                accA[t] += wRe[t] * w
                accB[t] -= wIm[t] * w
            }
        }
    }

    private func finalizeHop() {
        let n = fftSize
        let width = layout.channels
        let surroundGain: Float = layout.surroundLeft == layout.surroundRight ? 1 : Float(Self.sq)
        let needed = (outputCount + hop) * width
        if output.count < needed { output.append(contentsOf: [Float](repeating: 0, count: needed - output.count)) }
        let accL = accumulator, accR = accumulator + n, accC = accumulator + 2 * n, accS = accumulator + 3 * n
        for t in 0..<hop {
            if trimRemaining > 0 {
                trimRemaining -= 1
                continue
            }
            var s = accS[t]
            if surroundDelay > 0 {
                let delayed = delayLine[delayIndex]
                delayLine[delayIndex] = s
                delayIndex += 1
                if delayIndex == surroundDelay { delayIndex = 0 }
                s = delayed
            }
            let o = outputCount * width
            for c in 0..<width { output[o + c] = 0 }
            output[o + layout.left] = accL[t]
            output[o + layout.right] = accR[t]
            output[o + layout.centre] = accC[t]
            output[o + layout.surroundLeft] = s * surroundGain
            output[o + layout.surroundRight] = s * surroundGain
            outputCount += 1
        }
        for c in 0..<4 {
            let acc = accumulator + c * n
            acc.update(from: acc + hop, count: n - hop)
            (acc + n - hop).update(repeating: 0, count: hop)
        }
    }

    private func flush(emit: (UnsafePointer<Float>, Int, Int64?) -> Void) {
        guard outputCount > 0 else { return }
        let count = outputCount
        let pts = takePTS(count)
        emittedSamples += Int64(count)
        outputCount = 0
        output.withUnsafeBufferPointer { emit($0.baseAddress!, count, pts) }
    }

    /// The caller pts of the next `count` output samples' first sample, consuming them.
    private func takePTS(_ count: Int) -> Int64? {
        guard let head = pending.first else { return nil }
        let pts = head.pts
        var left = count
        while left > 0, !pending.isEmpty {
            if pending[0].count > left {
                pending[0].count -= left
                pending[0].pts = pending[0].pts.map { $0 + Int64(left) }
                left = 0
            } else {
                left -= pending[0].count
                pending.removeFirst()
            }
        }
        return pts
    }
}

/// A radix-2 complex FFT (forward, unnormalised, e^-j), in place on split arrays. Plain Swift, so it
/// runs and is tested the same on every platform; at 2048 points the decoder needs three per hop,
/// well under 1% of one core.
struct MatrixSurroundFFT {
    let size: Int
    private let bitReversed: [Int]
    private let cosTable: [Float]
    private let sinTable: [Float]

    init(size: Int) {
        precondition(size >= 2 && size & (size - 1) == 0, "FFT size must be a power of two")
        self.size = size
        var bits = 0
        while (1 << bits) < size { bits += 1 }
        bitReversed = (0..<size).map { i in
            var r = 0, v = i
            for _ in 0..<bits { r = (r << 1) | (v & 1); v >>= 1 }
            return r
        }
        cosTable = (0..<(size / 2)).map { Float(cos(2 * Double.pi * Double($0) / Double(size))) }
        sinTable = (0..<(size / 2)).map { Float(-sin(2 * Double.pi * Double($0) / Double(size))) }
    }

    func forward(re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>) {
        let n = size
        bitReversed.withUnsafeBufferPointer { rev in
            for i in 0..<n {
                let j = rev[i]
                if j > i {
                    let tr = re[i]; re[i] = re[j]; re[j] = tr
                    let ti = im[i]; im[i] = im[j]; im[j] = ti
                }
            }
        }
        cosTable.withUnsafeBufferPointer { cw in
            sinTable.withUnsafeBufferPointer { sw in
                var span = 2
                while span <= n {
                    let half = span / 2
                    let step = n / span
                    var start = 0
                    while start < n {
                        var k = 0
                        for j in 0..<half {
                            let wr = cw[k], wi = sw[k]
                            let a = start + j, b = a + half
                            let tr = re[b] * wr - im[b] * wi
                            let ti = re[b] * wi + im[b] * wr
                            re[b] = re[a] - tr
                            im[b] = im[a] - ti
                            re[a] += tr
                            im[a] += ti
                            k += step
                        }
                        start += span
                    }
                    span *= 2
                }
            }
        }
    }
}

/// A complex number for the decoder's per-bin steering. Value type, so the steering allocates nothing.
struct MatrixComplex {
    var re: Double
    var im: Double
    init(_ re: Double, _ im: Double) { self.re = re; self.im = im }
    static func + (a: MatrixComplex, b: MatrixComplex) -> MatrixComplex { MatrixComplex(a.re + b.re, a.im + b.im) }
    static func - (a: MatrixComplex, b: MatrixComplex) -> MatrixComplex { MatrixComplex(a.re - b.re, a.im - b.im) }
    static func * (a: MatrixComplex, b: MatrixComplex) -> MatrixComplex {
        MatrixComplex(a.re * b.re - a.im * b.im, a.re * b.im + a.im * b.re)
    }
    static func * (s: Double, a: MatrixComplex) -> MatrixComplex { MatrixComplex(s * a.re, s * a.im) }
    var conj: MatrixComplex { MatrixComplex(re, -im) }
    var abs2: Double { re * re + im * im }
    /// Multiplied by j.
    var timesJ: MatrixComplex { MatrixComplex(-im, re) }
}

/// One complex value per decoded channel: L, R, C, S.
struct MatrixQuad {
    var l: MatrixComplex
    var r: MatrixComplex
    var c: MatrixComplex
    var s: MatrixComplex
    init(_ l: MatrixComplex, _ r: MatrixComplex, _ c: MatrixComplex, _ s: MatrixComplex) {
        self.l = l; self.r = r; self.c = c; self.s = s
    }
    static func + (a: MatrixQuad, b: MatrixQuad) -> MatrixQuad { MatrixQuad(a.l + b.l, a.r + b.r, a.c + b.c, a.s + b.s) }
    static func * (k: Double, a: MatrixQuad) -> MatrixQuad { MatrixQuad(k * a.l, k * a.r, k * a.c, k * a.s) }
    var power: Double { l.abs2 + r.abs2 + c.abs2 + s.abs2 }
    var unitPhases: MatrixQuad {
        func unit(_ z: MatrixComplex) -> MatrixComplex {
            let m = max(z.abs2.squareRoot(), 1e-30)
            return MatrixComplex(z.re / m, z.im / m)
        }
        return MatrixQuad(unit(l), unit(r), unit(c), unit(s))
    }
}
