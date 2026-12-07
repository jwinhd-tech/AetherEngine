import XCTest
@testable import AetherEngine

/// The matrix surround decode: a stereo track the host lists in `AudioShaping.matrixSurroundStreams`
/// is decoded from its 4:2 matrix (Dolby Stereo, Dolby Surround, Ultra Stereo) back into left,
/// centre, right and a surround, and played as 5.1 (`MatrixSurroundDecoder`).
///
/// The signals are encoded the way the matrix encodes them: centre at -3 dB into both sides, the
/// surround at -3 dB into both sides with +90 degrees on one and -90 on the other. Levels are read
/// as power over a window that starts after the steering has settled.
final class MatrixSurroundDecodeTests: XCTestCase {

    // MARK: - Which tracks

    func testOnlyAListedStereoStreamIsDecoded() {
        let shaping = AudioShaping(matrixSurroundStreams: [1])
        XCTAssertTrue(shaping.isActive)
        XCTAssertTrue(shaping.resolved(forStream: 1).decodesMatrix(forSourceChannels: 2))
        XCTAssertFalse(shaping.resolved(forStream: 2).decodesMatrix(forSourceChannels: 2))
        XCTAssertFalse(shaping.resolved(forStream: 1).decodesMatrix(forSourceChannels: 6))
        XCTAssertFalse(shaping.resolved(forStream: 1).decodesMatrix(forSourceChannels: 1))
        XCTAssertFalse(shaping.resolved(forStream: nil).decodesMatrix(forSourceChannels: 2))
        // The session's own value is never resolved, so it never decodes.
        XCTAssertFalse(shaping.decodesMatrix(forSourceChannels: 2))
    }

    func testAListShapesOnlyTheTrackItNames() {
        let shaping = AudioShaping(matrixSurroundStreams: [1])
        XCTAssertTrue(shaping.resolved(forStream: 1).isActive(forSourceChannels: 2))
        XCTAssertFalse(shaping.resolved(forStream: 3).isActive(forSourceChannels: 2))
        XCTAssertFalse(shaping.resolved(forStream: 1).isActive(forSourceChannels: 6))
        XCTAssertEqual(shaping.resolved(forStream: 1).outputChannels(forSource: 2), 6)
        XCTAssertEqual(shaping.resolved(forStream: 3).outputChannels(forSource: 2), 2)
        XCTAssertEqual(shaping.resolved(forStream: 1).outputChannels(forSource: 6), 6)
    }

    func testACapBelowFivePointOneOrBinauralLeavesTheStereoAlone() {
        XCTAssertFalse(AudioShaping(maxChannels: 2, matrixSurroundStreams: [1])
            .resolved(forStream: 1).decodesMatrix(forSourceChannels: 2))
        XCTAssertFalse(AudioShaping(binaural: true, matrixSurroundStreams: [1])
            .resolved(forStream: 1).decodesMatrix(forSourceChannels: 2))
        XCTAssertTrue(AudioShaping(maxChannels: 6, matrixSurroundStreams: [1])
            .resolved(forStream: 1).decodesMatrix(forSourceChannels: 2))
    }

    func testBinauralAloneStaysBinauralOnlyNextToAList() {
        XCTAssertTrue(AudioShaping(binaural: true, matrixSurroundStreams: [1]).isBinauralOnly)
    }

    func testTheStateIsOffForATrackTheListDoesNotName() {
        let list = AudioShaping(matrixSurroundStreams: [1])
        XCTAssertEqual(AudioShapingState.derive(shaping: list, pipelineApplies: true), .applied)
        XCTAssertEqual(AudioShapingState.derive(shaping: list, pipelineApplies: false), .off)
        XCTAssertEqual(AudioShapingState.derive(
            shaping: AudioShaping(compressor: .night, matrixSurroundStreams: [1]), pipelineApplies: false), .unavailable)
    }

