// Only with the DTSXObjectAudio trait (off by default).
#if DTSXObjectAudio
import Foundation
import AetherLibavcodec
import AetherLibavutil

/// DTS:X decoder over FFmpeg's own `dca` decoder: lossless decode of the DTS-HD Master Audio stream
/// DTS:X is carried on, in its standard presentation only. The standard presentation carries its four
/// heights in a regular XLL channel set at the end of every frame, and the encoder folds each of them at
/// -3 dB into the bed speaker under it. FFmpegBuild's `x_heights` option (a local patch, #798) decodes
/// that channel set and outputs 7.1.4. From FFmpegBuild 3.13 the bed comes as coded, fold included, so
/// the fold comes out here (`DTSXHeightFold`), with the samples FFmpegBuild 3.12.1's decoder gave. The
/// alternate presentations, which carry objects, keep their plain 7.1 and are refused here (3.14 decodes
/// their heights too; `x_presentation` names them). What is left is naming the twelve channels, each of
/// which plays on its own speaker of a 7.1.4 or 9.1.6 layout.
final class DTSXObjectAudioDecoder: ObjectAudioDecoding {

    struct DecoderError: Error, CustomStringConvertible {
        let message: String
        var description: String { "DTSXObjectAudioDecoder: \(message)" }
    }

    /// What the first frames of a stream showed (see `verdict(feeding:)`).
    enum Verdict: Equatable {
        /// DTS:X the decoder renders, named by its layout ("7.1.4").
        case renders(String)
        /// Not DTS:X, or DTS:X in a presentation this decoder does not render; the message says which.
        case refused(String)
    }

    /// The standard presentation's channels in the order every block carries them, whatever the frame
    /// had: the 7.1 bed, then the top front and top back pairs.
    static let channels: [(AVChannel, ObjectAudioRole)] = [
        (AV_CHAN_FRONT_CENTER, .bed(.center)), (AV_CHAN_FRONT_LEFT, .bed(.left)),
        (AV_CHAN_FRONT_RIGHT, .bed(.right)), (AV_CHAN_SIDE_LEFT, .bed(.sideLeft)),
        (AV_CHAN_SIDE_RIGHT, .bed(.sideRight)), (AV_CHAN_LOW_FREQUENCY, .lfe),
        (AV_CHAN_BACK_LEFT, .bed(.rearLeft)), (AV_CHAN_BACK_RIGHT, .bed(.rearRight)),
        (AV_CHAN_TOP_FRONT_LEFT, .bed(.topFrontLeft)), (AV_CHAN_TOP_FRONT_RIGHT, .bed(.topFrontRight)),
        (AV_CHAN_TOP_BACK_LEFT, .bed(.topRearLeft)), (AV_CHAN_TOP_BACK_RIGHT, .bed(.topRearRight)),
    ]
    static let roles = channels.map(\.1)
    /// Slots of the four heights in `channels`: top front left, top front right, top back left, top back right.
    static let heightSlots = [8, 9, 10, 11]
    /// Slots of the bed channel each height is folded into, in `heightSlots` order: L, R, the rear surrounds.
    static let foldBedSlots = [1, 2, 6, 7]
    /// Blocks after a load whose samples are logged as a checksum (`logChecksum`).
    static let checksumBlocks = 4

    /// Frames decoded after a reset only to rebuild the core's filter history, which the lossless
    /// residual is coded against. Entered mid-stream, the first frame reconstructs as distorted audio
    /// and the second can still err by -16 dBFS (measured with LibDTSX over 110 seeks into four DTS:X
    /// streams); from the third the error decays to bit-exact within about ten frames.
    static let primingFrames = 2
    /// Decoded frames without heights after which `verdict(feeding:)` refuses a stream.
    static let verdictFrames = 8

    private struct Pending {
        var samples: UnsafeMutablePointer<Float>
        var frameCount: Int
        var inputFrameOffset: Int64
        var isDiscontinuity: Bool
    }

