import Testing
import Foundation
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// #853: the load-time inverse telecine probe. Which sources are sampled at all, what the sampler
/// reads off exact frames, and the whole probe (decode, `fieldmatch` + `idet`, decision, budgets) on
/// small MPEG-2 clips: film decides film, interlaced video never does, progressive pictures and spent
/// budgets keep today's deinterlacer.
@Suite("Telecine cadence probe", .timeLimit(.minutes(3)))
struct TelecineCadenceProbeTests {

    // MARK: - Which sources are sampled

    private func gate(_ mode: InverseTelecineMode = .auto, live: Bool = false, seekable: Bool = true,
                      codec: AVCodecID = AV_CODEC_ID_MPEG2VIDEO, order: AVFieldOrder = AV_FIELD_TT,
                      rate: Double? = 30000.0 / 1001.0, height: Int32 = 480) -> TelecineCadenceProbe.Gate {
        TelecineCadenceProbe.gate(mode: mode, isLive: live, isSeekable: seekable, codecID: codec,
                                  fieldOrder: order, frameRate: rate, codedHeight: height)
    }

    @Test("an NTSC DVD frame stream is sampled; everything outside the first scope is not")
    func gateScope() {
        #expect(gate() == .sample)
        #expect(gate(rate: 30) == .sample, "30 fps carries 3:2 film too")
        #expect(gate(order: AV_FIELD_UNKNOWN) == .sample, "the decoded frames decide then")
        #expect(gate(.off) == .skip("LoadOptions.inverseTelecine is .off"))
        guard case .skip = gate(live: true) else { Issue.record("live is excluded"); return }
        guard case .skip = gate(seekable: false) else { Issue.record("a sample needs a rewind"); return }
        guard case .skip = gate(order: AV_FIELD_PROGRESSIVE) else { Issue.record("declared progressive"); return }
    }

