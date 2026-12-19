import Foundation
import AetherLibavutil
import AetherLibswresample

/// AE#923: the shaping a PCM path runs, as one object. `AudioBridge` and `AudioDecoder` both remix
/// in their resampler (`AudioShapingMatrix`) and then dynamics-process in an `AudioShapingGraph`,
/// and the two halves have to agree on who lifts the dialogue: the matrix lifts a source's front
/// centre, the graph's `dialoguenhance` covers a stereo source that has none. When the source's
/// layout changes mid-stream that decision changes with it, so this type is where it is re-made
/// (audit AUD-203, AUD-207).
///
/// A rebuild keeps the loudness measurement (`LoudnessNormalizer`) and pushes the old graph's held
/// tail out through the caller's `emit` before the new graph takes over, so a programme boundary
/// neither restarts the AE#1036 gain at 0 dB nor drops the last milliseconds before it.
///
/// Binaural (`AudioShaping.binaural`) sits between the two halves. The resampler then writes the
/// source's own speaker layout (`resamplerLayout`), the matrix only lifts the centre in it, and
/// `BinauralRenderer` turns it into the stereo the graph and the output carry. It needs the graph,
/// whose float input it feeds: without one the resampler folds to stereo as it always did.
///
/// The six-track fold (`AudioShaping.sixTrackFoldStreams`) and the mono centre of a 1.0 source
/// (`AudioShaping.monoCentreStreams`) are only matrices: `applyMatrix` hands `SixTrackFold`'s or
/// `MonoCentre`'s coefficients to the resampler, and the graph after it is the usual one. A listed front-pair
/// (dual-mono 2.0) source goes through `MonoCentreAligner` instead, like the matrix surround decode below: the
/// resampler writes the source's stereo, the aligner lines up a late left or right channel and sums the two
/// into the centre of the 5.1, from the stream's starting value (`AudioShaping.matrixAlignmentMicroseconds`).
/// Without a graph the matrix centres it unaligned.
///
/// The matrix surround decode (`AudioShaping.matrixSurroundStreams`) sits in the same place the other
/// way round: the resampler writes the source's stereo, `MatrixSurroundDecoder` turns it into the 5.1
/// the graph and the output carry, and its own latency never reaches the timeline. It needs the graph
/// too: without one the resampler maps the stereo onto the front pair of the 5.1. The decoder lines up a
/// late left or right channel itself (`ChannelAlignmentTracker`), from the stream's starting value
/// (`AudioShaping.matrixAlignmentMicroseconds`); a seek's `reset()` keeps what it has found.
///
/// The ES matrix decode (`AudioShaping.esMatrixStreams`) is the same arrangement one size up: the
/// resampler writes the source's own 5.1, `EsMatrixDecoder` turns it into the 7.1 the graph and the output
/// carry (the back centre out of the surround pair), and without a graph the resampler maps the 5.1 onto
/// the 7.1 undecoded.
///
/// Not thread safe: the owner serialises every call under its own lock, as for the graph.
final class AudioShapingStage {

    typealias Emit = ([UnsafeMutableRawPointer?], Int, Int64?) -> Void

    let shaping: AudioShaping
    private let outputFormat: AVSampleFormat
    private var sampleRate: Int32 = 0
    private var outputLayout = AVChannelLayout()
    private(set) var graph: AudioShapingGraph?
    private(set) var renderer: BinauralRenderer?
    /// The layout `renderer` was built for; empty without one.
    private var rendererLayout = AVChannelLayout()
    private var rendered: [Float] = []
    private var mismatchLogged = false
    /// The matrix surround decoder for a listed stereo source going out as 5.1; nil otherwise.
    private(set) var matrixDecoder: MatrixSurroundDecoder?
    /// The ES matrix decoder for a listed 5.1 source going out as 7.1; nil otherwise.
    private(set) var esDecoder: EsMatrixDecoder?
    /// The mono centre's aligner for a listed front-pair source going out as 5.1; nil otherwise (a 1.0
    /// source, or no graph: `MonoCentre`'s matrix centres it then).
    private(set) var monoAligner: MonoCentreAligner?
    /// Whether the log already said a listed ES source is no 5.1, so a format change does not repeat it.
    private var esLayoutRefusalLogged = false