    private let context: UnsafeMutablePointer<AVCodecContext>
    private var parser: UnsafeMutablePointer<AVCodecParserContext>
    private let packet: UnsafeMutablePointer<AVPacket>
    private let frame: UnsafeMutablePointer<AVFrame>
    private var pending: [Pending] = []
    private var lent: UnsafeMutablePointer<Float>?
    private var planes: [UnsafePointer<Float>] = []
    /// Frames of input taken since the last reset, decoded or not.
    private var inputFrames: Int64 = 0
    private var priming = primingFrames
    private var discontinuity = true
    /// Samples in the last frame that decoded, for one that did not.
    private var nominalFrames = 512
    private var framesWithoutHeights = 0
    /// Whether this FFmpegBuild hands over the bed as coded, the heights still folded into it. Read from
    /// the decoder's `x_presentation` option, which came with 3.14.0; 3.9 to 3.12 removed the fold
    /// themselves. 3.13.0 handed the bed over as coded without the option, and Package.swift keeps it out.
    private let foldInBed: Bool
    /// The four bed planes with their heights taken out, `foldScratchFrames` samples each.
    private var foldScratch: UnsafeMutableRawPointer?
    private var foldScratchFrames = 0
    private var checksumsLeft = checksumBlocks

    init() throws {
        guard let codec = avcodec_find_decoder(AV_CODEC_ID_DTS),
              let context = avcodec_alloc_context3(codec) else {
            throw DecoderError(message: "no dca decoder in this FFmpeg")
        }
        var options: OpaquePointer?
        av_dict_set(&options, "x_heights", "1", 0)
        let opened = avcodec_open2(context, codec, &options)
        // An option the decoder does not know stays in the dictionary: an FFmpegBuild without the patch.
        let unknown = av_dict_get(options, "x_heights", nil, 0) != nil
        av_dict_free(&options)
        var parser = parserInit(AV_CODEC_ID_DTS)
        var packet = av_packet_alloc()
        var frame = av_frame_alloc()
        guard opened >= 0, !unknown, let parser, let packet, let frame else {
            if let parser { av_parser_close(parser) }
            av_packet_free(&packet)
            av_frame_free(&frame)
            var owned: UnsafeMutablePointer<AVCodecContext>? = context
            avcodec_free_context(&owned)
            throw DecoderError(message: unknown
                ? "this FFmpegBuild cannot decode DTS:X heights (no x_heights option)"
                : "dca decoder did not open (\(FFmpegErr.text(for: opened)))")
        }
        self.context = context
        self.parser = parser
        self.packet = packet
        self.frame = frame
        foldInBed = av_opt_find(context.pointee.priv_data, "x_presentation", nil, 0, 0) != nil
    }

    deinit {
        foldScratch?.deallocate()
        dropPending()
        av_parser_close(parser)
        var packet: UnsafeMutablePointer<AVPacket>? = self.packet
        av_packet_free(&packet)
        var frame: UnsafeMutablePointer<AVFrame>? = self.frame
        av_frame_free(&frame)
        var context: UnsafeMutablePointer<AVCodecContext>? = self.context
        avcodec_free_context(&context)
    }

    /// Feeds packets from the head of a stream and reports what its decoded frames are, or nil while
    /// that is undecided. The probe's profile label rests on the frames it read, so only a decoded
    /// frame tells: a stream renders once one comes out as 7.1.4. One that does not is refused after
    /// `verdictFrames` of them, since a stream entered inside a peak-bit-rate smoothing period
    /// decodes its first frames from the lossy core alone.
    func verdict(feeding bytes: UnsafeRawBufferPointer) -> Verdict? {
        var verdict: Verdict?
        do {
            try parse(bytes) { [self] in
                guard verdict == nil else { return }
                guard frame.pointee.sample_rate == Int32(ObjectAudioRendering.sampleRate) else {
                    verdict = .refused("\(frame.pointee.sample_rate) Hz")
                    return
                }
                if (8..<12).allSatisfy({ carries(Self.channels[$0].0) }) && !isAlternatePresentation {
                    verdict = .renders("7.1.4")
                } else {
                    framesWithoutHeights += 1
                    if framesWithoutHeights >= Self.verdictFrames { verdict = .refused(presentationText) }
                }
            }
        } catch {
            return .refused("\(error)")
        }
        return verdict
    }

