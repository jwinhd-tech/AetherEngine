import Foundation

/// AE#923: how a host asks the engine to shape decoded audio before it reaches the output: a ceiling
/// on the channel count, a lift for the dialogue, dynamic-range compression ("night mode"), and a
/// loudness target that raises a quiet source (AE#1036).
///
/// The default value shapes nothing, and a session whose shaping is inactive is byte-for-byte the
/// session it was before this existed: stream copy stays stream copy. Shaping needs PCM, so while it
/// is active a stream-copied track (Atmos and every lossless bitstream included) is decoded and
/// bridged instead, and it takes precedence over `LoadOptions.objectAudioRendering`, whose object
/// render never passes through a PCM stage the engine could shape. `AetherEngine.audioShapingState`
/// says whether a session is actually carrying it.
///
/// The channel work is a remix matrix handed to libswresample (`AudioShapingMatrix`); the stereo
/// dialogue lift and the dynamics are libavfilter's `dialoguenhance`, `acompressor` and `alimiter`
/// (`AudioShapingGraph`). The matrix surround decode (`matrixSurroundStreams`) is
/// `MatrixSurroundDecoder`, between the two, and so is the ES matrix decode (`esMatrixStreams`,
/// `EsMatrixDecoder`). The 70mm six-track fold (`sixTrackFoldStreams`) and the mono centre of a 1.0 track
/// (`monoCentreStreams`) are matrices of their own (`SixTrackFold`, `MonoCentre`) in the resampler's place; a
/// dual-mono 2.0 track's mono centre is `MonoCentreAligner`, between the two like the decoders.
public struct AudioShaping: Sendable, Equatable, Hashable {

    /// Upper bound on the channels the session outputs; nil keeps the source's (today's behaviour).
    /// Brought into 1...8. A source with fewer channels is never upmixed.
    public var maxChannels: Int?

    /// Gain on the dialogue, in dB, clamped to 0...`maxDialogueGainDB`. On a source with a front
    /// centre channel that channel is raised wherever it lands (kept discrete, or folded into a
    /// downmix). A source without a centre that plays as stereo gets the dialogue extracted from
    /// the mix (libavfilter's `dialoguenhance`) and folded back onto both sides at this gain, which
    /// costs the audio a fixed latency the engine takes back out of the timeline. A mono source has
    /// nothing to separate dialogue from and is left alone.
    public var dialogueGainDB: Double

    /// Dynamic-range compression; nil is off.
    public var compressor: Compressor?

    /// AE#1036: programme loudness to raise a quiet source to, in LUFS (clamped to
    /// `loudnessTargetRange`); nil is off. The engine measures the source's integrated loudness
    /// (ITU-R BS.1770 / EBU R128) over what it has played and raises it by the difference, by at
    /// most `maxLoudnessGainDB`, in front of the compressor and the limiter. It only ever raises:
    /// a source at or above the target plays as it was. The gain moves over seconds, never per
    /// scene, and adds no latency. Typical values are -24 (broadcast loudness) and -16 (louder).
    public var loudnessTargetLUFS: Double?

    /// AE#1044: level of the LFE when a fold leaves the output without one, in dB (clamped to
    /// `lfeMixRange`); nil drops it, as before. It is libswresample's `lfe_mix_level`: a stereo
    /// output gets the LFE 3 dB below this on each side, a mono output gets it at this level. Only
    /// a `maxChannels` cap that folds the LFE away makes it do anything, so on its own it does not
    /// make shaping active and moves no route onto the bridge. Meant for a 2.1 system behind a
    /// stereo link, whose subwoofer only hears what is low in left and right.
    public var lfeMixDB: Double?

    /// Render a multichannel source to binaural stereo for headphones instead of folding it: every
    /// channel becomes a virtual speaker at its own direction (surrounds beside and behind, heights
    /// above) through Apple's `AUSpatialMixer` with a generic or, where the system offers one, the
    /// listener's personalized HRTF, and no head tracking. The output is two-channel PCM that any
    /// headphones play, wired or Bluetooth. A mono or stereo source is left as it is. With a
    /// `maxChannels` of 1 the cap wins and the output stays mono.
    ///
    /// On its own it does not take TrueHD Atmos and DTS:X off the object render: with
    /// `LoadOptions.objectAudioRendering` on, the rendered bed, heights included, is what goes
    /// binaural. Any other shaping field active next to it does, as before.
    public var binaural: Bool