    @Test("whole frames in interlaced flags are sampled too: PAL and film rates, HD, H.264 and VC-1")
    func gateReadsWholeFramesInInterlacedFlags() {
        #expect(gate(rate: 25) == .sample, "1080i25 carriage of film, PAL 2:2")
        #expect(gate(rate: 24000.0 / 1001.0, height: 1080) == .sample, "a PsF Blu-ray")
        #expect(gate(rate: 24) == .sample)
        #expect(gate(height: 1080) == .sample, "HD as well as SD")
        #expect(gate(codec: AV_CODEC_ID_VC1, height: 1080) == .sample)
        #expect(gate(codec: AV_CODEC_ID_H264, order: AV_FIELD_TT, height: 1080) == .sample,
                "H.264 declared interlaced routes to the software path")
        guard case .skip = gate(codec: AV_CODEC_ID_H264, order: AV_FIELD_UNKNOWN) else {
            Issue.record("H.264 without a declared interlaced order can route native"); return
        }
        guard case .skip = gate(codec: AV_CODEC_ID_HEVC) else { Issue.record("HEVC routes native"); return }
        guard case .skip = gate(rate: 12) else { Issue.record("not a film or video rate"); return }
    }

    @Test("a declared field rate is read as the frames' rate")
    func gateHalvesADeclaredFieldRate() {
        #expect(TelecineCadenceProbe.contentFrameRate(60000.0 / 1001.0) == 30000.0 / 1001.0)
        #expect(TelecineCadenceProbe.contentFrameRate(50) == 25)
        #expect(TelecineCadenceProbe.contentFrameRate(25) == 25)
        #expect(gate(rate: 19001.0 / 317.0) == .sample, "Matroska's 59.94 default duration")
        #expect(gate(rate: 50, height: 1080) == .sample)
        #expect(gate(.force, rate: 60000.0 / 1001.0) == .force)
        #expect(AetherEngine.sessionContentRate(declared: 50) == 25)
        #expect(AetherEngine.sessionContentRate(declared: 25) == nil, "the declared rate is the frames' own")
        let film = AetherEngine.presentationFrameRate(source: 60000.0 / 1001.0, inverseTelecine: true,
                                                      contentRate: 30000.0 / 1001.0)
        #expect(FrameRateSnap.snap(film ?? 0) == 23.976)
        #expect(AetherEngine.presentationFrameRate(source: 50, inverseTelecine: false, contentRate: 25) == 25)
    }

    @Test("force skips the sample, but never on a codec that can route native or a non-NTSC rate")
    func gateForce() {
        #expect(gate(.force) == .force)
        #expect(gate(.force, live: true, seekable: false, codec: AV_CODEC_ID_VC1, height: 1080) == .force)
        guard case .skip = gate(.force, codec: AV_CODEC_ID_H264) else { Issue.record("H.264"); return }
        guard case .skip = gate(.force, rate: 25) else { Issue.record("25 fps"); return }
    }

    @Test("the display asks for 4/5 of the source rate under inverse telecine")
    func presentationRate() {
        let rate = AetherEngine.presentationFrameRate(source: 30000.0 / 1001.0, inverseTelecine: true)
        #expect(FrameRateSnap.snap(rate ?? 0) == 23.976)
        #expect(AetherEngine.presentationFrameRate(source: 29.97, inverseTelecine: false) == 29.97)
        #expect(FrameRateSnap.snap(AetherEngine.presentationFrameRate(source: 30, inverseTelecine: true) ?? 0) == 24)
    }

    // MARK: - The sampler on exact frames

    private func sample(_ frames: [UnsafeMutablePointer<AVFrame>]) -> TelecineCadenceAnalyzer {
        let sampler = TelecineCadenceSampler(timeBase: TelecineFrameSynthesizer.timeBase,
                                             frameRate: TelecineFrameSynthesizer.frameRate)
        var analyzer = TelecineCadenceAnalyzer()
        for frame in frames {
            var f: UnsafeMutablePointer<AVFrame>? = frame
            for s in sampler.push(frame) ?? [] { analyzer.append(s) }
            av_frame_free(&f)
        }
        for s in sampler.finish() { analyzer.append(s) }
        return analyzer
    }

    @Test("matched 3:2 film samples progressive with the repeated frame at one phase")
    func samplerReadsFilm() {
        let analyzer = sample((0..<150).map { TelecineFrameSynthesizer.telecinedFrame($0) })
        #expect(analyzer.samples.count == 150)
        let e = analyzer.evidence(from: 0)
        #expect(e.progressiveShare > 0.95, "\(e)")
        #expect(e.cadenceShare > 0.9, "\(e)")
        #expect(analyzer.finalDecision().0 == .film)
    }

    // MARK: - The progressive decision (branch exact-heights)

    private func analyzer(_ samples: [TelecineCadenceAnalyzer.Sample]) -> TelecineCadenceAnalyzer {
        var a = TelecineCadenceAnalyzer()
        for s in samples { a.append(s) }
        return a
    }

    @Test("whole frames that move and never repeat decide progressive")
    func wholeFramesDecideProgressive() {
        let samples = (0..<120).map { i in
            TelecineCadenceAnalyzer.Sample(fieldClass: .progressive, difference: i == 0 ? nil : 12 + Double(i % 7))
        }
        let a = analyzer(samples)
        #expect(a.adaptiveDecision()?.0 == .progressive)
        #expect(a.finalDecision().0 == .progressive)
    }

    @Test("interlaced video whose still stretches read progressive never decides progressive")
    func stillStretchesOfVideoAreNotWholeFrames() {
        // Mostly still (progressive, below the moving floor), and combed wherever it moves.
        let samples = (0..<200).map { i in
            i % 10 < 8 ? TelecineCadenceAnalyzer.Sample(fieldClass: .progressive, difference: 0.5)
                : TelecineCadenceAnalyzer.Sample(fieldClass: .interlaced, difference: 20)
        }
        let a = analyzer(samples)
        #expect(a.adaptiveDecision()?.0 != .progressive)
        #expect(a.finalDecision().0 != .progressive)
    }

    @Test("progressive pictures with too little motion keep the deinterlacer")
    func stillProgressiveIsUndecided() {
        let samples = (0..<120).map { _ in TelecineCadenceAnalyzer.Sample(fieldClass: .progressive, difference: 2) }
        guard case .undecided = analyzer(samples).finalDecision().0 else {
            Issue.record("a still sample cannot tell whole frames from still video"); return
        }
    }

    @Test("matched 3:2 film is still film, not progressive")
    func filmIsNotProgressive() {
        let samples = (0..<150).map { i in
            TelecineCadenceAnalyzer.Sample(fieldClass: .progressive, difference: i == 0 ? nil : (i % 5 == 2 ? 0.2 : 15))
        }
        let a = analyzer(samples)
        #expect(a.adaptiveDecision()?.0 == .film)
        #expect(a.finalDecision().0 == .film)
    }

    @Test("interlaced video samples combed with no cadence")
    func samplerReadsVideo() {
        let analyzer = sample((0..<150).map { TelecineFrameSynthesizer.interlacedVideoFrame($0) })
        let e = analyzer.evidence(from: 0)
        #expect(e.progressiveShare < 0.1, "\(e)")
        #expect(e.cadenceHits == 0, "\(e)")
        #expect(analyzer.finalDecision().0 == .video)
    }

    // MARK: - The whole probe on MPEG-2 clips

    private func open(_ data: Data) throws -> Demuxer {
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: data), formatHint: "matroska")
        return demuxer
    }

    private func probe(_ data: Data, startSeconds: Double? = nil,
                       packetBudget: Int = TelecineCadenceProbe.packetBudget) throws -> TelecineCadenceProbe.Verdict {
        let demuxer = try open(data)
        defer { demuxer.close() }
        let index = demuxer.videoStreamIndex
        let stream = try #require(demuxer.stream(at: index))
        return TelecineCadenceProbe.run(
            demuxer: demuxer, streamIndex: index, startSeconds: startSeconds,
            frameRate: DeinterlaceConfig.SourceFrameRate(stream: stream), packetBudget: packetBudget)
    }

    @Test("the clips are what the probe's gate expects of an NTSC DVD")
    func fixturesLookLikeADVD() throws {
        let demuxer = try open(TelecineCadenceFixtures.telecinedFilm)
        defer { demuxer.close() }
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        let par = try #require(stream.pointee.codecpar)
        #expect(par.pointee.codec_id == AV_CODEC_ID_MPEG2VIDEO)
        #expect(par.pointee.field_order != AV_FIELD_PROGRESSIVE)
        #expect(DeinterlaceConfig.SourceFrameRate(stream: stream) == .init(num: 30000, den: 1001))
    }

    @Test("hard-telecined film decides film")
    func telecinedClipIsFilm() throws {
        let verdict = try probe(TelecineCadenceFixtures.telecinedFilm)
        #expect(verdict.isFilm, "\(verdict)")
        #expect(verdict.report.decided >= TelecineCadenceAnalyzer.decidedWindow)
    }

    @Test("interlaced video never decides film")
    func interlacedClipIsVideo() throws {
        let verdict = try probe(TelecineCadenceFixtures.interlacedVideo)
        #expect(!verdict.isFilm, "\(verdict)")
        guard case .video = verdict else { Issue.record("expected .video, got \(verdict)"); return }
    }

    @Test("progressive pictures are not hard telecine, whatever the container says")
    func progressiveClipIsNotInterlaced() throws {
        let verdict = try probe(TelecineCadenceFixtures.progressive)
        #expect(verdict == .inconclusive(reason: "the frames are not interlaced", verdict.report))
    }

    @Test("a spent packet budget is inconclusive, which keeps the deinterlacer")
    func packetBudgetIsInconclusive() throws {
        let verdict = try probe(TelecineCadenceFixtures.telecinedFilm, packetBudget: 20)
        guard case .inconclusive(let reason, _) = verdict else {
            Issue.record("expected .inconclusive, got \(verdict)")
            return
        }
        #expect(reason.hasPrefix("packet budget"), "\(reason)")
    }

    @Test("the sample starts at the load's start position")
    func sampleStartsAtTheStartPosition() throws {
        // The clip has a keyframe every 30 frames, so a seek lands on the one before its target: from
        // 4.6 s that is the last, at 4 s, with about 30 frames after it. Too little to decide, where the
        // same clip from its first frame decides film.
        let verdict = try probe(TelecineCadenceFixtures.telecinedFilm, startSeconds: 4.6)
        guard case .inconclusive(let reason, let report) = verdict else {
            Issue.record("expected .inconclusive, got \(verdict)")
            return
        }
        #expect(reason.hasPrefix("only"), "\(reason)")
        #expect(report.frames < TelecineCadenceAnalyzer.minimumDecided)
    }
}