    func push(_ bytes: UnsafeRawBufferPointer) throws {
        releaseLent()
        try parse(bytes) { [self] in try takeFrame() }
    }

    func nextBlock() throws -> ObjectAudioDecodedBlock? {
        releaseLent()
        guard !pending.isEmpty else { return nil }
        let block = pending.removeFirst()
        lent = block.samples
        planes.removeAll(keepingCapacity: true)
        for c in 0..<Self.channels.count {
            planes.append(UnsafePointer(block.samples + c * block.frameCount))
        }
        // Every channel plays on its speaker at unity. The renderer holds a channel at zero until its
        // first state, so the whole set is restated, as a jump, wherever the decoder started over.
        var updates: [ObjectAudioMetadataUpdate] = []
        if block.isDiscontinuity {
            updates.append(ObjectAudioMetadataUpdate(
                frameOffset: 0, rampFrames: 0, states: Self.roles.map(Self.state(for:))))
        }
        return ObjectAudioDecodedBlock(
            sampleRate: ObjectAudioRendering.sampleRate,
            frameCount: block.frameCount,
            inputFrameOffset: block.inputFrameOffset,
            configurationGeneration: 1,
            isDiscontinuity: block.isDiscontinuity,
            roles: Self.roles,
            planes: planes,
            updates: updates)
    }

    func reset() {
        dropPending()
        avcodec_flush_buffers(context)
        av_parser_close(parser)
        parser = parserInit(AV_CODEC_ID_DTS)!
        inputFrames = 0
        priming = Self.primingFrames
        discontinuity = true
        framesWithoutHeights = 0
    }

    /// The parser holds the last frame until the next one's syncword shows where it ends; this hands
    /// it to the decoder now. A new parser takes the input that follows.
    func releaseHeldBlocks() {
        releaseLent()
        try? parse(nil) { [self] in try takeFrame() }
        av_parser_close(parser)
        parser = parserInit(AV_CODEC_ID_DTS)!
    }

    // MARK: - Decoding

    /// Splits `bytes` into frames, decodes each and calls `onFrame` with every decoded frame in
    /// `frame`. A frame that does not decode still counts towards the input offsets. Nil flushes the
    /// frame the parser holds.
    private func parse(_ bytes: UnsafeRawBufferPointer?, onFrame: () throws -> Void) throws {
        var data = bytes?.baseAddress?.assumingMemoryBound(to: UInt8.self)
        var remaining = Int32(bytes?.count ?? 0)
        repeat {
            var out: UnsafeMutablePointer<UInt8>?
            var outSize: Int32 = 0
            let used = av_parser_parse2(parser, context, &out, &outSize, data, remaining,
                                        Int64.min, Int64.min, 0)
            guard used >= 0 else { throw DecoderError(message: "parser: \(FFmpegErr.text(for: used))") }
            data = data.map { $0 + Int(used) }
            remaining -= used
            if let out, outSize > 0 {
                try decode(out, outSize, onFrame: onFrame)
            } else if used == 0 {
                break
            }
        } while remaining > 0
    }

    private func decode(_ data: UnsafeMutablePointer<UInt8>, _ size: Int32, onFrame: () throws -> Void) throws {
        packet.pointee.data = data
        packet.pointee.size = size
        defer { packet.pointee.data = nil; packet.pointee.size = 0 }
        let parsedFrames = parser.pointee.duration > 0 ? Int(parser.pointee.duration) : nominalFrames
        guard avcodec_send_packet(context, packet) >= 0 else {
            // EINVAL and INVALIDDATA reject this frame and leave the decoder usable for the next (#64).
            skip(frames: parsedFrames)
            return
        }
        var decodedAny = false
        while avcodec_receive_frame(context, frame) >= 0 {
            defer { av_frame_unref(frame) }
            decodedAny = true
            nominalFrames = Int(frame.pointee.nb_samples)
            try onFrame()
        }
        if !decodedAny { skip(frames: parsedFrames) }
    }

    private func skip(frames: Int) {
        inputFrames += Int64(frames)
        discontinuity = true
    }

