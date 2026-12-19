import XCTest
@testable import AetherEngine

/// The mono centre lines up a late left or right channel before it sums the two (`MonoCentreAligner`, with
/// the matrix decode's `ChannelAlignmentTracker`). Summed as it is, a channel d samples late cancels the other
/// at fs / (2 d): 8 kHz for 3 samples at 48 kHz, 14 kHz for 1.7.
///
/// The signals: one mono sound in both channels (noise), a little hiss of its own in each channel 20 dB down,
/// and one channel delayed by a fraction of a sample (a windowed sinc). Levels are read as the centre's energy in
/// a band against the mono sound's own in the same stretch.
final class MonoCentreChannelAlignmentTests: XCTestCase {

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

    private func interleave(_ l: [Double], _ r: [Double]) -> [Float] {
        var out = [Float](repeating: 0, count: 2 * l.count)
        for i in 0..<l.count { out[2 * i] = Float(l[i]); out[2 * i + 1] = Float(r[i]) }
        return out
    }

    /// A dual-mono pair with the left channel `leftLate` samples late (negative: the right late), and the mono
    /// sound itself, for reference.
    private func dualMono(seconds: Double, leftLate: Double, seed: UInt64 = 1, rate: Int? = nil,
                          hiss: Double = 0.01) -> (stereo: [Float], mono: [Double]) {
        let n = Int(seconds * Double(rate ?? self.rate))
        let c = noise(n, seed: seed)
        var l = c, r = c
        if hiss > 0 {
            l = zip(c, noise(n, seed: seed + 100, level: hiss)).map { $0 + $1 }
            r = zip(c, noise(n, seed: seed + 200, level: hiss)).map { $0 + $1 }
        }
        if leftLate > 0 { l = delayed(l, by: leftLate) } else if leftLate < 0 { r = delayed(r, by: -leftLate) }
        return (interleave(l, r), c)
    }

    /// Runs `stereo` through an aligner (5.1 out) one hop at a time, or in `chunk`-sized pieces, and returns the
    /// output, the delay applied to each frame in samples, and the pts each emit carried.
    private func centre(_ stereo: [Float], rate: Int? = nil, start: Double? = nil, chunk: Int? = nil,
                        resetAfter seconds: Double? = nil)
        -> (out: [Float], applied: [Double], pts: [Int64?], counts: [Int], aligner: MonoCentreAligner) {
        let r = rate ?? self.rate
        let aligner = MonoCentreAligner(sampleRate: r, alignmentStartMicroseconds: start)!
        let step = chunk ?? aligner.hop
        let total = stereo.count / 2
        let resetAt = seconds.map { Int($0 * Double(r)) / step * step }
        var out: [Float] = []
        var applied: [Double] = []
        var pts: [Int64?] = []
        var counts: [Int] = []
        stereo.withUnsafeBufferPointer { buf in
            var at = 0
            while at < total {
                if at == resetAt { aligner.reset() }
                let n = min(step, total - at)
                aligner.process(buf.baseAddress! + 2 * at, frames: n, pts: Int64(at)) { o, count, p in
                    out.append(contentsOf: UnsafeBufferPointer(start: o, count: count * 6))
                    pts.append(p)
                    counts.append(count)
                }
                if chunk == nil, n == step { applied.append(aligner.alignment.applied) }
                at += n
            }
        }
        aligner.drain { o, count, p in
            out.append(contentsOf: UnsafeBufferPointer(start: o, count: count * 6))
            pts.append(p)
            counts.append(count)
        }
        return (out, applied, pts, counts, aligner)
    }

    /// The centre's energy in `band` (Hz) over `from`...`to` seconds against `reference`'s in the same samples,
    /// in dB.
    private func bandLevelDB(_ frames: [Float], against reference: [Double], band: ClosedRange<Double>,
                             from: Double, to: Double) -> Double {
        let size = 4096
        let fft = MatrixSurroundFFT(size: size)
        let lo = Int(band.lowerBound * Double(size) / Double(rate))
        let hi = Int(band.upperBound * Double(size) / Double(rate))
        var start = Int(from * Double(rate))
        let end = Int(to * Double(rate))
        let re = UnsafeMutablePointer<Float>.allocate(capacity: size)
        let im = UnsafeMutablePointer<Float>.allocate(capacity: size)
        defer { re.deallocate(); im.deallocate() }
        func energy(_ sample: (Int) -> Float) -> Double {
            for t in 0..<size {
                let w = Float(0.5 - 0.5 * cos(2 * Double.pi * Double(t) / Double(size)))
                re[t] = sample(start + t) * w
                im[t] = 0
            }
            fft.forward(re: re, im: im)
            var e = 0.0
            for k in lo...hi { e += Double(re[k] * re[k] + im[k] * im[k]) }
            return e
        }
        var out = 0.0, ref = 0.0
        while start + size <= end {
            out += energy { frames[$0 * 6 + 2] }
            ref += energy { Float(reference[$0]) }
            start += size
        }
        return 10 * log10(max(out, 1e-30) / max(ref, 1e-30))
    }