    init(shaping: AudioShaping, outputFormat: AVSampleFormat) {
        self.shaping = shaping.clamped
        self.outputFormat = outputFormat
    }

    deinit {
        av_channel_layout_uninit(&outputLayout)
        av_channel_layout_uninit(&rendererLayout)
    }

    var hasGraph: Bool { graph != nil }

    /// The layout the owner's resampler writes for a source of `source` shaped into `output`: the
    /// source's own speakers when they go binaural or through the ES matrix decode, the stereo the matrix
    /// surround decode and the mono centre's aligner take, otherwise `output`. A source whose channels name no speaker the mixer knows
    /// is folded to 7.1 first. Only a renderer or a decoder built for that source gives anything but
    /// `output`, so an owner may call this whether or not it shapes, and a mixer that refused the bed
    /// means a plain fold. Call it after `configure`, which builds the renderer and the decoders.
    func resamplerLayout(source: UnsafePointer<AVChannelLayout>, output: UnsafePointer<AVChannelLayout>,
                         into layout: inout AVChannelLayout) {
        if let decoder = matrixDecoder, Self.decodesMatrix(shaping: shaping, source: source, output: output),
           Self.matrixLayout(for: output) == decoder.layout {
            av_channel_layout_uninit(&layout)
            av_channel_layout_default(&layout, 2)
            return
        }
        if let decoder = esDecoder, Self.decodesEsMatrix(shaping: shaping, source: source, output: output),
           Self.esLayout(source: source, output: output) == decoder.layout {
            Self.resolve(source, into: &layout)
            return
        }
        if let aligner = monoAligner, aligner.layout == Self.monoAlignerLayout(shaping: shaping, source: source, output: output) {
            av_channel_layout_uninit(&layout)
            av_channel_layout_default(&layout, 2)
            return
        }
        wantedBed(source: source, output: output, into: &layout)
        guard renderer != nil, av_channel_layout_compare(&layout, &rendererLayout) == 0 else {
            av_channel_layout_uninit(&layout)
            av_channel_layout_copy(&layout, output)
            return
        }
    }

    /// The bed binaural asks for before the mixer had its say: `output` unless there is a graph and
    /// the source goes binaural.
    private func wantedBed(source: UnsafePointer<AVChannelLayout>, output: UnsafePointer<AVChannelLayout>,
                           into layout: inout AVChannelLayout) {
        av_channel_layout_uninit(&layout)
        guard graph != nil, Self.rendersBinaural(shaping: shaping, source: source, output: output) else {
            av_channel_layout_copy(&layout, output)
            return
        }
        Self.binauralBed(for: source, into: &layout)
    }

    static func rendersBinaural(shaping: AudioShaping, source: UnsafePointer<AVChannelLayout>,
                                output: UnsafePointer<AVChannelLayout>) -> Bool {
        BinauralRenderer.isAvailable && output.pointee.nb_channels == 2
            && shaping.rendersBinaural(sourceChannels: source.pointee.nb_channels)
    }

    /// The bed a binaural source is rendered from: its own layout when the mixer can place every
    /// channel (an unspecified order read in the default order for its count), else 7.1.
    static func binauralBed(for source: UnsafePointer<AVChannelLayout>, into layout: inout AVChannelLayout) {
        av_channel_layout_uninit(&layout)
        if BinauralRenderer.labels(for: source) != nil {
            if source.pointee.order == AV_CHANNEL_ORDER_UNSPEC {
                av_channel_layout_default(&layout, source.pointee.nb_channels)
            } else {
                av_channel_layout_copy(&layout, source)
            }
        } else {
            av_channel_layout_default(&layout, 8)
        }
    }