    /// Converts the decoded frame into the block layout, or counts it as priming. On an FFmpegBuild that
    /// hands over the bed as coded (`foldInBed`), the heights come out of their bed channels first, so the
    /// renderer gets the samples FFmpegBuild 3.12.1's decoder gave it.
    private func takeFrame() throws {
        let frames = Int(frame.pointee.nb_samples)
        let offset = inputFrames
        inputFrames += Int64(frames)
        guard frames > 0 else { return }
        if priming > 0 {
            priming -= 1
            return
        }
        guard frame.pointee.sample_rate == Int32(ObjectAudioRendering.sampleRate) else {
            throw DecoderError(message: "\(frame.pointee.sample_rate) Hz frame")
        }
        // Each plane of the frame by its slot in `channels`.
        var planes = [UnsafeRawPointer?](repeating: nil, count: Self.channels.count)
        var layout = frame.pointee.ch_layout
        for index in 0..<Int(layout.nb_channels) {
            let channel = av_channel_layout_channel_from_index(&layout, UInt32(index))
            guard let slot = Self.channels.firstIndex(where: { $0.0 == channel }) else {
                throw DecoderError(message: "channel \(channel.rawValue) outside DTS:X's 7.1.4")
            }
            planes[slot] = frame.pointee.extended_data[index].map { UnsafeRawPointer($0) }
        }
        let format = AVSampleFormat(rawValue: frame.pointee.format)
        if isAlternatePresentation {
            // Its heights fold at other gains: it keeps its 7.1 bed as coded, as on FFmpegBuild 3.12.1.
            for slot in Self.heightSlots { planes[slot] = nil }
        } else if foldInBed, Self.heightSlots.allSatisfy({ planes[$0] != nil }) {
            removeFold(from: &planes, format: format, frames: frames)
        }
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: frames * Self.channels.count)
        samples.initialize(repeating: 0, count: frames * Self.channels.count)
        for slot in 0..<Self.channels.count {
            guard let source = planes[slot] else { continue }
            let target = samples + slot * frames
            switch format {
            case AV_SAMPLE_FMT_S32P:
                let input = source.assumingMemoryBound(to: Int32.self)
                for n in 0..<frames { target[n] = Float(input[n]) * (1.0 / 2_147_483_648.0) }
            case AV_SAMPLE_FMT_S16P:
                let input = source.assumingMemoryBound(to: Int16.self)
                for n in 0..<frames { target[n] = Float(input[n]) * (1.0 / 32_768.0) }
            case AV_SAMPLE_FMT_FLTP:
                target.update(from: source.assumingMemoryBound(to: Float.self), count: frames)
            default:
                samples.deallocate()
                throw DecoderError(message: "sample format \(frame.pointee.format)")
            }
        }
        if checksumsLeft > 0 {
            checksumsLeft -= 1
            logChecksum(planes, format: format, frames: frames, offset: offset)
        }
        pending.append(Pending(samples: samples, frameCount: frames, inputFrameOffset: offset,
                               isDiscontinuity: discontinuity))
        discontinuity = false
    }

    /// Points the four bed planes at copies with their heights taken out (`DTSXHeightFold`). The
    /// decoder's own planes are not written.
    private func removeFold(from planes: inout [UnsafeRawPointer?], format: AVSampleFormat, frames: Int) {
        guard format == AV_SAMPLE_FMT_S32P || format == AV_SAMPLE_FMT_S16P else { return }
        if foldScratchFrames < frames {
            foldScratch?.deallocate()
            foldScratch = UnsafeMutableRawPointer.allocate(
                byteCount: Self.foldBedSlots.count * frames * MemoryLayout<Int32>.stride,
                alignment: MemoryLayout<Int32>.alignment)
            foldScratchFrames = frames
        }
        guard let scratch = foldScratch else { return }
        for (pair, (bedSlot, heightSlot)) in zip(Self.foldBedSlots, Self.heightSlots).enumerated() {
            guard let bed = planes[bedSlot], let height = planes[heightSlot] else { continue }
            let copy = scratch + pair * frames * MemoryLayout<Int32>.stride
            if format == AV_SAMPLE_FMT_S32P {
                let out = copy.bindMemory(to: Int32.self, capacity: frames)
                out.update(from: bed.assumingMemoryBound(to: Int32.self), count: frames)
                DTSXHeightFold.removeFold(bed: out, height: height.assumingMemoryBound(to: Int32.self), count: frames)
            } else {
                let out = copy.bindMemory(to: Int16.self, capacity: frames)
                out.update(from: bed.assumingMemoryBound(to: Int16.self), count: frames)
                DTSXHeightFold.removeFold(bed: out, height: height.assumingMemoryBound(to: Int16.self), count: frames)
            }
            planes[bedSlot] = UnsafeRawPointer(copy)
        }
    }

    /// The first blocks of a load as FNV-1a checksums of what the renderer gets, so this decode can be
    /// checked sample for sample against a reference decode of the same track: every slot in `channels`
    /// order, each sample as a 32-bit integer (16-bit samples widened), a missing slot as zeros.
    private func logChecksum(_ planes: [UnsafeRawPointer?], format: AVSampleFormat, frames: Int, offset: Int64) {
        guard format == AV_SAMPLE_FMT_S32P || format == AV_SAMPLE_FMT_S16P else { return }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for slot in 0..<Self.channels.count {
            for n in 0..<frames {
                var value: UInt32 = 0
                if let plane = planes[slot] {
                    value = format == AV_SAMPLE_FMT_S32P
                        ? UInt32(bitPattern: plane.assumingMemoryBound(to: Int32.self)[n])
                        : UInt32(bitPattern: Int32(plane.assumingMemoryBound(to: Int16.self)[n]))
                }
                for byte in 0..<4 {
                    hash ^= UInt64((value >> UInt32(8 * byte)) & 0xff)
                    hash = hash &* 0x0000_0100_0000_01b3
                }
            }
        }
        EngineLog.emit(
            "[DTSXObjectAudioDecoder] checksum offset=\(offset) frames=\(frames) "
                + "fold=\(foldInBed ? "removed here" : "removed by FFmpeg") fnv=\(String(format: "%016llx", hash))",
            category: .session)
    }

    private func carries(_ channel: AVChannel) -> Bool {
        var layout = frame.pointee.ch_layout
        return av_channel_layout_index_from_channel(&layout, channel) >= 0
    }

    /// The presentation the decoder's last heights came from (`x_presentation`): 0 none yet, 1 the
    /// standard one, else the low byte of the alternate presentation's syncword. 1 on an FFmpegBuild
    /// before the option, which decodes the standard presentation's heights only.
    private var presentation: Int64 {
        var value: Int64 = 1
        return av_opt_get_int(context.pointee.priv_data, "x_presentation", 0, &value) >= 0 ? value : 1
    }

    /// Whether the last heights came from an alternate presentation, which this decoder does not render.
    private var isAlternatePresentation: Bool {
        foldInBed && presentation > 1
    }

    /// Why a decoded frame without heights is not rendered, from FFmpeg's profile.
    private var presentationText: String {
        if isAlternatePresentation {
            return "DTS:X in an alternate presentation (0x\(String(presentation, radix: 16))), which plays as its 7.1 bed"
        }
        switch context.pointee.profile {
        case AV_PROFILE_DTS_HD_MA_X_IMAX:
            return "DTS:X in a presentation with objects, which plays as its 7.1 bed"
        case AV_PROFILE_DTS_HD_MA_X:
            return "DTS:X whose heights did not decode"
        default:
            return "no DTS:X extension in the standard presentation, \(frame.pointee.ch_layout.nb_channels) channels"
        }
    }

    private func releaseLent() {
        lent?.deallocate()
        lent = nil
    }

    private func dropPending() {
        releaseLent()
        for block in pending { block.samples.deallocate() }
        pending.removeAll()
    }

    // MARK: - Mapping

    /// A channel's element: its speaker's position, playing at unity.
    static func state(for role: ObjectAudioRole) -> ObjectAudioElementState {
        if case .bed(let speaker) = role { return ObjectAudioElementState(position: speaker.position, gain: 1) }
        return ObjectAudioElementState(gain: 1)
    }
}
#endif
