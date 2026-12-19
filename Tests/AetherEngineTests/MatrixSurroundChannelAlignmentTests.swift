import XCTest
@testable import AetherEngine

/// The matrix surround decode lines up a late left or right channel before it steers
/// (`ChannelAlignmentTracker`). A transfer whose channels are a few samples apart turns a centre sound
/// out of phase towards high frequencies, and the steering then sends it to the surround: the s and t
/// sounds of the dialogue came from the rear speakers.
///
/// The signals: a centre sound (noise in both channels) with a little room tone of its own in each
/// channel, and one channel delayed by a fraction of a sample (a windowed sinc). Levels are read as the
/// surround's share of 4.5 to 6.5 kHz, where an offset of a few samples sends the most to the rears.
final class MatrixSurroundChannelAlignmentTests: XCTestCase {

    private let rate = 48_000

    // MARK: - Signals

    /// Deterministic noise, roughly Gaussian (a sum of four uniforms), at `level` RMS.
    private func noise(_ count: Int, seed: UInt64, level: Double = 0.1) -> [Double] {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        func uniform() -> Double {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Double(state >> 11) / Double(1 << 53)
        }
        return (0..<count).map { _ in
            (uniform() + uniform() + uniform() + uniform() - 2) * (3.0).squareRoot() * level
        }
    }

    /// `x` delayed by `delay` samples (a fraction allowed), with a 64-tap Blackman-windowed sinc.
    private func delayed(_ x: [Double], by delay: Double) -> [Double] {
        guard delay != 0 else { return x }
        let base = Int(delay.rounded(.down))
        let taps = (-31...32).map { k -> (Int, Double) in
            let t = Double(base + k) - delay
            let sinc = t == 0 ? 1 : sin(Double.pi * t) / (Double.pi * t)
            let w = (Double(k) + 31.5) / 64
            let blackman = 0.42 - 0.5 * cos(2 * Double.pi * w) + 0.08 * cos(4 * Double.pi * w)
            return (base + k, sinc * blackman)
        }
        return (0..<x.count).map { n in
            var sum = 0.0
            for (offset, h) in taps {
                let i = n - offset
                if i >= 0, i < x.count { sum += h * x[i] }
            }
            return sum
        }
    }

    /// A centre sound with the left channel `leftLate` samples late (negative: the right late), plus room
    /// tone 20 dB down in each channel, interleaved.
    private func centre(seconds: Double, leftLate: Double, seed: UInt64 = 1, rate: Int? = nil) -> [Float] {
        let n = Int(seconds * Double(rate ?? self.rate))
        let c = noise(n, seed: seed)
        let roomL = noise(n, seed: seed + 100, level: 0.01), roomR = noise(n, seed: seed + 200, level: 0.01)
        var l = zip(c, roomL).map { $0 + $1 }, r = zip(c, roomR).map { $0 + $1 }
        if leftLate > 0 { l = delayed(l, by: leftLate) } else if leftLate < 0 { r = delayed(r, by: -leftLate) }
        return interleave(l, r)
    }

    private func interleave(_ l: [Double], _ r: [Double]) -> [Float] {
        var out = [Float](repeating: 0, count: 2 * l.count)
        for i in 0..<l.count { out[2 * i] = Float(l[i]); out[2 * i + 1] = Float(r[i]) }
        return out
    }

    /// Runs `stereo` through a four-channel decoder (L R C S, no surround delay) one hop at a time and
    /// returns the output and the delay applied to each frame, in samples.
    private func decode(_ stereo: [Float], rate: Int? = nil, aligns: Bool = true, start: Double? = nil,
                        resetAfter seconds: Double? = nil) -> (out: [Float], applied: [Double], decoder: MatrixSurroundDecoder) {
        let r = rate ?? self.rate
        let decoder = MatrixSurroundDecoder(sampleRate: r, layout: .fourChannel, surroundDelaySeconds: 0,
                                            alignsChannels: aligns, alignmentStartMicroseconds: start)!
        let hop = decoder.fftSize / 4
        let total = stereo.count / 2
        let resetAt = seconds.map { Int($0 * Double(r)) / hop * hop }
        var out: [Float] = []
        var applied: [Double] = []
        stereo.withUnsafeBufferPointer { buf in
            var at = 0
            while at < total {
                if at == resetAt { decoder.reset() }
                let n = min(hop, total - at)
                decoder.process(buf.baseAddress! + 2 * at, frames: n, pts: Int64(at)) { o, count, _ in
                    out.append(contentsOf: UnsafeBufferPointer(start: o, count: count * 4))
                }
                if n == hop { applied.append(decoder.alignment?.applied ?? 0) }
                at += n
            }
        }
        decoder.drain { o, count, _ in out.append(contentsOf: UnsafeBufferPointer(start: o, count: count * 4)) }
        return (out, applied, decoder)
    }