    /// Builds, keeps or drops the renderer so it matches the bed `resamplerLayout` now asks for.
    private func syncRenderer(sampleRate rate: Int32, source: UnsafePointer<AVChannelLayout>,
                              output: UnsafePointer<AVChannelLayout>) {
        var bed = AVChannelLayout()
        defer { av_channel_layout_uninit(&bed) }
        wantedBed(source: source, output: output, into: &bed)
        guard av_channel_layout_compare(&bed, output) != 0 else {
            renderer = nil
            av_channel_layout_uninit(&rendererLayout)
            return
        }
        if let current = renderer, current.sampleRate == rate,
           av_channel_layout_compare(&rendererLayout, &bed) == 0 { return }
        let next = BinauralRenderer.labels(for: &bed).flatMap { BinauralRenderer(labels: $0, sampleRate: rate) }
        renderer = next
        av_channel_layout_uninit(&rendererLayout)
        if next != nil { av_channel_layout_copy(&rendererLayout, &bed) }
        EngineLog.emit("[AudioShaping] binaural: " + (next.map { "\($0.inputChannels)ch bed -> 2ch at \(rate) Hz" }
                       ?? "the spatial mixer refused the bed, folding to stereo instead"), category: .session)
    }

    /// Whether a source goes through the matrix surround decode into this output: listed and stereo
    /// (`AudioShaping.decodesMatrix`), into the 5.1 the owner sized for it.
    static func decodesMatrix(shaping: AudioShaping, source: UnsafePointer<AVChannelLayout>,
                              output: UnsafePointer<AVChannelLayout>) -> Bool {
        shaping.decodesMatrix(forSourceChannels: source.pointee.nb_channels)
            && output.pointee.nb_channels == AudioShaping.matrixDecodedChannels
    }

    /// Where the decoder's channels sit in `output`: its front left, right and centre, LFE, and the
    /// side pair or else the back pair. nil when the layout lacks one of them.
    static func matrixLayout(for output: UnsafePointer<AVChannelLayout>) -> MatrixSurroundDecoder.Layout? {
        var resolved = AVChannelLayout()
        defer { av_channel_layout_uninit(&resolved) }
        if output.pointee.order == AV_CHANNEL_ORDER_UNSPEC {
            av_channel_layout_default(&resolved, output.pointee.nb_channels)
        } else {
            av_channel_layout_copy(&resolved, output)
        }
        func index(_ channel: AVChannel) -> Int? {
            let i = av_channel_layout_index_from_channel(&resolved, channel)
            return i >= 0 ? Int(i) : nil
        }
        guard let l = index(AV_CHAN_FRONT_LEFT), let r = index(AV_CHAN_FRONT_RIGHT),
              let c = index(AV_CHAN_FRONT_CENTER) else { return nil }
        let pair: (Int, Int)
        if let sl = index(AV_CHAN_SIDE_LEFT), let sr = index(AV_CHAN_SIDE_RIGHT) {
            pair = (sl, sr)
        } else if let bl = index(AV_CHAN_BACK_LEFT), let br = index(AV_CHAN_BACK_RIGHT) {
            pair = (bl, br)
        } else {
            return nil
        }
        let layout = MatrixSurroundDecoder.Layout(channels: Int(resolved.nb_channels), left: l, right: r, centre: c,
                                                  lfe: index(AV_CHAN_LOW_FREQUENCY),
                                                  surroundLeft: pair.0, surroundRight: pair.1)
        return layout.isValid ? layout : nil
    }

