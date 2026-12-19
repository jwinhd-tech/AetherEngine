import Foundation

/// The mono centre of a listed dual-mono 2.0 track (`AudioShaping.monoCentreStreams`) with a late left or
/// right channel lined up before the two are summed.
///
/// **Why.** The centre is half of left plus half of right (`MonoCentre`). A transfer whose channels are a
/// few samples apart (a playback head's azimuth error, the fault the matrix decode lines up) sums them
/// half a cycle apart at fs / (2 x delay) and cancels the sound there: a notch at 8 kHz for 3 samples at
/// 48 kHz, 16 kHz for 1.5, which dulls the dialogue. Lined up first, the sum is whole again.
///
/// **How, per STFT frame** (the matrix decoder's frames: 2048 points at 48 kHz, 4096 at 96 kHz, 75%
/// overlap, sqrt-Hann):
/// - The frame's spectra feed a `ChannelAlignmentTracker`, the matrix decode's own, which finds the delay
///   between the channels and moves towards it slowly.
/// - The centre is half of left turned forward plus half of right turned back by half that delay each, bin
///   by bin, then the inverse STFT.
/// - A hop built only from frames with no delay applied is the plain time-domain sum instead,
///   `0.5 * left + 0.5 * right`, so a track in time comes out bit for bit as `MonoCentre`'s matrix played
///   it in the resampler.
///
/// Every other output channel is silent, as with the matrix.
///
/// **Timing.** The STFT delays its content by `latency` samples. The aligner drops that priming and carries
/// the caller's timestamps itself, so output sample k is input sample k and carries that sample's pts, and
/// `drain` pushes the held tail out. Same contract as `MatrixSurroundDecoder`. `reset()` (a seek) keeps the
/// tracker: the delay belongs to the track. A new aligner starts from the host's starting value for the
/// stream (`AudioShaping.matrixAlignmentMicroseconds`), or in time.
///
/// What `AudioShapingStage` runs for a listed front-pair source going out as 5.1 with a shaping graph. A 1.0
/// source has nothing to line up and keeps `MonoCentre`'s matrix, and so does a session without a graph.
///
/// Not thread safe: the owner serialises every call, as for the shaping graph.
final class MonoCentreAligner {

    /// Where the centre goes in the interleaved output frame; every other channel is written as silence.
    struct Layout: Sendable, Equatable, Hashable {
        /// Width of an output frame.
        var channels: Int
        var centre: Int

        /// 5.1 in FFmpeg's and CoreAudio's default order: L R C LFE Ls Rs.
        static let fivePointOne = Layout(channels: 6, centre: 2)

        var isValid: Bool { channels > 0 && channels <= 8 && centre >= 0 && centre < channels }
    }

    /// The layout for a source of `source` going out as `output` (FFmpeg's `AVChannel` numbers, as
    /// `MonoCentre` reads them): the source must be the front pair and the output must have a front
    /// centre. nil otherwise, a 1.0 source included: it has nothing to line up.
    static func layout(source: [Int32], output: [Int32]) -> Layout? {
        guard source.count == 2, MonoCentre.takes(source),
              let centre = output.firstIndex(of: MonoCentre.frontCentre) else { return nil }
        let layout = Layout(channels: output.count, centre: centre)
        return layout.isValid ? layout : nil
    }

    /// The log line for a report of the tracker's: what a host reads the delay from.
    static func logLine(_ report: ChannelAlignmentTracker.Report, sampleRate: Int) -> String {
        "[AudioShaping] mono centre: " + ChannelAlignmentTracker.describe(report, sampleRate: sampleRate)
    }

    let sampleRate: Int
    let layout: Layout
    /// Content delay of the STFT, in samples; the aligner takes it back out of the timeline.
    let latency: Int
    let fftSize: Int
    let hop: Int
    /// Finds the delay between the channels and the one to apply to each frame.
    let alignment: ChannelAlignmentTracker

    private let bins: Int
    private let fft: MatrixSurroundFFT
    private let window: UnsafeMutablePointer<Float>
    // Analysis history (the last fftSize input samples) and the hop being filled.
    private let historyL: UnsafeMutablePointer<Float>
    private let historyR: UnsafeMutablePointer<Float>
    private var staged = 0
    // Scratch for one frame.
    private let zRe: UnsafeMutablePointer<Float>
    private let zIm: UnsafeMutablePointer<Float>
    private let specL: UnsafeMutablePointer<Double>   // re, im interleaved per bin
    private let specR: UnsafeMutablePointer<Double>
    // The centre's overlap-add.
    private let accumulator: UnsafeMutablePointer<Float>
    /// The delay applied to each frame the next finished hop is built from, newest last: fftSize / hop of
    /// them. All 0 means that hop is the plain sum.
    private var recentDelays: [Double]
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