    func testClampingKeepsTheListAndTheResolution() {
        let resolved = AudioShaping(matrixSurroundStreams: [1, -4]).resolved(forStream: 1)
        XCTAssertEqual(resolved.clamped.matrixSurroundStreams, [1])
        XCTAssertTrue(resolved.clamped.decodesMatrix(forSourceChannels: 2))
        XCTAssertEqual(AudioShaping(matrixSurroundStreams: [3]).summary, "matrix surround streams 3")
        XCTAssertEqual(AudioShaping(matrixSurroundStreams: [3]).resolved(forStream: 3).summary, "matrix surround decode")
    }

    // MARK: - The decode

    private let rate = 48_000
    private let g = Float(0.5.squareRoot())

    /// `seconds` of Lt/Rt for one source of each channel (nil for none), each a sine at its own
    /// frequency. The surround's sine is carried as its quadrature, +90 degrees in Lt and -90 in Rt.
    private func encode(l: Double? = nil, c: Double? = nil, r: Double? = nil, s: Double? = nil,
                        seconds: Double = 2) -> [Float] {
        let n = Int(seconds * Double(rate))
        var out = [Float](repeating: 0, count: 2 * n)
        for i in 0..<n {
            let t = Double(i) / Double(rate)
            func sine(_ f: Double?) -> Float { f.map { Float(sin(2 * Double.pi * $0 * t)) } ?? 0 }
            // The quadrature of sin is -cos.
            let quad = s.map { Float(-cos(2 * Double.pi * $0 * t)) } ?? 0
            out[2 * i] = 0.25 * (sine(l) + g * sine(c) + g * quad)
            out[2 * i + 1] = 0.25 * (sine(r) + g * sine(c) - g * quad)
        }
        return out
    }

    /// Runs `stereo` through a decoder in uneven chunks and drains it; returns the output frames and
    /// every chunk's (pts, count).
    private func decode(_ stereo: [Float], layout: MatrixSurroundDecoder.Layout = .fourChannel,
                        delay: Double = 0, firstPTS: Int64 = 0) -> (frames: [Float], chunks: [(Int64?, Int)]) {
        let decoder = MatrixSurroundDecoder(sampleRate: rate, layout: layout, surroundDelaySeconds: delay)!
        var out: [Float] = []
        var chunks: [(Int64?, Int)] = []
        let total = stereo.count / 2
        var at = 0, step = 1
        stereo.withUnsafeBufferPointer { buf in
            while at < total {
                let n = min(step, total - at)
                decoder.process(buf.baseAddress! + 2 * at, frames: n, pts: firstPTS + Int64(at)) { o, count, pts in
                    out.append(contentsOf: UnsafeBufferPointer(start: o, count: count * layout.channels))
                    chunks.append((pts, count))
                }
                at += n
                step = step % 4000 + 997
            }
        }
        decoder.drain { o, count, pts in
            out.append(contentsOf: UnsafeBufferPointer(start: o, count: count * layout.channels))
            chunks.append((pts, count))
        }
        return (out, chunks)
    }

    /// Power of each output channel over 0.5...1.5 s, in dB relative to a full-scale-quarter sine.
    private func levels(_ frames: [Float], channels: Int) -> [Double] {
        let lo = rate / 2, hi = 3 * rate / 2
        return (0..<channels).map { c in
            var p = 0.0
            for i in lo..<hi { let v = Double(frames[i * channels + c]); p += v * v }
            p /= Double(hi - lo)
            return 10 * log10(max(p / (0.25 * 0.25 * 0.5), 1e-30))
        }
    }

    func testEachChannelComesBackAloneAtItsLevel() {
        for (channel, signal) in [(0, encode(l: 440)), (2, encode(c: 523)), (1, encode(r: 659)), (3, encode(s: 1000))] {
            let out = decode(signal).frames
            let db = levels(out, channels: 4)
            XCTAssertEqual(db[channel], 0, accuracy: 0.2, "channel \(channel) level")
            for other in 0..<4 where other != channel {
                XCTAssertLessThan(db[other], -60, "leak of channel \(channel) into \(other)")
            }
        }
    }