    /// Builds, keeps or drops the matrix decoder so it matches the source and output now configured.
    /// A decoder a format change drained takes input again from here.
    private func syncMatrixDecoder(sampleRate rate: Int32, source: UnsafePointer<AVChannelLayout>,
                                   output: UnsafePointer<AVChannelLayout>) {
        guard graph != nil, Self.decodesMatrix(shaping: shaping, source: source, output: output),
              let layout = Self.matrixLayout(for: output) else {
            if matrixDecoder != nil {
                matrixDecoder = nil
                EngineLog.emit("[AudioShaping] matrix surround decode off for this source", category: .session)
            }
            return
        }
        if let current = matrixDecoder, current.sampleRate == Int(rate), current.layout == layout {
            if current.hasEnded { current.reset() }
            return
        }
        matrixDecoder = MatrixSurroundDecoder(sampleRate: Int(rate), layout: layout,
                                              alignmentStartMicroseconds: shaping.matrixAlignmentStartMicroseconds)
        EngineLog.emit("[AudioShaping] matrix surround decode: 2ch Lt/Rt -> L/C/R + surround as "
                       + "\(layout.channels)ch at \(rate) Hz"
                       + (matrixDecoder.map { ", \($0.latency) samples of STFT latency taken back out, "
                          + "a late left or right channel lined up" }
                          ?? ", the decoder refused the rate; the stereo plays on the front pair"),
                       category: .session)
    }

    /// The decoder's held samples into `graph`, for a drain: what is in its overlap-add belongs to
    /// the format it was built for. The ES matrix decoder's and the mono centre's aligner's too.
    private func drainMatrixDecoder(into graph: AudioShapingGraph, emit: Emit) {
        matrixDecoder?.drain { out, count, pts in
            graph.process(out, frames: count, pts: pts, emit: emit)
        }
        esDecoder?.drain { out, count, pts in
            graph.process(out, frames: count, pts: pts, emit: emit)
        }
        monoAligner?.drain { out, count, pts in
            graph.process(out, frames: count, pts: pts, emit: emit)
        }
    }

    /// `layout` as a resampler reads it: an unspecified order in the default order for its count.
    static func resolve(_ layout: UnsafePointer<AVChannelLayout>, into out: inout AVChannelLayout) {
        av_channel_layout_uninit(&out)
        if layout.pointee.order == AV_CHANNEL_ORDER_UNSPEC {
            av_channel_layout_default(&out, layout.pointee.nb_channels)
        } else {
            av_channel_layout_copy(&out, layout)
        }
    }

    /// Whether a source goes through the ES matrix decode into this output: listed and six channels
    /// (`AudioShaping.decodesEsMatrix`), into the 7.1 the owner sized for it.
    static func decodesEsMatrix(shaping: AudioShaping, source: UnsafePointer<AVChannelLayout>,
                                output: UnsafePointer<AVChannelLayout>) -> Bool {
        shaping.decodesEsMatrix(forSourceChannels: source.pointee.nb_channels)
            && output.pointee.nb_channels == AudioShaping.esMatrixDecodedChannels
    }

    /// Where the ES decoder's channels sit: in `source`, its front left, right and centre, the LFE and its
    /// side pair or else its back pair; in `output`, the front three, the LFE, the side pair and the back
    /// pair. nil when either lacks one of them (a 6.0 has no LFE, so it is no ES source).
    static func esLayout(source: UnsafePointer<AVChannelLayout>,
                         output: UnsafePointer<AVChannelLayout>) -> EsMatrixDecoder.Layout? {
        var input = AVChannelLayout(), out = AVChannelLayout()
        defer { av_channel_layout_uninit(&input); av_channel_layout_uninit(&out) }
        resolve(source, into: &input)
        resolve(output, into: &out)
        func indices(_ layout: inout AVChannelLayout, _ channels: [AVChannel]) -> [Int]? {
            var found: [Int] = []
            for channel in channels {
                let i = av_channel_layout_index_from_channel(&layout, channel)
                guard i >= 0 else { return nil }
                found.append(Int(i))
            }
            return found
        }
        let front = [AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_CENTER, AV_CHAN_LOW_FREQUENCY]
        let sidePair = indices(&input, front + [AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT])
        let backPair = sidePair == nil ? indices(&input, front + [AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT]) : nil
        guard let sourceChannels = sidePair ?? backPair,
              let outputChannels = indices(&out, front + [AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT,
                                                          AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT]) else { return nil }
        let layout = EsMatrixDecoder.Layout(inputChannels: Int(input.nb_channels), input: sourceChannels,
                                            outputChannels: Int(out.nb_channels), output: outputChannels)
        return layout.isValid ? layout : nil
    }