    /// The surround's share of 4.5 to 6.5 kHz in percent, over `from`...`to` seconds of a decode.
    private func surroundShare(_ frames: [Float], from: Double, to: Double) -> Double {
        let size = 4096
        let fft = MatrixSurroundFFT(size: size)
        var energy = [Double](repeating: 0, count: 4)
        let lo = Int(4500.0 * Double(size) / Double(rate)), hi = Int(6500.0 * Double(size) / Double(rate))
        var start = Int(from * Double(rate))
        let end = Int(to * Double(rate))
        let re = UnsafeMutablePointer<Float>.allocate(capacity: size)
        let im = UnsafeMutablePointer<Float>.allocate(capacity: size)
        defer { re.deallocate(); im.deallocate() }
        while start + size <= end {
            for c in 0..<4 {
                for t in 0..<size {
                    let w = Float(0.5 - 0.5 * cos(2 * Double.pi * Double(t) / Double(size)))
                    re[t] = frames[(start + t) * 4 + c] * w
                    im[t] = 0
                }
                fft.forward(re: re, im: im)
                for k in lo..<hi { energy[c] += Double(re[k] * re[k] + im[k] * im[k]) }
            }
            start += size
        }
        return 100 * energy[3] / max(energy.reduce(0, +), 1e-30)
    }

    // MARK: - Lining up

    func testALateLeftChannelIsLinedUpAndItsSibilantsStayInFront() {
        let signal = centre(seconds: 4.5, leftLate: 3.0)
        let lined = decode(signal)
        XCTAssertEqual(lined.decoder.alignment!.target, 3.0, accuracy: 0.1)
        XCTAssertEqual(lined.applied.last!, 3.0, accuracy: 0.1)
        // Settled within 2 s.
        let hopSeconds = 512.0 / Double(rate)
        let settled = lined.applied.firstIndex { abs($0 - 3.0) < 0.1 }.map { Double($0 + 1) * hopSeconds }
        XCTAssertLessThan(settled ?? .infinity, 2.0)
        let plain = decode(signal, aligns: false)
        XCTAssertGreaterThan(surroundShare(plain.out, from: 2.5, to: 4.4), 30)
        XCTAssertLessThan(surroundShare(lined.out, from: 2.5, to: 4.4), 2)
    }

    func testALateRightChannelIsLinedUpTheOtherWay() {
        let lined = decode(centre(seconds: 4.5, leftLate: -1.7))
        XCTAssertEqual(lined.decoder.alignment!.target, -1.7, accuracy: 0.1)
        XCTAssertLessThan(surroundShare(lined.out, from: 2.5, to: 4.4), 2)
        XCTAssertEqual(lined.decoder.alignment!.targetMicroseconds, -1.7 / 48_000 * 1e6, accuracy: 2.5)
    }

    func testATrackInTimeComesOutBitForBitAsWithoutTheAlignment() {
        let signal = centre(seconds: 3, leftLate: 0)
        let lined = decode(signal)
        let plain = decode(signal, aligns: false)
        XCTAssertEqual(lined.decoder.alignment!.target, 0)
        XCTAssertTrue(lined.applied.allSatisfy { $0 == 0 })
        XCTAssertEqual(lined.out, plain.out)
        XCTAssertNil(lined.decoder.alignment!.takeReport())
    }

    func testAnOffsetUnderTheDeadbandIsLeftAlone() {
        // 0.3 samples (6 us) is under the 0.5-sample deadband: the track plays exactly as it is.
        let signal = centre(seconds: 3, leftLate: 0.3)
        XCTAssertEqual(decode(signal).out, decode(signal, aligns: false).out)
    }