    /// Container stream indices (`TrackInfo.id`) of stereo tracks that carry a 4:2 matrix: left,
    /// centre, right and one surround folded into two channels by Dolby Stereo, Dolby Surround or
    /// Ultra Stereo (Lt/Rt). While one of them plays, it is decoded back into those four channels
    /// (`MatrixSurroundDecoder`) and leaves as 5.1: left, right and centre, the surround 15 ms late
    /// at -3 dB in each rear, the LFE silent. Empty (the default) decodes nothing.
    ///
    /// The engine does not judge whether a track is matrixed; the host lists the ones it knows are
    /// (from the track's title, the film's year, a user's switch). A listed track that is not stereo,
    /// or a session with a `maxChannels` cap below 6 or `binaural`, plays as it would unlisted.
    public var matrixSurroundStreams: Set<Int>

    /// Set by `resolved(forStream:)` on the copy a pipeline builds for one source: whether that
    /// source is on the host's list. The host-facing value never sets it.
    var decodesMatrix = false

    /// Where the channel alignment of a listed matrixed track (`matrixSurroundStreams`) or a listed dual-mono
    /// 2.0 track (`monoCentreStreams`) starts, by container stream index: the delay between the track's left
    /// and right channels in microseconds, positive when the left channel is late. The matrix decode and the
    /// mono centre line a late channel up by themselves (`ChannelAlignmentTracker`), in their first 2 to 3 s;
    /// a host that remembers the delay the log reported for a title passes it back here, so the next session
    /// starts lined up. Brought into `matrixAlignmentRangeMicroseconds`; a stream on neither list, or a value
    /// under 10 µs, starts in time. Changing only this does not rebuild a running session: its decode or its
    /// mono centre keeps what it found.
    public var matrixAlignmentMicroseconds: [Int: Double]

    /// Set by `resolved(forStream:)` like `decodesMatrix`: the starting value for that source, when it is
    /// decoded from its matrix or centred as mono.
    var matrixAlignmentStartMicroseconds: Double?

    /// Container stream indices (`TrackInfo.id`) of 70mm six-track tracks whose left-centre and
    /// right-centre screen channels are labelled as side surrounds. Such a track reads as 6.0: front
    /// left, right and centre, a back centre (the one surround of a 70mm print) and the side pair, so
    /// without this the pair plays from the surround speakers. While one of them plays, the pair goes
    /// back onto the screen (`SixTrackFold`): half of each into its two neighbouring front channels
    /// at -3 dB, the back centre at -3 dB into each surround, the LFE silent, everything
    /// `sixTrackFoldTrimDB` lower for headroom. It leaves as 5.1. Empty (the default) folds nothing.
    ///
    /// The engine does not judge whether a track is a 70mm six-track; the host lists the ones it knows
    /// are (from the track's title). A listed track whose decoded layout is not exactly that 6.0, or a
    /// session with a `maxChannels` cap below 6 or `binaural`, plays as it would unlisted.
    public var sixTrackFoldStreams: Set<Int>

    /// Set by `resolved(forStream:)` like `decodesMatrix`: whether the source is on the fold list.
    var foldsSixTrack = false

