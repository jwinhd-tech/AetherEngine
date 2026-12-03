import Foundation
import Testing
@testable import AetherEngine

/// The bitrate meters read what the playhead crosses, wherever it goes. A skip back plays from what the
/// reader already delivered (AVPlayer's buffer, the segment cache, the software packet store), and nothing
/// records that again. When reading a span dropped it from the ledger, both bitrate fields held their last
/// value until the playhead passed the old spot, and a jump forward dropped everything it skipped. The
/// audio bridge's rate was the encoder's pace, not the track's: many times the rate during read-ahead and 0
/// while the producer was parked.
struct BitrateMetersFollowThePlayheadTests {

    /// 20 Mbps over a 25 fps video track and a ~47 Hz audio track, recorded as a pump would.
    private static let videoBytesPerSecond = 2_400_000
    private static let audioBytesPerSecond = 100_000
    private static let mbps = Double(videoBytesPerSecond + audioBytesPerSecond) * 8 / 1_000_000

    private static func feed(_ ledger: PlayedMediaLedger, from start: Double, to end: Double, scale: Int = 1) {
        var pts = start
        while pts < end - 1e-9 {
            ledger.record(.video, pts: pts, bytes: scale * videoBytesPerSecond / 25)
            pts += 1.0 / 25
        }
        pts = start
        while pts < end - 1e-9 {
            ledger.record(.audio, pts: pts, bytes: scale * audioBytesPerSecond * 1024 / 48_000)
            pts += 1024.0 / 48_000
        }
    }

    @discardableResult
    private static func play(_ meter: inout PlayedBitrateMeter, _ ledger: PlayedMediaLedger,
                             from start: Double, seconds: Int) -> Double {
        var playhead = start
        for _ in 0..<seconds {
            playhead += 1
            meter.advance(to: playhead, wallSeconds: 1, ledger: ledger)
        }
        return playhead
    }

    private static func near(_ value: Double?, _ expected: Double, tolerance: Double = 0.05) -> Bool {
        guard let value else { return false }
        return abs(value - expected) <= tolerance * expected
    }

    // MARK: - Seeks into what was already delivered

    @Test("AE#514: a skip back into media the reader already delivered is metered again")
    func skipBackIsMetered() {
        let ledger = PlayedMediaLedger()
        Self.feed(ledger, from: 0, to: 240)
        var meter = PlayedBitrateMeter()
        meter.advance(to: 0, wallSeconds: 0, ledger: ledger)
        Self.play(&meter, ledger, from: 0, seconds: 60)

        // Back to 30 with nothing fed again: AVPlayer's buffer or the segment cache plays it.
        meter.advance(to: 30, wallSeconds: 1, ledger: ledger)
        Self.play(&meter, ledger, from: 30, seconds: 20)

        #expect(abs(meter.lifetimeSeconds - 80) < 1e-6)
        #expect(Self.near(meter.instantMbps, Self.mbps))
    }

    @Test("AE#514: a span a skip forward jumped over is metered when a skip back plays it")
    func skippedSpanIsMeteredLater() {
        let ledger = PlayedMediaLedger()
        Self.feed(ledger, from: 0, to: 600)
        var meter = PlayedBitrateMeter()
        meter.advance(to: 0, wallSeconds: 0, ledger: ledger)
        Self.play(&meter, ledger, from: 0, seconds: 20)
        meter.advance(to: 300, wallSeconds: 1, ledger: ledger)
        Self.play(&meter, ledger, from: 300, seconds: 10)
        meter.advance(to: 100, wallSeconds: 1, ledger: ledger)
        Self.play(&meter, ledger, from: 100, seconds: 20)

        #expect(abs(meter.lifetimeSeconds - 50) < 1e-6)
        #expect(Self.near(meter.instantMbps, Self.mbps))
    }

    @Test("AE#514: after a seek the instant value holds until the landing is measured, then reads the landing")
    func seekMovesTheInstantValueToTheLanding() {
        let ledger = PlayedMediaLedger()
        Self.feed(ledger, from: 0, to: 100)
        Self.feed(ledger, from: 100, to: 200, scale: 2)
        var meter = PlayedBitrateMeter()
        meter.advance(to: 0, wallSeconds: 0, ledger: ledger)
        Self.play(&meter, ledger, from: 0, seconds: 30)
        let before = meter.instantMbps

        meter.advance(to: 150, wallSeconds: 1, ledger: ledger)
        #expect(meter.instantMbps == before, "no row should blink out while the seek lands")

        Self.play(&meter, ledger, from: 150, seconds: 1)
        #expect(Self.near(meter.instantMbps, Self.mbps * 2), "one measured second at the landing, not a blend")
    }

    @Test("AE#514: a stretch of playback the ledger holds nothing for ages the instant value out")
    func unmeasuredPlaybackAgesOut() {
        let ledger = PlayedMediaLedger()
        Self.feed(ledger, from: 0, to: 30)
        var meter = PlayedBitrateMeter()
        meter.advance(to: 0, wallSeconds: 0, ledger: ledger)
        Self.play(&meter, ledger, from: 0, seconds: 30)
        let average = meter.averageMbps

        Self.play(&meter, ledger, from: 30, seconds: PlayedBitrateMeter.windowTicks - 1)
        #expect(Self.near(meter.instantMbps, Self.mbps))
        Self.play(&meter, ledger, from: 30 + Double(PlayedBitrateMeter.windowTicks - 1), seconds: 1)
        #expect(meter.instantMbps == nil, "a gap, not the last value held forever")
        #expect(meter.averageMbps == average)
    }

