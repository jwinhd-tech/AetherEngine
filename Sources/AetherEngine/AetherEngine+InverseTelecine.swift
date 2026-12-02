import Foundation
import AetherLibavcodec

/// #853: the load's side of inverse telecine. The decision is made before the display criteria are
/// written, because it changes the rate they ask for (23.976 instead of 29.97), and it is kept for the
/// whole session: every session-preserving rebuild reuses it, so the panel's refresh rate never moves
/// mid-session and the sample is never paid twice.
extension AetherEngine {

    /// The display and picture-stage rate of a load: 4/5 of the stream's rate under inverse telecine.
    nonisolated static func presentationFrameRate(source: Double?, inverseTelecine: Bool) -> Double? {
        guard inverseTelecine else { return source }
        return source.map { $0 * 0.8 }
    }

    /// The same, with the rate the session's frames really come at when a sample decided and the
    /// container declared the field rate (`sessionContentFrameRate`): matched fields play at it, inverse
    /// telecine at 4/5 of it.
    nonisolated static func presentationFrameRate(source: Double?, inverseTelecine: Bool,
                                                  contentRate: Double?) -> Double? {
        presentationFrameRate(source: contentRate ?? source, inverseTelecine: inverseTelecine)
    }

    /// The content rate a decided session keeps, as an exact rational for the filter graph; nil when the
    /// container's own rate is already the frames' rate.
    nonisolated static func sessionContentRate(declared: Double?) -> Double? {
        guard let declared else { return nil }
        let content = TelecineCadenceProbe.contentFrameRate(declared)
        return content == declared ? nil : content
    }

    /// Why the graph could not run inverse telecine for this stream, or nil when it can. Checked before
    /// the decision, because the decision also picks the display rate: a 23.976 Hz panel fed by a graph
    /// that fell back to 29.97 drops one frame in five.
    nonisolated static func inverseTelecineUnbuildable(rate: DeinterlaceConfig.SourceFrameRate) -> String? {
        if !DeinterlaceFilter.inverseTelecineFiltersLinked { return "no fieldmatch / decimate in the linked FFmpeg build" }
        if !rate.isKnown { return "the stream states no frame rate" }
        return nil
    }