    /// Container stream indices (`TrackInfo.id`) of mono tracks: 1.0, or 2.0 carrying the same sound in
    /// both channels (dual mono). While one of them plays, the whole mix goes to the centre speaker,
    /// where a cinema played a mono film, and every other channel stays silent (`MonoCentre`): a 1.0
    /// track's channel at its own level, half of each side of a 2.0 track. It leaves as 5.1. Without it
    /// a mono track plays from the left and right speakers, and a soundbar spreads dual mono with its
    /// own upmix. Empty (the default) centres nothing.
    ///
    /// The engine does not judge whether a stereo track is dual mono; the host lists the ones it knows
    /// are (from the track's title). A listed track that is not mono or the front pair, a track also on
    /// `matrixSurroundStreams` (the decode wins), or a session with a `maxChannels` cap below 6 or
    /// `binaural`, plays as it would unlisted.
    ///
    /// A dual-mono 2.0 track whose channels are a few samples apart (a playback head's azimuth error) would
    /// cancel in the sum where they are half a cycle apart, a notch at fs / (2 x delay). Its two channels
    /// are lined up first (`MonoCentreAligner`, with the matrix decode's `ChannelAlignmentTracker`), from
    /// the stream's starting value in `matrixAlignmentMicroseconds`; a track in time comes out bit for bit
    /// as the plain sum.
    public var monoCentreStreams: Set<Int>

    /// Set by `resolved(forStream:)` like `decodesMatrix`: whether the source is on the mono list and not
    /// on the matrix list.
    var centresMono = false

    /// Container stream indices (`TrackInfo.id`) of 5.1 tracks whose surround pair carries a matrixed back
    /// centre: DTS-ES Matrix and Dolby Digital EX fold a back channel into both surrounds at -3 dB. Played
    /// as 5.1 it comes from both surround speakers, beside the listener. While one of these tracks plays,
    /// the back centre is taken back out of the pair (`EsMatrixDecoder`) and the track leaves as 7.1: the
    /// front channels and the LFE as they are, the decoded surrounds on the side pair, the back centre at
    /// -3 dB in each back channel. Empty (the default) decodes nothing.
    ///
    /// The engine does not judge whether a track is ES Matrix or EX; the host lists the ones it knows are
    /// (from the track's title). A listed track that is not six channels, a track also on
    /// `sixTrackFoldStreams` (the fold wins), or a session with a `maxChannels` cap below 8 or `binaural`,
    /// plays as it would unlisted.
    public var esMatrixStreams: Set<Int>

    /// Set by `resolved(forStream:)` like `decodesMatrix`: whether the source is on the ES list and not on
    /// the six-track fold list.
    var decodesEsMatrix = false

    public init(maxChannels: Int? = nil, dialogueGainDB: Double = 0, compressor: Compressor? = nil,
                loudnessTargetLUFS: Double? = nil, lfeMixDB: Double? = nil, binaural: Bool = false,
                matrixSurroundStreams: Set<Int> = [], sixTrackFoldStreams: Set<Int> = [],
                monoCentreStreams: Set<Int> = [], esMatrixStreams: Set<Int> = [],
                matrixAlignmentMicroseconds: [Int: Double] = [:]) {
        self.maxChannels = maxChannels
        self.dialogueGainDB = dialogueGainDB
        self.compressor = compressor
        self.loudnessTargetLUFS = loudnessTargetLUFS
        self.lfeMixDB = lfeMixDB
        self.binaural = binaural
        self.matrixSurroundStreams = matrixSurroundStreams
        self.sixTrackFoldStreams = sixTrackFoldStreams
        self.monoCentreStreams = monoCentreStreams
        self.esMatrixStreams = esMatrixStreams
        self.matrixAlignmentMicroseconds = matrixAlignmentMicroseconds
    }

    /// The starting delays the engine takes, in microseconds either way: the channel alignment's search
    /// (8 samples at 48 kHz).
    public static let matrixAlignmentRangeMicroseconds: ClosedRange<Double> = {
        let reach = ChannelAlignmentTracker.searchSamples / ChannelAlignmentTracker.referenceRate * 1e6
        return -reach ... reach
    }()

    /// The channel count a matrix-decoded stereo source leaves with (5.1).
    static let matrixDecodedChannels: Int32 = 6

    /// The channel count a mono-centred source leaves with (5.1).
    static let monoCentredChannels: Int32 = 6

    /// The channel count an ES matrix-decoded source leaves with (7.1).
    static let esMatrixDecodedChannels: Int32 = 8

    /// How much the six-track fold lowers everything, in dB: the headroom five screen channels need
    /// in three speakers. Folded at full level, The Dirty Dozen's 70mm track peaked at +6.1 dBFS in
    /// its finale; at -6 dB about 3 ms of it reaches the limiter, by at most 1.1 dB (measurements.md).
    static let sixTrackFoldTrimDB: Double = -6