    /// Builds, keeps or drops the ES matrix decoder so it matches the source and output now configured.
    /// A decoder a format change drained takes input again from here.
    private func syncEsDecoder(sampleRate rate: Int32, source: UnsafePointer<AVChannelLayout>,
                               output: UnsafePointer<AVChannelLayout>) {
        guard graph != nil, Self.decodesEsMatrix(shaping: shaping, source: source, output: output) else {
            if esDecoder != nil {
                esDecoder = nil
                EngineLog.emit("[AudioShaping] ES matrix decode off for this source", category: .session)
            }
            return
        }
        guard let layout = Self.esLayout(source: source, output: output) else {
            esDecoder = nil
            if !esLayoutRefusalLogged {
                esLayoutRefusalLogged = true
                EngineLog.emit("[AudioShaping] ES matrix decode listed, but the source is not a 5.1 "
                               + "(\(source.pointee.nb_channels)ch \(AudioShapingMatrix.channels(of: source))); "
                               + "it goes out as \(output.pointee.nb_channels)ch undecoded", category: .session)
            }
            return
        }
        if let current = esDecoder, current.sampleRate == Int(rate), current.layout == layout {
            if current.hasEnded { current.reset() }
            return
        }
        esDecoder = EsMatrixDecoder(sampleRate: Int(rate), layout: layout)
        EngineLog.emit("[AudioShaping] ES matrix decode: 5.1 -> 7.1, the back centre out of the surround pair "
                       + "at \(rate) Hz"
                       + (esDecoder.map { ", \($0.latency) samples of STFT latency taken back out" }
                          ?? ", the decoder refused the rate; the 5.1 goes out as 7.1 undecoded"),
                       category: .session)
    }

    /// Where the mono centre's aligner puts the centre for a source going into `output`: the source listed
    /// (`AudioShaping.centresMono`), the front pair, into the 5.1 the owner sized for it with a front centre.
    /// nil otherwise, a 1.0 source included: `MonoCentre`'s matrix centres that.
    static func monoAlignerLayout(shaping: AudioShaping, source: UnsafePointer<AVChannelLayout>,
                                  output: UnsafePointer<AVChannelLayout>) -> MonoCentreAligner.Layout? {
        guard shaping.centresMono(forSourceChannels: source.pointee.nb_channels), source.pointee.nb_channels == 2,
              output.pointee.nb_channels == AudioShaping.monoCentredChannels else { return nil }
        var input = AVChannelLayout(), out = AVChannelLayout()
        defer { av_channel_layout_uninit(&input); av_channel_layout_uninit(&out) }
        resolve(source, into: &input)
        resolve(output, into: &out)
        return MonoCentreAligner.layout(source: AudioShapingMatrix.channels(of: &input),
                                        output: AudioShapingMatrix.channels(of: &out))
    }

    /// Builds, keeps or drops the mono centre's aligner so it matches the source and output now configured.
    /// An aligner a format change drained takes input again from here.
    private func syncMonoAligner(sampleRate rate: Int32, source: UnsafePointer<AVChannelLayout>,
                                 output: UnsafePointer<AVChannelLayout>) {
        guard graph != nil, let layout = Self.monoAlignerLayout(shaping: shaping, source: source, output: output) else {
            if monoAligner != nil {
                monoAligner = nil
                EngineLog.emit("[AudioShaping] mono centre alignment off for this source", category: .session)
            }
            return
        }
        if let current = monoAligner, current.sampleRate == Int(rate), current.layout == layout {
            if current.hasEnded { current.reset() }
            return
        }
        monoAligner = MonoCentreAligner(sampleRate: Int(rate), layout: layout,
                                        alignmentStartMicroseconds: shaping.matrixAlignmentStartMicroseconds)
        EngineLog.emit("[AudioShaping] mono centre: 2ch to the centre speaker, \(layout.channels)ch out at \(rate) Hz"
                       + (monoAligner.map { ", \($0.latency) samples of STFT latency taken back out, "
                          + "a late left or right channel lined up" }
                          ?? ", the aligner refused the rate; the matrix centres it unaligned"),
                       category: .session)
    }