    func testAPanBetweenLeftAndCentreKeepsItsPower() {
        // A source panned at 45 degrees between left and centre: half its power in each.
        let n = 2 * rate
        var stereo = [Float](repeating: 0, count: 2 * n)
        for i in 0..<n {
            let v = Float(sin(2 * Double.pi * 300 * Double(i) / Double(rate)))
            stereo[2 * i] = 0.25 * (g * v + g * g * v)
            stereo[2 * i + 1] = 0.25 * (g * g * v)
        }
        let db = levels(decode(stereo).frames, channels: 4)
        let total = 10 * log10(pow(10, db[0] / 10) + pow(10, db[2] / 10))
        XCTAssertEqual(total, 0, accuracy: 0.2)
        XCTAssertEqual(db[0], -3, accuracy: 0.5)
        XCTAssertEqual(db[2], -3, accuracy: 0.5)
    }

    func testEveryInputSampleComesOutOnceWithItsOwnTimestamp() {
        let signal = encode(l: 440, c: 523, s: 1000, seconds: 1.3)
        let (frames, chunks) = decode(signal, firstPTS: 90_000)
        XCTAssertEqual(frames.count / 4, signal.count / 2)
        var expected: Int64 = 90_000
        for (pts, count) in chunks {
            XCTAssertEqual(pts, expected)
            expected += Int64(count)
        }
    }

    func testTheSTFTLatencyIsTakenBackOut() {
        // A centred click lands on the same sample in the centre output.
        let n = rate
        var stereo = [Float](repeating: 0, count: 2 * n)
        stereo[2 * 20_000] = 0.5 * g
        stereo[2 * 20_000 + 1] = 0.5 * g
        let frames = decode(stereo).frames
        var peak = 0, best: Float = 0
        for i in 0..<n where abs(frames[i * 4 + 2]) > best { best = abs(frames[i * 4 + 2]); peak = i }
        XCTAssertEqual(peak, 20_000)
    }

    func testFivePointOneDelaysAndSplitsTheSurroundAndLeavesTheLFESilent() {
        let signal = encode(s: 1000)
        let plain = decode(signal).frames
        let delay = MatrixSurroundDecoder.surroundDelaySeconds
        let out = decode(signal, layout: .fivePointOne, delay: delay).frames
        let shift = Int((delay * Double(rate)).rounded())
        XCTAssertEqual(shift, 720)
        for i in stride(from: rate / 2, to: 3 * rate / 2, by: 97) {
            let s = plain[(i - shift) * 4 + 3] * g
            XCTAssertEqual(out[i * 6 + 4], s, accuracy: 1e-5)
            XCTAssertEqual(out[i * 6 + 5], s, accuracy: 1e-5)
            XCTAssertEqual(out[i * 6 + 3], 0)
        }
    }

    func testTheWindowFollowsTheRate() {
        XCTAssertEqual(MatrixSurroundDecoder(sampleRate: 44_100)?.latency, 1536)
        XCTAssertEqual(MatrixSurroundDecoder(sampleRate: 48_000)?.latency, 1536)
        XCTAssertEqual(MatrixSurroundDecoder(sampleRate: 96_000)?.latency, 3072)
        XCTAssertEqual(MatrixSurroundDecoder(sampleRate: 192_000)?.latency, 6144)
        XCTAssertNil(MatrixSurroundDecoder(sampleRate: 4000))
        XCTAssertNil(MatrixSurroundDecoder(sampleRate: 48_000, layout: .init(
            channels: 2, left: 0, right: 1, centre: 2, lfe: nil, surroundLeft: 0, surroundRight: 1)))
    }

    func testTheSurroundDelayAndBandAreTheCinemaOnes() {
        XCTAssertEqual(MatrixSurroundDecoder.surroundDelaySeconds, 0.015)
        XCTAssertEqual(MatrixSurroundDecoder.surroundBandHz, 100 ... 7000)
        XCTAssertEqual(AudioShaping.matrixDecodedChannels, 6)
    }
}