    /// The LFE levels the engine takes. +10 dB is the cinema LFE playback gain, nobody needs more.
    public static let lfeMixRange: ClosedRange<Double> = -20 ... 10

    /// The targets the engine takes. Below it no source is quiet enough to need a lift, above it
    /// the limiter would carry every loud scene.
    public static let loudnessTargetRange: ClosedRange<Double> = -36 ... -12

    /// The largest lift the loudness target applies, in dB.
    public static let maxLoudnessGainDB: Double = 18

    /// The largest dialogue lift the engine applies. Past it a centre channel stops sounding raised
    /// and starts sounding like a separate speaker.
    public static let maxDialogueGainDB: Double = 12

    /// A feed-forward compressor with a soft knee (libavfilter's `acompressor`, peak detection),
    /// linked across every channel so the stereo image and the surround field do not move when one
    /// channel is loud. A lookahead limiter at -1 dBFS (`alimiter`) runs after it whenever shaping is
    /// active, so neither the makeup gain nor the dialogue lift can clip.
    public struct Compressor: Sendable, Equatable, Hashable {
        /// Level above which the gain is reduced, in dBFS (clamped to -60...0).
        public var thresholdDB: Double
        /// Input dB above the threshold per output dB (clamped to 1...20).
        public var ratio: Double
        /// Gain added after compression, in dB (clamped to 0...24).
        public var makeupGainDB: Double
        /// How fast gain reduction engages, in milliseconds (clamped to 0.1...200).
        public var attackMilliseconds: Double
        /// How fast it lets go again, in milliseconds (clamped to 10...2000).
        public var releaseMilliseconds: Double
        /// Width of the soft knee around the threshold, in dB (clamped to 0...18, acompressor's range).
        public var kneeDB: Double

        public init(thresholdDB: Double, ratio: Double, makeupGainDB: Double = 0,
                    attackMilliseconds: Double = 10, releaseMilliseconds: Double = 250, kneeDB: Double = 6) {
            self.thresholdDB = thresholdDB
            self.ratio = ratio
            self.makeupGainDB = makeupGainDB
            self.attackMilliseconds = attackMilliseconds
            self.releaseMilliseconds = releaseMilliseconds
            self.kneeDB = kneeDB
        }

        /// The engine's night-mode setting: everything above -30 dBFS is compressed 4:1 and the
        /// result is lifted 10 dB, so a whisper at -40 dBFS comes up to -30 and a full-scale
        /// explosion comes down to about -12.5 before the limiter.
        public static let night = Compressor(thresholdDB: -30, ratio: 4, makeupGainDB: 10,
                                             attackMilliseconds: 5, releaseMilliseconds: 250, kneeDB: 6)

        /// Every field brought into the range the processor carries; a non-finite value takes the
        /// field's neutral end.
        public var clamped: Compressor {
            Compressor(thresholdDB: Self.clamp(thresholdDB, -60, 0, fallback: 0),
                       ratio: Self.clamp(ratio, 1, 20, fallback: 1),
                       makeupGainDB: Self.clamp(makeupGainDB, 0, 24, fallback: 0),
                       attackMilliseconds: Self.clamp(attackMilliseconds, 0.1, 200, fallback: 10),
                       releaseMilliseconds: Self.clamp(releaseMilliseconds, 10, 2000, fallback: 250),
                       kneeDB: Self.clamp(kneeDB, 0, 18, fallback: 0))
        }

        static func clamp(_ v: Double, _ lo: Double, _ hi: Double, fallback: Double) -> Double {
            guard v.isFinite else { return fallback }
            return min(max(v, lo), hi)
        }
    }