    /// Whether this load runs inverse telecine. A rebuild takes its session's decision
    /// (`LoadOptions.inverseTelecineCarryover`); a fresh load reads `LoadOptions.inverseTelecine`
    /// through `TelecineCadenceProbe.gate` and, for `.auto`, samples the source. The sample moves the
    /// probe demuxer and rewinds it to the head, as the #232 probe does.
    func decideInverseTelecine(
        options: LoadOptions,
        probe: Demuxer,
        probeOpened: Bool,
        codecID: AVCodecID,
        fieldOrder: AVFieldOrder,
        frameRate: Double?,
        codedHeight: Int32,
        startPosition: Double?,
        generation gen: UInt64
    ) async throws -> Bool {
        lastInverseTelecineVerdict = nil
        if let carried = options.inverseTelecineCarryover {
            // Said only when it runs: every reload of every session carries a decision, mostly "off".
            if carried {
                EngineLog.emit("[Deinterlace] inverse telecine on: the decision of the session this reload rebuilds (#853)",
                               category: .swPlayback)
            } else if sessionMatchesFields {
                EngineLog.emit("[Deinterlace] fields matched at the stream's rate: the decision of the session "
                               + "this reload rebuilds", category: .swPlayback)
            }
            return carried
        }
        // A fresh decision: the previous session's matched fields and content rate do not carry over.
        sessionMatchesFields = false
        sessionContentFrameRate = nil
        guard probeOpened, probe.videoStreamIndex >= 0 else { return false }
        // An audio-only load shows no picture, so the sample would only delay the first sound.
        guard !options.audioOnly else { return false }
        var gate = TelecineCadenceProbe.gate(
            mode: options.inverseTelecine, isLive: options.isLive, isSeekable: probe.isSourceSeekable,
            codecID: codecID, fieldOrder: fieldOrder, frameRate: frameRate, codedHeight: codedHeight)
        // AE#1070 sends interlaced H.264 native while a wireless AirPlay receiver shows the video, after
        // this decision has picked the display rate: such a load is not sampled.
        if gate == .sample, codecID == AV_CODEC_ID_H264, Self.isWirelessAirPlayRoute() {
            gate = .skip("H.264 on a wireless AirPlay route can play native")
        }
        switch gate {
        case .skip(let reason):
            // Said only for a source that could have been a candidate, so a progressive load stays quiet.
            if fieldOrder != AV_FIELD_PROGRESSIVE, fieldOrder != AV_FIELD_UNKNOWN {
                EngineLog.emit("[Deinterlace] inverse telecine off: \(reason) (#853)", category: .swPlayback)
            }
            return false
        case .force:
            let rate = probe.stream(at: probe.videoStreamIndex).map { DeinterlaceConfig.SourceFrameRate(stream: $0) }
                ?? DeinterlaceConfig.SourceFrameRate()
            if let missing = Self.inverseTelecineUnbuildable(rate: rate) {
                EngineLog.emit("[Deinterlace] inverse telecine off: \(missing) (#853)", category: .swPlayback)
                return false
            }
            EngineLog.emit("[Deinterlace] inverse telecine on: LoadOptions.inverseTelecine is .force (#853)",
                           category: .swPlayback)
            sessionContentFrameRate = Self.sessionContentRate(declared: frameRate)
            return true
        case .sample:
            break
        }

        let videoIndex = probe.videoStreamIndex
        let rate = probe.stream(at: videoIndex).map { DeinterlaceConfig.SourceFrameRate(stream: $0) }
            ?? DeinterlaceConfig.SourceFrameRate()
        if let missing = Self.inverseTelecineUnbuildable(rate: rate) {
            EngineLog.emit("[Deinterlace] inverse telecine off: \(missing) (#853)", category: .swPlayback)
            return false
        }
        let started = DispatchTime.now()
        let verdict = await BlockingWork.detached(priority: .userInitiated) { [probe] in
            let verdict = TelecineCadenceProbe.run(
                demuxer: probe, streamIndex: videoIndex, startSeconds: startPosition, frameRate: rate)
            // The sample consumed packets and the session reuses this demuxer. A rewind that stalls
            // leaves the deinterlacer: the sample says nothing the session can act on.
            guard probe.seekBounded(to: 0, timeout: Self.probeRewindSeekTimeout) else {
                return TelecineCadenceProbe.Verdict.inconclusive(reason: "source did not rewind", verdict.report)
            }
            return verdict
        }.value
        let totalMs = Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000)
        if loadGeneration != gen {
            probe.markClosed()
            BlockingWork.detached { [probe] in probe.close() }
            try checkLoadCurrent(gen)
        }
        lastInverseTelecineVerdict = verdict
        // Inverse telecine needs 29.97 / 30 fps frames to drop one in five of; elsewhere a film verdict is
        // left to the deinterlacer, as before.
        let film = verdict.isFilm && frameRate.map { TelecineCadenceProbe.isNTSCRate(
            TelecineCadenceProbe.contentFrameRate($0)) } == true
        sessionMatchesFields = verdict.isProgressive
        if film || sessionMatchesFields { sessionContentFrameRate = Self.sessionContentRate(declared: frameRate) }
        let decision = film ? "inverse telecine on"
            : sessionMatchesFields ? "inverse telecine off, fields matched at the stream's rate"
            : "inverse telecine off"
        EngineLog.emit(
            "[Deinterlace] \(decision): \(verdict.label), "
            + "\(verdict.report.summary), \(totalMs) ms with the rewind (#853)",
            category: .swPlayback)
        return film
    }
}