    @Test("AE#514: a nudge back the size of an axis correction is not a seek")
    func smallStepBackIsJitter() {
        let ledger = PlayedMediaLedger()
        Self.feed(ledger, from: 0, to: 60)
        var meter = PlayedBitrateMeter()
        meter.advance(to: 0, wallSeconds: 0, ledger: ledger)
        Self.play(&meter, ledger, from: 0, seconds: 20)
        let seconds = meter.lifetimeSeconds

        meter.advance(to: 19.8, wallSeconds: 1, ledger: ledger)
        #expect(meter.lifetimeSeconds == seconds)
        meter.advance(to: 20.8, wallSeconds: 1, ledger: ledger)
        #expect(abs(meter.lifetimeSeconds - (seconds + 1)) < 1e-6)
    }

    // MARK: - Holding a whole session

    @Test("AE#514: a TrueHD-rate track is held as spans, so its read-ahead fits")
    func highPacketRateTrackStaysSmall() {
        let ledger = PlayedMediaLedger()
        var pts = 0.0
        while pts < 60 - 1e-9 {
            ledger.record(.audio, pts: pts, bytes: 40)
            pts += 1.0 / 1_200
        }
        // 72,000 packets: one entry each would be 72,000; spans of 1/8 s are 8 a second.
        #expect(ledger.entryCount < 3_000)
        #expect(ledger.bytes(from: 10, to: 20, tracks: [.audio]) == 40 * 1_200 * 10)
    }

    @Test("AE#514: a full ledger frees the spans furthest behind the playhead")
    func fullLedgerEvictsBehindThePlayhead() {
        let ledger = PlayedMediaLedger(maxBuckets: 800)
        var pts = 0.0
        while pts < 90 - 1e-9 {
            ledger.record(.video, pts: pts, bytes: 1_000)
            pts += 1.0 / 8
        }
        ledger.notePlayhead(80)
        while pts < 150 - 1e-9 {
            ledger.record(.video, pts: pts, bytes: 1_000)
            pts += 1.0 / 8
        }
        #expect(ledger.bytes(from: 0, to: 10, tracks: [.video]) == 0)
        #expect(ledger.bytes(from: 75, to: 80, tracks: [.video]) == 5 * 8 * 1_000)
        #expect(ledger.bytes(from: 140, to: 145, tracks: [.video]) == 5 * 8 * 1_000)
    }

    @Test("AE#514: with nothing behind the playhead, a full ledger leaves new spans unrecorded")
    func fullLedgerAheadDropsNewSpans() {
        let ledger = PlayedMediaLedger(maxBuckets: 80)
        ledger.notePlayhead(0)
        var pts = 0.0
        while pts < 30 - 1e-9 {
            ledger.record(.video, pts: pts, bytes: 1_000)
            pts += 1.0 / 8
        }
        #expect(ledger.bytes(from: 0, to: 5, tracks: [.video]) == 5 * 8 * 1_000)
        #expect(ledger.bytes(from: 20, to: 25, tracks: [.video]) == 0)
    }

    // MARK: - The audio bridge

    @Test("AE#514: the bridge's output is metered along the playhead and kept out of the media bitrate")
    func bridgedAudioFollowsThePlayhead() {
        let ledger = PlayedMediaLedger()
        Self.feed(ledger, from: 0, to: 600)
        // About 2.8 Mbps of FLAC in 4,096-sample frames, all encoded ahead, as a producer reading ahead does.
        let frameBytes = 30_000
        let frameSeconds = 4_096.0 / 48_000
        var pts = 0.0
        while pts < 600 - 1e-9 {
            ledger.record(.bridgedAudio, pts: pts, bytes: frameBytes)
            pts += frameSeconds
        }
        let bridgeMbps = Double(frameBytes) * 8 / frameSeconds / 1_000_000

        var media = PlayedBitrateMeter()
        var bridge = PlayedBitrateMeter(tracks: [.bridgedAudio])
        media.advance(to: 0, wallSeconds: 0, ledger: ledger)
        bridge.advance(to: 0, wallSeconds: 0, ledger: ledger)
        var playhead = 0.0
        for _ in 0..<20 {
            playhead += 1
            media.advance(to: playhead, wallSeconds: 1, ledger: ledger)
            bridge.advance(to: playhead, wallSeconds: 1, ledger: ledger)
        }
        #expect(Self.near(bridge.instantMbps, bridgeMbps))
        #expect(Self.near(media.instantMbps, Self.mbps))

        // Back to 5: nothing is encoded again, the reading carries on.
        media.advance(to: 5, wallSeconds: 1, ledger: ledger)
        bridge.advance(to: 5, wallSeconds: 1, ledger: ledger)
        Self.play(&bridge, ledger, from: 5, seconds: 10)
        #expect(Self.near(bridge.instantMbps, bridgeMbps))
    }
}