    /// The value with every field brought into range. What the engine stores and applies, so a host
    /// reading `AetherEngine.audioShaping` back sees what is in force rather than what it typed.
    public var clamped: AudioShaping {
        var c = AudioShaping(maxChannels: maxChannels.map { min(max($0, 1), 8) },
                     dialogueGainDB: Compressor.clamp(dialogueGainDB, 0, Self.maxDialogueGainDB, fallback: 0),
                     compressor: compressor?.clamped,
                     loudnessTargetLUFS: loudnessTargetLUFS.flatMap { t in
                         t.isFinite ? min(max(t, Self.loudnessTargetRange.lowerBound), Self.loudnessTargetRange.upperBound) : nil },
                     lfeMixDB: lfeMixDB.flatMap { db in
                         db.isFinite ? min(max(db, Self.lfeMixRange.lowerBound), Self.lfeMixRange.upperBound) : nil },
                     binaural: binaural,
                     matrixSurroundStreams: matrixSurroundStreams.filter { $0 >= 0 },
                     sixTrackFoldStreams: sixTrackFoldStreams.filter { $0 >= 0 },
                     monoCentreStreams: monoCentreStreams.filter { $0 >= 0 },
                     esMatrixStreams: esMatrixStreams.filter { $0 >= 0 },
                     matrixAlignmentMicroseconds: matrixAlignmentMicroseconds.compactMapValues(Self.alignmentStart)
                         .filter { $0.key >= 0 })
        c.decodesMatrix = decodesMatrix
        c.matrixAlignmentStartMicroseconds = matrixAlignmentStartMicroseconds.flatMap(Self.alignmentStart)
        c.foldsSixTrack = foldsSixTrack
        c.centresMono = centresMono
        c.decodesEsMatrix = decodesEsMatrix
        return c
    }

    /// A starting delay brought into `matrixAlignmentRangeMicroseconds`; nil for one that is not finite.
    private static func alignmentStart(_ microseconds: Double) -> Double? {
        guard microseconds.isFinite else { return nil }
        return min(max(microseconds, matrixAlignmentRangeMicroseconds.lowerBound),
                   matrixAlignmentRangeMicroseconds.upperBound)
    }

    /// This value without the channel alignment's starting values: two values that differ only there build
    /// the same pipeline, so a change between them needs no rebuild.
    var withoutAlignmentStarts: AudioShaping {
        var c = self
        c.matrixAlignmentMicroseconds = [:]
        c.matrixAlignmentStartMicroseconds = nil
        return c
    }

    /// Whether this value asks for anything at all. An inactive value leaves every route as it was.
    /// A cap of 8 is no cap: nothing the engine carries has more.
    public var isActive: Bool {
        let c = clamped
        return shapesBeyondMatrix || !c.matrixSurroundStreams.isEmpty || !c.sixTrackFoldStreams.isEmpty
            || !c.monoCentreStreams.isEmpty || !c.esMatrixStreams.isEmpty
    }

    /// Whether anything but the per-track lists (matrix surround, six-track fold, mono centre, ES matrix) is
    /// asked for.
    var shapesBeyondMatrix: Bool {
        let c = clamped
        return (c.maxChannels ?? 8) < 8 || c.dialogueGainDB > 0 || c.compressor != nil || c.loudnessTargetLUFS != nil
            || c.binaural
    }

    /// This value as the pipeline for the source at container stream `index` applies it: the matrix
    /// surround decode and the mono centre (with that stream's starting channel alignment), the six-track
    /// fold and the ES matrix decode are on when the host listed that stream. Every pipeline resolves the session's value before asking
    /// `isActive(forSourceChannels:)`; an unresolved value never decodes a matrix, folds a six-track,
    /// centres mono or decodes ES. A stream on both the matrix and the mono list is decoded, not centred;
    /// one on both the six-track fold and the ES list is folded.
    func resolved(forStream index: Int32?) -> AudioShaping {
        var copy = self
        copy.decodesMatrix = index.map { $0 >= 0 && matrixSurroundStreams.contains(Int($0)) } ?? false
        copy.foldsSixTrack = index.map { $0 >= 0 && sixTrackFoldStreams.contains(Int($0)) } ?? false
        copy.centresMono = !copy.decodesMatrix
            && (index.map { $0 >= 0 && monoCentreStreams.contains(Int($0)) } ?? false)
        copy.matrixAlignmentStartMicroseconds = copy.decodesMatrix || copy.centresMono
            ? index.flatMap { matrixAlignmentMicroseconds[Int($0)] } : nil
        copy.decodesEsMatrix = !copy.foldsSixTrack
            && (index.map { $0 >= 0 && esMatrixStreams.contains(Int($0)) } ?? false)
        return copy
    }