    /// The loudness target's gain in force, in dB; nil without a target or a graph.
    var loudnessGainDB: Double? { graph?.loudnessGainDB }

    /// Hands the shaping matrix to an allocated, not yet initialized resampler. A source the mono centre's
    /// aligner takes gets no `MonoCentre` matrix: the resampler writes its stereo for the aligner.
    @discardableResult
    func applyMatrix(to swr: OpaquePointer, input: UnsafePointer<AVChannelLayout>,
                     output: UnsafePointer<AVChannelLayout>) -> Bool {
        let aligned = monoAligner != nil && output.pointee.nb_channels == 2 && input.pointee.nb_channels == 2
        return AudioShapingMatrix.apply(to: swr, input: input, output: output,
                                        dialogueGain: shaping.dialogueGain, lfeMixLevel: shaping.lfeMixLevel,
                                        foldsSixTrack: shaping.foldsSixTrack(forSourceChannels: input.pointee.nb_channels),
                                        centresMono: !aligned && shaping.centresMono(forSourceChannels: input.pointee.nb_channels))
    }

    /// Whether `configure` with these parameters would replace the graph: the rate, the output
    /// layout or the dialogue route changed, or the graph already ended.
    func rebuildNeeded(sampleRate newRate: Int32, outputLayout newLayout: UnsafePointer<AVChannelLayout>,
                       sourceLayout: UnsafePointer<AVChannelLayout>) -> Bool {
        guard let old = graph else { return false }
        if old.ended || newRate != sampleRate || av_channel_layout_compare(&outputLayout, newLayout) != 0 { return true }
        let route = AudioShapingGraph.usesStereoDialogueEnhance(
            shaping: shaping, outputChannels: newLayout.pointee.nb_channels,
            sourceHasCentre: AudioShapingMatrix.hasCentre(sourceLayout))
        return route != old.enhancesDialogue
    }

    /// For an owner whose output format changes with the rebuild: pushes the graph's held tail out
    /// now, while the owner still describes the old format, when `configure` is about to replace it.
    func drainIfRebuilding(sampleRate newRate: Int32, outputLayout newLayout: UnsafePointer<AVChannelLayout>,
                           sourceLayout: UnsafePointer<AVChannelLayout>, emit: Emit) {
        guard rebuildNeeded(sampleRate: newRate, outputLayout: newLayout, sourceLayout: sourceLayout) else { return }
        if let graph { drainMatrixDecoder(into: graph, emit: emit) }
        graph?.drain(emit: emit)
    }

