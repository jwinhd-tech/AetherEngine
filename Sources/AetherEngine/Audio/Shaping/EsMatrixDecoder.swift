import Foundation

/// Takes a matrixed back centre back out of a 5.1's surround pair and plays the track as 7.1. What
/// `AudioShaping.esMatrixStreams` runs.
///
/// DTS-ES Matrix and Dolby Digital EX carry a back-centre channel folded into both surrounds at -3 dB,
/// in phase: surround left = Ls + 0.707 Cs, surround right = Rs + 0.707 Cs. Played as plain 5.1, the
/// back channel comes from both surround speakers, beside the listener. The pair is the same 3:2 matrix
/// as the front of a Dolby Stereo track, so it is decoded with `MatrixSurroundDecoder` with no surround
/// leg (`surroundBand` nil): what both surrounds share comes back as the back centre, what one of them
/// carries alone stays in it. Without the channel alignment: the two surrounds are separate channels of a
/// discrete mix, not one transfer's pair, so a delay between them is the mix's own.
///
/// The 7.1 it writes:
/// - Front left, right, centre and the LFE: the source's own, untouched.
/// - Side pair: the decoded left and right surrounds.
/// - Back pair: the back centre, -3 dB in each (`backGain`), so the pair carries it at its own power.
///
/// **Timing.** The decoder's STFT holds `latency` samples back; the front channels wait in a queue for
/// the decoded pair, so every output frame is one input frame. Output sample k is input sample k and
/// carries that sample's pts, and `drain` pushes the held tail out. Same contract as `AudioShapingGraph`.
///
/// No FFmpeg types: the owner reads the channel positions out of the layouts (`AudioShapingStage`), so
/// this file's tests run anywhere. Not thread safe: the owner serialises every call.
final class EsMatrixDecoder {

    /// Where each channel sits in an input frame (the source's 5.1) and an output frame (the 7.1).
    struct Layout: Sendable, Equatable, Hashable {
        /// Width of an input frame.
        var inputChannels: Int
        /// The source's front left, front right, centre, LFE, surround left and surround right.
        var input: [Int]
        /// Width of an output frame.
        var outputChannels: Int
        /// Front left, front right, centre, LFE, side left, side right, back left and back right.
        var output: [Int]

        /// 5.1(side) in, the way FFmpeg's DTS and AC-3 decoders write it, and 7.1 out in FFmpeg's and
        /// FLAC's default order (FL FR FC LFE BL BR SL SR).
        static let sideToSevenOne = Layout(inputChannels: 6, input: [0, 1, 2, 3, 4, 5],
                                           outputChannels: 8, output: [0, 1, 2, 3, 6, 7, 4, 5])

        var isValid: Bool {
            func distinct(_ indices: [Int], count: Int, within width: Int) -> Bool {
                indices.count == count && Set(indices).count == count && indices.allSatisfy { $0 >= 0 && $0 < width }
            }
            return inputChannels <= 8 && outputChannels <= 8
                && distinct(input, count: 6, within: inputChannels)
                && distinct(output, count: 8, within: outputChannels)
        }
    }

    /// The back centre's gain in each back channel: -3 dB, a constant-power split over the pair.
    static let backGain: Float = Float(0.5.squareRoot())

    let layout: Layout
    var sampleRate: Int { core.sampleRate }
    /// Content delay of the decoder's STFT, in samples; taken back out of the timeline.
    var latency: Int { core.latency }
    /// True after `drain` until `reset()`.
    var hasEnded: Bool { core.hasEnded }
    /// Whether its core lines up a late channel: never, see the type's notes.
    var alignsChannels: Bool { core.alignment != nil }

    /// The left-centre-right decode of the surround pair (L R C S, the S always silent).
    private let core: MatrixSurroundDecoder
    /// One call's surround pair, interleaved, for the core.
    private var pair: [Float] = []
    /// The front channels (FL FR FC LFE per frame) waiting for their decoded pair; `frontHead` frames
    /// at the start are already out.
    private var fronts: [Float] = []
    private var frontHead = 0
    private var output: [Float] = []