    // MARK: - Lining up

    func testALateLeftChannelIsLinedUpAndTheNotchAt8KilohertzFillsBackIn() {
        let (stereo, mono) = dualMono(seconds: 4.5, leftLate: 3.0)
        let lined = centre(stereo)
        XCTAssertEqual(lined.aligner.alignment.target, 3.0, accuracy: 0.1)
        XCTAssertEqual(lined.applied.last!, 3.0, accuracy: 0.1)
        let hopSeconds = 512.0 / Double(rate)
        let settled = lined.applied.firstIndex { abs($0 - 3.0) < 0.1 }.map { Double($0 + 1) * hopSeconds }
        XCTAssertLessThan(settled ?? .infinity, 2.0)
        // Lined up, 7 to 9 kHz comes back at the mono sound's own level.
        XCTAssertEqual(bandLevelDB(lined.out, against: mono, band: 7000 ... 9000, from: 2.5, to: 4.4), 0, accuracy: 1)
        // The plain sum, as the matrix makes it, loses most of it.
        var plain = [Float](repeating: 0, count: stereo.count / 2 * 6)
        for i in 0..<(stereo.count / 2) { plain[i * 6 + 2] = 0.5 * stereo[2 * i] + 0.5 * stereo[2 * i + 1] }
        XCTAssertLessThan(bandLevelDB(plain, against: mono, band: 7000 ... 9000, from: 2.5, to: 4.4), -10)
    }

    func testALateRightChannelIsLinedUpTheOtherWay() {
        let (stereo, mono) = dualMono(seconds: 4.5, leftLate: -1.7)
        let lined = centre(stereo)
        XCTAssertEqual(lined.aligner.alignment.target, -1.7, accuracy: 0.1)
        XCTAssertEqual(lined.aligner.alignment.targetMicroseconds, -1.7 / 48_000 * 1e6, accuracy: 2.5)
        // 1.7 samples notch the plain sum at 14.1 kHz.
        XCTAssertEqual(bandLevelDB(lined.out, against: mono, band: 13000 ... 15000, from: 2.5, to: 4.4), 0, accuracy: 1)
    }

    func testAReelWithAnotherOffsetIsFollowedWithinThreeSeconds() {
        let first = dualMono(seconds: 3.5, leftLate: 0, seed: 11).stereo
        let second = dualMono(seconds: 4.5, leftLate: 3.0, seed: 12).stereo
        let lined = centre(first + second)
        let hop = 512.0 / Double(rate)
        let change = Int(3.5 / hop)
        let followed = lined.applied[change...].firstIndex { abs($0 - 3.0) < 0.25 }
        XCTAssertNotNil(followed)
        XCTAssertLessThan(Double((followed ?? .max) - change) * hop, 3.0)
    }

    // MARK: - What stays as it was

    func testATrackInTimeComesOutBitForBitAsTheMatrixSummedIt() {
        // The hiss makes the two channels differ, so this is the sum and not a copy of either.
        let (stereo, _) = dualMono(seconds: 3, leftLate: 0)
        let lined = centre(stereo)
        XCTAssertEqual(lined.aligner.alignment.target, 0)
        XCTAssertTrue(lined.applied.allSatisfy { $0 == 0 })
        XCTAssertNil(lined.aligner.alignment.takeReport())
        let frames = stereo.count / 2
        XCTAssertEqual(lined.out.count, frames * 6)
        var exact = true
        for i in 0..<frames {
            let sum: Float = 0.5 * stereo[2 * i] + 0.5 * stereo[2 * i + 1]
            for c in 0..<6 where lined.out[i * 6 + c] != (c == 2 ? sum : 0) { exact = false }
        }
        XCTAssertTrue(exact, "every centre sample is 0.5 * left + 0.5 * right, every other channel 0")
    }

    func testIdenticalChannelsComeOutAsTheirOwnSamples() {
        let (stereo, _) = dualMono(seconds: 2, leftLate: 0, hiss: 0)
        let lined = centre(stereo)
        let frames = stereo.count / 2
        XCTAssertTrue((0..<frames).allSatisfy { lined.out[$0 * 6 + 2] == stereo[2 * $0] })
    }

    func testAnOffsetUnderTheDeadbandIsLeftAlone() {
        // 0.3 samples (6 us) is under the 0.5-sample deadband: the plain sum, bit for bit.
        let (stereo, _) = dualMono(seconds: 3, leftLate: 0.3)
        let lined = centre(stereo)
        let frames = stereo.count / 2
        XCTAssertTrue(lined.applied.allSatisfy { $0 == 0 })
        XCTAssertTrue((0..<frames).allSatisfy { lined.out[$0 * 6 + 2] == 0.5 * stereo[2 * $0] + 0.5 * stereo[2 * $0 + 1] })
    }

    // MARK: - Timing