    // MARK: - What it must not follow

    func testSurroundOnlySoundSetsNoTarget() {
        // The matrix's surround is out of phase in Lt/Rt. The real part of its cross-spectrum peaks 4 to 5
        // samples off (a sidelobe), which set a false target before the envelope test.
        let s = noise(Int(4.5 * Double(rate)), seed: 7)
        let white = decode(interleave(s, s.map { -$0 }))
        XCTAssertEqual(white.decoder.alignment!.target, 0)
        // The same band-limited to 3 to 7 kHz, where the sidelobe is the strongest.
        var band = s
        for (f, highPass) in [(3000.0, true), (3000.0, true), (7000.0, false), (7000.0, false)] {
            band = biquad(band, cutoff: f, highPass: highPass)
        }
        let limited = decode(interleave(band, band.map { -$0 }))
        XCTAssertEqual(limited.decoder.alignment!.target, 0)
        XCTAssertTrue(limited.applied.allSatisfy { $0 == 0 })
    }

    func testASpacedPairRecordingSetsNoTarget() {
        // Eight sources, each at its own delay between the microphones (up to 20 samples either way).
        let n = Int(5 * Double(rate))
        var l = [Double](repeating: 0, count: n), r = [Double](repeating: 0, count: n)
        let delays = [-17.3, -11.0, -6.4, -2.2, 3.1, 8.8, 13.5, 19.0]
        for (i, d) in delays.enumerated() {
            let source = noise(n, seed: UInt64(50 + i), level: 0.05)
            let dl = delayed(source, by: max(d, 0)), dr = delayed(source, by: max(-d, 0))
            for k in 0..<n { l[k] += dl[k]; r[k] += dr[k] }
        }
        let lined = decode(interleave(l, r))
        XCTAssertEqual(lined.decoder.alignment!.target, 0)
    }

    // MARK: - Following a change, seeks, starting values

    func testAReelWithAnotherOffsetIsFollowedWithinThreeSeconds() {
        // 3.5 s in time, then a reel whose left channel is 3 samples late.
        let first = centre(seconds: 3.5, leftLate: 0, seed: 11)
        let second = centre(seconds: 4.5, leftLate: 3.0, seed: 12)
        let lined = decode(first + second)
        let hop = 512.0 / Double(rate)
        let change = Int(3.5 / hop)
        let followed = lined.applied[change...].firstIndex { abs($0 - 3.0) < 0.25 }
        XCTAssertNotNil(followed)
        XCTAssertLessThan(Double((followed ?? .max) - change) * hop, 3.0)
        XCTAssertEqual(lined.applied.last!, 3.0, accuracy: 0.15)
    }

    func testASeekKeepsTheDelay() {
        let signal = centre(seconds: 6, leftLate: 3.0)
        let lined = decode(signal, resetAfter: 3.5)
        let hop = 512.0 / Double(rate)
        // From the first frame after the reset on, the delay stays where it was.
        let afterReset = Int(3.5 / hop) + 1
        XCTAssertTrue(lined.applied[afterReset...].allSatisfy { abs($0 - 3.0) < 0.15 })
    }

    func testAStartingValueLinesUpFromTheFirstFrame() {
        // 62.5 us is 3 samples at 48 kHz.
        let lined = decode(centre(seconds: 3, leftLate: 3.0), start: 62.5)
        XCTAssertEqual(lined.applied.first!, 3.0, accuracy: 1e-9)
        XCTAssertTrue(lined.applied.allSatisfy { abs($0 - 3.0) < 0.15 })
        let first = lined.decoder.alignment!.takeReport()
        XCTAssertNil(first, "the start was reported at the first frame and taken there")
    }

    func testAStartingValueThatNoLongerFitsIsLetGo() {
        // The host's remembered 3 samples on a track that is in time (a replaced file): back to 0.
        let lined = decode(centre(seconds: 4, leftLate: 0), start: 62.5)
        let hop = 512.0 / Double(rate)
        let back = lined.applied.firstIndex { $0 == 0 }
        XCTAssertNotNil(back)
        XCTAssertLessThan(Double(back ?? .max) * hop, 2.5)
    }