    /// Brings the graph in line with the stream now feeding it: builds it on the first call, and
    /// later rebuilds only when `rebuildNeeded`. Returns whether a graph is in place afterwards.
    ///
    /// The new graph is built before the old one is touched, so a failed build leaves a graph that
    /// that still matches the output serving (a stale dialogue route beats an unshaped session). The old graph's
    /// tail goes out through `emit` unless it was drained already. The loudness measurement moves
    /// to the new graph.
    @discardableResult
    func configure(sampleRate newRate: Int32, outputLayout newLayout: UnsafePointer<AVChannelLayout>,
                   sourceLayout: UnsafePointer<AVChannelLayout>, emit: Emit?) -> Bool {
        defer {
            syncRenderer(sampleRate: sampleRate, source: sourceLayout, output: &outputLayout)
            syncMatrixDecoder(sampleRate: sampleRate, source: sourceLayout, output: &outputLayout)
            syncEsDecoder(sampleRate: sampleRate, source: sourceLayout, output: &outputLayout)
            syncMonoAligner(sampleRate: sampleRate, source: sourceLayout, output: &outputLayout)
        }
        if let old = graph {
            guard rebuildNeeded(sampleRate: newRate, outputLayout: newLayout, sourceLayout: sourceLayout) else { return true }
            old.normalizer?.rebind(sampleRate: newRate, layout: newLayout)
            guard let next = AudioShapingGraph(shaping: shaping, sampleRate: newRate, layout: newLayout,
                                               sourceHasCentre: AudioShapingMatrix.hasCentre(sourceLayout),
                                               outputFormat: outputFormat, normalizer: old.normalizer) else {
                let keeps = !old.ended && newRate == sampleRate && av_channel_layout_compare(&outputLayout, newLayout) == 0
                if !keeps { graph = nil }
                EngineLog.emit("[AudioShaping] filter graph could not follow a source layout change; "
                               + (keeps ? "the previous graph keeps serving" : "audio passes unshaped"),
                               category: .session)
                return graph != nil
            }
            if let emit {
                drainMatrixDecoder(into: old, emit: emit)
                old.drain(emit: emit)
            }
            graph = next
        } else {
            graph = AudioShapingGraph(shaping: shaping, sampleRate: newRate, layout: newLayout,
                                      sourceHasCentre: AudioShapingMatrix.hasCentre(sourceLayout),
                                      outputFormat: outputFormat)
        }
        sampleRate = newRate
        av_channel_layout_uninit(&outputLayout)
        av_channel_layout_copy(&outputLayout, newLayout)
        return graph != nil
    }

    /// `channels` is the width of `samples`: the bed `resamplerLayout` asked for, or the output's.
    func process(_ samples: UnsafePointer<Float>, frames: Int, channels: Int, pts: Int64?, emit: Emit) {
        guard let graph else { return }
        if let decoder = matrixDecoder, channels == 2, Int(outputLayout.nb_channels) == decoder.layout.channels {
            decoder.process(samples, frames: frames, pts: pts) { out, count, decodedPTS in
                graph.process(out, frames: count, pts: decodedPTS, emit: emit)
            }
            return
        }
        if let decoder = esDecoder, channels == decoder.layout.inputChannels,
           Int(outputLayout.nb_channels) == decoder.layout.outputChannels {
            decoder.process(samples, frames: frames, pts: pts) { out, count, decodedPTS in
                graph.process(out, frames: count, pts: decodedPTS, emit: emit)
            }
            return
        }
        if let aligner = monoAligner, channels == 2, Int(outputLayout.nb_channels) == aligner.layout.channels {
            aligner.process(samples, frames: frames, pts: pts) { out, count, alignedPTS in
                graph.process(out, frames: count, pts: alignedPTS, emit: emit)
            }
            return
        }
        guard let renderer, channels == renderer.inputChannels, channels != Int(outputLayout.nb_channels) else {
            if channels != Int(outputLayout.nb_channels) {
                if !mismatchLogged {
                    mismatchLogged = true
                    EngineLog.emit("[AudioShaping] \(channels)ch input with no renderer for it; dropped",
                                   category: .session)
                }
                return
            }
            graph.process(samples, frames: frames, pts: pts, emit: emit)
            return
        }
        if rendered.count < frames * 2 { rendered = [Float](repeating: 0, count: frames * 2) }
        rendered.withUnsafeMutableBufferPointer { out in
            renderer.render(.interleaved(samples), frames: frames, into: out.baseAddress!)
            graph.process(UnsafePointer(out.baseAddress!), frames: frames, pts: pts, emit: emit)
        }
    }

    func drain(emit: Emit) {
        if let graph { drainMatrixDecoder(into: graph, emit: emit) }
        graph?.drain(emit: emit)
    }

    func reset() {
        graph?.reset()
        renderer?.reset()
        matrixDecoder?.reset()
        esDecoder?.reset()
        monoAligner?.reset()
    }
}