    func testOutputSampleKIsInputSampleKAndCarriesItsPTS() {
        // A click in both channels at sample 20,000, fed in pieces that don't line up with the hop.
        var stereo = [Float](repeating: 0, count: 2 * 48_000)
        stereo[2 * 20_000] = 0.5
        stereo[2 * 20_000 + 1] = 0.5
        let lined = centre(stereo, chunk: 700)
        XCTAssertEqual(lined.out.count, 48_000 * 6, "every input sample comes out once")
        XCTAssertEqual(lined.out[20_000 * 6 + 2], 0.5)
        XCTAssertEqual(lined.out.enumerated().filter { $0.element != 0 }.map(\.offset), [20_000 * 6 + 2])
        // Each emit carries the pts of its first sample: the samples emitted before it.
        var emitted: Int64 = 0
        for (p, count) in zip(lined.pts, lined.counts) {
            XCTAssertEqual(p, emitted)
            emitted += Int64(count)
        }
    }

    func testASeekKeepsTheDelay() {
        let (stereo, _) = dualMono(seconds: 6, leftLate: 3.0)
        let lined = centre(stereo, resetAfter: 3.5)
        let hop = 512.0 / Double(rate)
        let afterReset = Int(3.5 / hop) + 1
        XCTAssertTrue(lined.applied[afterReset...].allSatisfy { abs($0 - 3.0) < 0.15 })
    }

    func testAStartingValueLinesUpFromTheFirstFrame() {
        // 62.5 us is 3 samples at 48 kHz.
        let (stereo, _) = dualMono(seconds: 3, leftLate: 3.0)
        let lined = centre(stereo, start: 62.5)
        XCTAssertEqual(lined.applied.first!, 3.0, accuracy: 1e-9)
        XCTAssertTrue(lined.applied.allSatisfy { abs($0 - 3.0) < 0.15 })
    }

    func testTheDelayIsTheSameInTimeAt44And96Kilohertz() {
        for r in [44_100, 96_000] {
            let late = 62.5e-6 * Double(r)
            let (stereo, _) = dualMono(seconds: 4, leftLate: late, rate: r)
            let lined = centre(stereo, rate: r)
            XCTAssertEqual(lined.aligner.alignment.targetMicroseconds, 62.5, accuracy: 2, "\(r) Hz")
        }
    }

    // MARK: - Where it runs

    func testOnlyAFrontPairIntoAnOutputWithACentreGetsAnAligner() {
        let fivePointOne: [Int32] = [0, 1, 2, 3, 4, 5], side: [Int32] = [0, 1, 2, 3, 9, 10]
        XCTAssertEqual(MonoCentreAligner.layout(source: [0, 1], output: fivePointOne), .fivePointOne)
        XCTAssertEqual(MonoCentreAligner.layout(source: [1, 0], output: side), .init(channels: 6, centre: 2))
        XCTAssertNil(MonoCentreAligner.layout(source: [2], output: fivePointOne), "1.0 keeps the matrix")
        XCTAssertNil(MonoCentreAligner.layout(source: [0, 3], output: fivePointOne))
        XCTAssertNil(MonoCentreAligner.layout(source: [0, 1], output: [0, 1]))
        XCTAssertNil(MonoCentreAligner(sampleRate: 4000))
        XCTAssertNil(MonoCentreAligner(sampleRate: rate, layout: .init(channels: 6, centre: 6)))
    }

    func testTheHostsStartingValueResolvesForAListedMonoStreamToo() {
        let shaping = AudioShaping(matrixSurroundStreams: [3], monoCentreStreams: [1, 3],
                                   matrixAlignmentMicroseconds: [1: 70.6, 2: 40, 3: -20])
        XCTAssertEqual(shaping.resolved(forStream: 1).matrixAlignmentStartMicroseconds, 70.6)
        XCTAssertNil(shaping.resolved(forStream: 2).matrixAlignmentStartMicroseconds, "on neither list")
        // On both lists: decoded, not centred, and the decode starts from the value.
        let both = shaping.resolved(forStream: 3)
        XCTAssertTrue(both.decodesMatrix(forSourceChannels: 2))
        XCTAssertFalse(both.centresMono(forSourceChannels: 2))
        XCTAssertEqual(both.matrixAlignmentStartMicroseconds, -20)
    }

    func testTheReportReadsAsTheLogLineHostsParse() {
        func line(_ us: Double, _ samples: Double, start: Bool) -> String {
            MonoCentreAligner.logLine(.init(microseconds: us, samples: samples, isStart: start), sampleRate: 48_000)
        }
        XCTAssertEqual(line(70.625, 3.39, start: false),
                       "[AudioShaping] mono centre: left channel 70.6 µs late (3.39 samples at 48000 Hz), lining it up")
        XCTAssertEqual(line(-61.0, -2.928, start: true),
                       "[AudioShaping] mono centre: right channel 61.0 µs late (2.93 samples at 48000 Hz) to start, the host's value")
        XCTAssertEqual(line(0, 0, start: false), "[AudioShaping] mono centre: left and right in time")
    }
}