    /// nil for a layout that does not name all six source channels and all eight output channels, or a
    /// rate `MatrixSurroundDecoder` does not take.
    init?(sampleRate: Int, layout: Layout = .sideToSevenOne) {
        guard layout.isValid,
              let core = MatrixSurroundDecoder(sampleRate: sampleRate, layout: .fourChannel,
                                               surroundDelaySeconds: 0, surroundBand: nil,
                                               alignsChannels: false) else { return nil }
        self.layout = layout
        self.core = core
    }

    /// Drops everything in flight, for a seek or a restart.
    func reset() {
        core.reset()
        fronts.removeAll(keepingCapacity: true)
        frontHead = 0
    }

    /// Hands `frames` frames of interleaved Float32 5.1 in, and every 7.1 frame that is ready out.
    /// `emit` gets interleaved frames `layout.outputChannels` wide (valid only during the call), their
    /// count, and the caller pts of the first (in samples), nil where the caller had none.
    func process(_ samples: UnsafePointer<Float>, frames: Int, pts: Int64?,
                 emit: (UnsafePointer<Float>, Int, Int64?) -> Void) {
        guard frames > 0, !core.hasEnded else { return }
        let width = layout.inputChannels
        let fl = layout.input[0], fr = layout.input[1], fc = layout.input[2], lfe = layout.input[3]
        let sl = layout.input[4], sr = layout.input[5]
        if pair.count < 2 * frames { pair = [Float](repeating: 0, count: 2 * frames) }
        let queued = fronts.count
        fronts.append(contentsOf: repeatElement(0, count: 4 * frames))
        pair.withUnsafeMutableBufferPointer { p in
            fronts.withUnsafeMutableBufferPointer { f in
                for i in 0..<frames {
                    let frame = samples + i * width
                    p[2 * i] = frame[sl]
                    p[2 * i + 1] = frame[sr]
                    let q = queued + 4 * i
                    f[q] = frame[fl]
                    f[q + 1] = frame[fr]
                    f[q + 2] = frame[fc]
                    f[q + 3] = frame[lfe]
                }
            }
        }
        pair.withUnsafeBufferPointer { p in
            core.process(p.baseAddress!, frames: frames, pts: pts) { decoded, count, decodedPTS in
                assemble(decoded, count: count, pts: decodedPTS, emit: emit)
            }
        }
    }

    /// Pushes the held tail out, then takes no input until `reset()`.
    func drain(emit: (UnsafePointer<Float>, Int, Int64?) -> Void) {
        guard !core.hasEnded else { return }
        core.drain { decoded, count, decodedPTS in
            assemble(decoded, count: count, pts: decodedPTS, emit: emit)
        }
        fronts.removeAll(keepingCapacity: true)
        frontHead = 0
    }

    /// The core's `count` decoded frames (L R C S) with the queued fronts that belong to them, as 7.1.
    private func assemble(_ decoded: UnsafePointer<Float>, count: Int, pts: Int64?,
                          emit: (UnsafePointer<Float>, Int, Int64?) -> Void) {
        // The core emits every input frame once, in order, so the queue always holds these.
        let available = (fronts.count / 4) - frontHead
        let n = min(count, available)
        guard n > 0 else { return }
        let width = layout.outputChannels
        if output.count < n * width { output = [Float](repeating: 0, count: n * width) }
        let o = layout.output
        let back = Self.backGain
        output.withUnsafeMutableBufferPointer { out in
            fronts.withUnsafeBufferPointer { f in
                for i in 0..<n {
                    let frame = out.baseAddress! + i * width
                    let q = 4 * (frontHead + i)
                    frame[o[0]] = f[q]
                    frame[o[1]] = f[q + 1]
                    frame[o[2]] = f[q + 2]
                    frame[o[3]] = f[q + 3]
                    let d = decoded + 4 * i
                    frame[o[4]] = d[0]
                    frame[o[5]] = d[1]
                    let centre = d[2] * back
                    frame[o[6]] = centre
                    frame[o[7]] = centre
                }
            }
        }
        frontHead += n
        // Keep the queue from growing: what is out is dropped once it is most of the array.
        if frontHead > 4096, frontHead * 2 > fronts.count / 4 {
            fronts.removeFirst(4 * frontHead)
            frontHead = 0
        }
        output.withUnsafeBufferPointer { emit($0.baseAddress!, n, pts) }
    }
}