    /// Whether a source of `sourceChannels` gets the matrix surround decode: listed, stereo, and no
    /// cap below 5.1 or binaural asking for fewer channels than the decode makes.
    func decodesMatrix(forSourceChannels sourceChannels: Int32) -> Bool {
        let c = clamped
        return c.decodesMatrix && sourceChannels == 2 && (c.maxChannels ?? 8) >= Int(Self.matrixDecodedChannels)
            && !c.binaural
    }

    /// Whether a source of `sourceChannels` gets the mono centre: listed, one or two channels, and no cap
    /// below 5.1 or binaural asking for fewer channels than the centre needs. The layout itself is
    /// checked in the matrix (`AudioShapingMatrix`): a listed two-channel source that is not the front
    /// pair goes out with its two channels on the front pair of the 5.1.
    func centresMono(forSourceChannels sourceChannels: Int32) -> Bool {
        let c = clamped
        return c.centresMono && (sourceChannels == 1 || sourceChannels == 2)
            && (c.maxChannels ?? 8) >= Int(Self.monoCentredChannels) && !c.binaural
    }

    /// Whether a source of `sourceChannels` gets the six-track fold: listed, six channels, and no cap
    /// below 5.1 or binaural asking for fewer. The layout itself is checked where it is known, in the
    /// matrix (`AudioShapingMatrix`): a listed source that is not exactly the 6.0 is decoded unfolded.
    func foldsSixTrack(forSourceChannels sourceChannels: Int32) -> Bool {
        let c = clamped
        return c.foldsSixTrack && sourceChannels == 6 && (c.maxChannels ?? 8) >= 6 && !c.binaural
    }

    /// Whether a source of `sourceChannels` gets the ES matrix decode: listed, six channels, and no cap below
    /// 7.1 or binaural asking for fewer channels than the decode makes. The layout itself is checked where it
    /// is known, in the stage (`AudioShapingStage.esLayout`): a listed six-channel source that is not a 5.1
    /// goes out as 7.1 by libswresample's own map, undecoded.
    func decodesEsMatrix(forSourceChannels sourceChannels: Int32) -> Bool {
        let c = clamped
        return c.decodesEsMatrix && sourceChannels == 6
            && (c.maxChannels ?? 8) >= Int(Self.esMatrixDecodedChannels) && !c.binaural
    }

    /// Whether this value changes anything for a source of `sourceChannels` channels (0 when not
    /// known yet). Binaural alone renders nothing for mono or stereo, so such a track keeps its
    /// stream copy instead of a decode, a limiter and a FLAC encode that would change nothing. A
    /// matrix surround list, a six-track fold list or a mono list alone changes nothing for a source it
    /// does not name, and so does an ES matrix list.
    func isActive(forSourceChannels sourceChannels: Int32) -> Bool {
        if decodesMatrix(forSourceChannels: sourceChannels) || foldsSixTrack(forSourceChannels: sourceChannels)
            || centresMono(forSourceChannels: sourceChannels) || decodesEsMatrix(forSourceChannels: sourceChannels) {
            return true
        }
        guard shapesBeyondMatrix else { return false }
        return !(isBinauralOnly && sourceChannels > 0 && sourceChannels <= 2)
    }

    /// Whether binaural is the only thing asked for, so the object render may stay and render its
    /// bed binaurally instead of giving way to the channel bridge. A matrix surround list does not
    /// count: it never applies to the multichannel tracks this is about. Nor do a six-track fold list,
    /// a mono list and an ES matrix list: binaural turns them off.
    var isBinauralOnly: Bool {
        var rest = clamped
        guard rest.binaural else { return false }
        rest.binaural = false
        return !rest.shapesBeyondMatrix
    }