    /// nil for a rate the matrix decoder does not take either (below 8 kHz or above 384 kHz) or an invalid
    /// layout. `alignmentStartMicroseconds` is where the delay starts (positive when the left channel is
    /// late; nil or 0 for in time).
    init?(sampleRate: Int, layout: Layout = .fivePointOne, alignmentStartMicroseconds: Double? = nil) {
        guard sampleRate >= 8000, sampleRate <= 384_000, layout.isValid else { return nil }
        let n = MatrixSurroundDecoder.fftSize(sampleRate: sampleRate)
        guard let tracker = ChannelAlignmentTracker(sampleRate: sampleRate, fftSize: n,
                                                    startMicroseconds: alignmentStartMicroseconds) else { return nil }
        self.sampleRate = sampleRate
        self.layout = layout
        fftSize = n
        hop = n / 4
        latency = n - n / 4
        bins = n / 2 + 1
        alignment = tracker
        fft = MatrixSurroundFFT(size: n)
        window = .allocate(capacity: n)
        for t in 0..<n { window[t] = Float((0.5 - 0.5 * cos(2 * Double.pi * Double(t) / Double(n))).squareRoot()) }
        historyL = .allocate(capacity: n)
        historyR = .allocate(capacity: n)
        zRe = .allocate(capacity: n)
        zIm = .allocate(capacity: n)
        specL = .allocate(capacity: 2 * (n / 2 + 1))
        specR = .allocate(capacity: 2 * (n / 2 + 1))
        accumulator = .allocate(capacity: n)
        recentDelays = [Double](repeating: 0, count: n / (n / 4))
        trimRemaining = n - n / 4
        reset()
    }

    deinit {
        for p in [window, historyL, historyR, zRe, zIm, accumulator] { p.deallocate() }
        for p in [specL, specR] { p.deallocate() }
    }

    /// Drops everything in flight, for a seek or a restart. The tracker stays: its averages and its delay
    /// belong to the track, so a seek does not learn them again.
    func reset() {
        historyL.update(repeating: 0, count: fftSize)
        historyR.update(repeating: 0, count: fftSize)
        accumulator.update(repeating: 0, count: fftSize)
        for i in recentDelays.indices { recentDelays[i] = 0 }
        staged = 0
        trimRemaining = latency
        inputSamples = 0
        emittedSamples = 0
        pending.removeAll(keepingCapacity: true)
        outputCount = 0
        ended = false
    }

    /// Hands `frames` frames of interleaved stereo Float32 in, and every output frame that is ready out.
    /// `emit` gets interleaved frames `layout.channels` wide (valid only during the call), their count, and
    /// the caller pts of the first (in samples), nil where the caller had none.
    func process(_ samples: UnsafePointer<Float>, frames: Int, pts: Int64?,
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
    func drain(emit: (UnsafePointer<Float>, Int, Int64?) -> Void) {
        guard !ended else { return }
        ended = true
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
        // Analysis: left in the real part, right in the imaginary part, one complex FFT.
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
        let tau = alignment.frame(left: specL, right: specR)
        if let report = alignment.takeReport() {
            EngineLog.emit(Self.logLine(report, sampleRate: sampleRate), category: .session)
        }
        recentDelays.removeFirst()
        recentDelays.append(tau)
        synthesize(delay: tau)
        finalizeHop()
        historyL.update(from: historyL + hop, count: n - hop)
        historyR.update(from: historyR + hop, count: n - hop)
        staged = 0
    }

    /// The frame's centre, half of each channel with left turned forward and right back by half of `delay`
    /// each (e^(+j pi f tau / fs) and its conjugate, as the matrix decoder turns them), inverse transformed
    /// and windowed into the overlap-add.
    private func synthesize(delay tau: Double) {
        let n = fftSize, half = n / 2
        // The centre's spectrum, conjugated for the inverse through the forward transform:
        // ifft(X) = conj(fft(conj(X))) / n, and the centre is real.
        let nn = Double(n)
        for k in 0...half {
            var lr = specL[2 * k], li = specL[2 * k + 1]
            var rr = specR[2 * k], ri = specR[2 * k + 1]
            if tau != 0 {
                let angle = Double.pi * tau * Double(k) / nn
                let c = cos(angle), s = sin(angle)
                (lr, li) = (lr * c - li * s, lr * s + li * c)
                (rr, ri) = (rr * c + ri * s, ri * c - rr * s)
            }
            let re = 0.5 * (lr + rr)
            // DC and Nyquist are real in a real signal; their imaginary parts are dropped.
            let im = (k == 0 || k == half) ? 0 : 0.5 * (li + ri)
            zRe[k] = Float(re)
            zIm[k] = Float(-im)
            if k != 0 && k != half {
                // X[n - k] = conj(X[k]), conjugated.
                zRe[n - k] = Float(re)
                zIm[n - k] = Float(im)
            }
        }
        fft.forward(re: zRe, im: zIm)
        let scale = 0.5 / Float(n)
        for t in 0..<n {
            accumulator[t] += zRe[t] * window[t] * scale
        }
    }

    /// The first hop of the overlap-add is final: no later frame reaches it.
    private func finalizeHop() {
        let n = fftSize
        let width = layout.channels
        let plain = recentDelays.allSatisfy { $0 == 0 }
        let needed = (outputCount + hop) * width
        if output.count < needed { output.append(contentsOf: [Float](repeating: 0, count: needed - output.count)) }
        for t in 0..<hop {
            if trimRemaining > 0 {
                trimRemaining -= 1
                continue
            }
            let o = outputCount * width
            for c in 0..<width { output[o + c] = 0 }
            // The oldest hop of the history is the one finishing: as `MonoCentre`'s matrix sums it.
            output[o + layout.centre] = plain ? 0.5 * historyL[t] + 0.5 * historyR[t] : accumulator[t]
            outputCount += 1
        }
        accumulator.update(from: accumulator + hop, count: n - hop)
        (accumulator + n - hop).update(repeating: 0, count: hop)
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