    func testTheDelayIsTheSameInTimeAt44And96Kilohertz() {
        for r in [44_100, 96_000] {
            let late = 62.5e-6 * Double(r)
            let signal = centre(seconds: 4, leftLate: late, rate: r)
            let lined = decode(signal, rate: r)
            XCTAssertEqual(lined.decoder.alignment!.targetMicroseconds, 62.5, accuracy: 2, "\(r) Hz")
        }
    }

    // MARK: - Where it runs

    func testTheEsMatrixDecodeDoesNotAlign() {
        XCTAssertFalse(EsMatrixDecoder(sampleRate: rate)!.alignsChannels)
        XCTAssertNil(MatrixSurroundDecoder(sampleRate: rate, alignsChannels: false)!.alignment)
        XCTAssertNotNil(MatrixSurroundDecoder(sampleRate: rate)!.alignment)
    }

    func testTheHostsStartingValueResolvesForItsListedStreamOnly() {
        let shaping = AudioShaping(matrixSurroundStreams: [1], matrixAlignmentMicroseconds: [1: 70.6, 2: 40])
        XCTAssertEqual(shaping.resolved(forStream: 1).matrixAlignmentStartMicroseconds, 70.6)
        XCTAssertNil(shaping.resolved(forStream: 2).matrixAlignmentStartMicroseconds, "not on the matrix list")
        XCTAssertNil(shaping.resolved(forStream: 3).matrixAlignmentStartMicroseconds)
        let clamped = AudioShaping(matrixSurroundStreams: [1], matrixAlignmentMicroseconds: [1: 900, 4: .nan, -2: 5]).clamped
        XCTAssertEqual(clamped.matrixAlignmentMicroseconds[1]!, 8 / 48_000 * 1e6, accuracy: 1e-9)
        XCTAssertNil(clamped.matrixAlignmentMicroseconds[4])
        XCTAssertNil(clamped.matrixAlignmentMicroseconds[-2])
        XCTAssertEqual(AudioShaping.matrixAlignmentRangeMicroseconds.upperBound, 1e6 / 6000, accuracy: 1e-9)
    }

    func testAChangeToTheStartingValuesAloneBuildsTheSamePipeline() {
        let a = AudioShaping(matrixSurroundStreams: [1], matrixAlignmentMicroseconds: [1: 70])
        let b = AudioShaping(matrixSurroundStreams: [1])
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.withoutAlignmentStarts, b.withoutAlignmentStarts)
        XCTAssertNotEqual(a.withoutAlignmentStarts, AudioShaping(matrixSurroundStreams: [2]).withoutAlignmentStarts)
    }

    // MARK: - The log line hosts read

    func testTheReportReadsAsTheLogLineHostsParse() {
        func line(_ us: Double, _ samples: Double, start: Bool) -> String {
            ChannelAlignmentTracker.describe(.init(microseconds: us, samples: samples, isStart: start), sampleRate: 48_000)
        }
        XCTAssertEqual(line(70.625, 3.39, start: false),
                       "left channel 70.6 µs late (3.39 samples at 48000 Hz), lining it up")
        XCTAssertEqual(line(-61.0, -2.928, start: false),
                       "right channel 61.0 µs late (2.93 samples at 48000 Hz), lining it up")
        XCTAssertEqual(line(70.625, 3.39, start: true),
                       "left channel 70.6 µs late (3.39 samples at 48000 Hz) to start, the host's value")
        XCTAssertEqual(line(0, 0, start: false), "left and right in time")
    }

    // MARK: - Helpers

    /// One second-order Butterworth section (RBJ), high- or low-pass.
    private func biquad(_ x: [Double], cutoff: Double, highPass: Bool) -> [Double] {
        let w = 2 * Double.pi * cutoff / Double(rate), alpha = sin(w) / (2 * 0.5.squareRoot()), c = cos(w)
        let b0 = highPass ? (1 + c) / 2 : (1 - c) / 2, b1 = highPass ? -(1 + c) : 1 - c, b2 = b0
        let a0 = 1 + alpha, a1 = -2 * c, a2 = 1 - alpha
        var y = [Double](repeating: 0, count: x.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for n in 0..<x.count {
            let v = (b0 * x[n] + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2) / a0
            x2 = x1; x1 = x[n]; y2 = y1; y1 = v
            y[n] = v
        }
        return y
    }
}