    /// The channel count a source of `sourceChannels` is shaped into. Never above the source, except
    /// that a matrix-decoded stereo source and a mono-centred source become 5.1, and an ES matrix-decoded
    /// 5.1 becomes 7.1.
    func outputChannels(forSource sourceChannels: Int32) -> Int32 {
        if decodesMatrix(forSourceChannels: sourceChannels) { return Self.matrixDecodedChannels }
        if centresMono(forSourceChannels: sourceChannels) { return Self.monoCentredChannels }
        if decodesEsMatrix(forSourceChannels: sourceChannels) { return Self.esMatrixDecodedChannels }
        let c = clamped
        let capped = c.maxChannels.map { min(sourceChannels, Int32($0)) } ?? sourceChannels
        return c.binaural && capped > 2 ? 2 : capped
    }

    /// Whether a source of `sourceChannels` is rendered binaurally rather than folded.
    func rendersBinaural(sourceChannels: Int32) -> Bool {
        clamped.binaural && sourceChannels > 2 && outputChannels(forSource: sourceChannels) == 2
    }

    /// Linear gain the dialogue gets.
    var dialogueGain: Double { pow(10, clamped.dialogueGainDB / 20) }

    /// Linear `lfe_mix_level` for the fold; 0 drops the LFE.
    var lfeMixLevel: Double { clamped.lfeMixDB.map { pow(10, $0 / 20) } ?? 0 }

    /// One line naming what is in force ("off", "max 2 ch, dialogue +6.0 dB, ..."), the wording the
    /// engine's own log uses.
    public var summary: String {
        let c = clamped
        var parts: [String] = []
        if let cap = c.maxChannels { parts.append("max \(cap) ch") }
        if c.dialogueGainDB > 0 { parts.append(String(format: "dialogue %+.1f dB", c.dialogueGainDB)) }
        if let k = c.compressor {
            parts.append(String(format: "compressor %.0f dB %.1f:1 makeup %+.1f dB", k.thresholdDB, k.ratio, k.makeupGainDB))
        }
        if let t = c.loudnessTargetLUFS { parts.append(String(format: "loudness %.0f LUFS", t)) }
        if let l = c.lfeMixDB { parts.append(String(format: "LFE %+.1f dB", l)) }
        if c.binaural { parts.append("binaural") }
        if c.decodesMatrix {
            parts.append("matrix surround decode")
        } else if !c.matrixSurroundStreams.isEmpty {
            parts.append("matrix surround streams " + c.matrixSurroundStreams.sorted().map(String.init).joined(separator: ","))
        }
        if c.foldsSixTrack {
            parts.append("six-track fold")
        } else if !c.sixTrackFoldStreams.isEmpty {
            parts.append("six-track fold streams " + c.sixTrackFoldStreams.sorted().map(String.init).joined(separator: ","))
        }
        if c.centresMono {
            parts.append("mono centre")
        } else if !c.monoCentreStreams.isEmpty {
            parts.append("mono centre streams " + c.monoCentreStreams.sorted().map(String.init).joined(separator: ","))
        }
        if c.decodesEsMatrix {
            parts.append("ES matrix decode")
        } else if !c.esMatrixStreams.isEmpty {
            parts.append("ES matrix streams " + c.esMatrixStreams.sorted().map(String.init).joined(separator: ","))
        }
        return parts.isEmpty ? "off" : parts.joined(separator: ", ")
    }
}

/// AE#923: whether the session's audio is being shaped, for a host to show next to its settings.
public enum AudioShapingState: String, Sendable, Equatable, CaseIterable {
    /// No shaping asked for, or no session.
    case off
    /// The session's audio is decoded and shaped as asked.
    case applied
    /// Shaping is asked for and this session cannot carry it: AVPlayer owns the audio
    /// (`.remoteBypass`, the native audio-only host) or the session plays no audio. The value stands
    /// and applies to the next session that can.
    case unavailable

    static func derive(shaping: AudioShaping, pipelineApplies: Bool?) -> AudioShapingState {
        guard shaping.isActive, let pipelineApplies else { return .off }
        if pipelineApplies { return .applied }
        // A matrix surround, six-track fold, mono or ES matrix list alone asks nothing of a track that is not on it.
        return shaping.shapesBeyondMatrix ? .unavailable : .off
    }
}
