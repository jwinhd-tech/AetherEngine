import Foundation

/// AE#514 round 2: the bytes of the media the session plays, keyed by presentation time on the source
/// axis, so the bitrate fields can be metered from what the playhead crossed rather than from what the
/// reader transferred.
///
/// The transfer counter and playback part ways on every route that reads ahead: VOD prefetches minutes
/// in front of the playhead, a seek discards a buffer and fetches it again, and a paused live session
/// keeps draining the origin into its DVR window (AE#443). A rate metered off that counter reported the
/// prefetch (35 Mbps for a 20 Mbps stream) and climbed without bound through a live pause.
///
/// The pump records every packet of the played video and audio streams as it hands them on, plus the
/// audio bridge's encoded output on the loopback route; the sampler reads the span the playhead crossed
/// since its last tick. Reading leaves the span in place. A skip back plays from what the reader already
/// delivered (AVPlayer's buffer, the segment cache, the software packet store), and nothing records that
/// again, so a ledger that dropped what it had read had nothing to meter until the playhead passed the
/// old spot. Thread-safe: the pump records on its read thread, the sampler reads on the main actor.
final class PlayedMediaLedger: @unchecked Sendable {

    enum Track: Int, CaseIterable {
        case video = 0
        case audio = 1
        /// The audio bridge's encoded output (FLAC, E-AC-3, or the object renderer's APAC), on the same
        /// axis. Metered on its own for `audioBridgeBitrateMbps`, never counted in the media bitrate.
        case bridgedAudio = 2
    }

    /// A packet this far behind the newest one on its track is a re-read (a seek replaying a range the
    /// reader already delivered), not B-frame reorder, which stays well under a second.
    static let rereadThresholdSeconds: Double = 2.0

    /// Packets stay one by one only while they are within the re-read threshold of their track's newest
    /// packet, where a duplicate delivery or a reordered B-frame can still arrive. Older ones are summed
    /// into spans this wide. That is all a 1 Hz meter needs, and it keeps a TrueHD track (about 1,200
    /// packets a second) at 8 entries a second: one entry per packet filled a quarter-million-entry cap
    /// within four minutes of read-ahead, and every span read after that went unmetered.
    static let bucketSeconds: Double = 0.125

    /// Spans held across all tracks: several hours of read-ahead and of history behind the playhead. Past
    /// it the spans furthest behind the playhead go first; with nothing behind it, new spans go
    /// unrecorded and read as unmeasured later rather than as a lower rate.
    static let maxBuckets = 524_288

    /// Timestamps past this many seconds are corrupt, and would overflow a span index.
    private static let maxSeconds: Double = 1e12

    private struct Entry {
        let pts: Double
        var bytes: Int
    }

    private struct Bucket {
        let index: Int
        var bytes: Int64
    }

    private struct TrackStore {
        /// Spans older than the re-read threshold, by `index`, ascending.
        var buckets: [Bucket] = []
        /// Packets within the threshold of `newest`, by pts, ascending, from `head` on. Entries before
        /// `head` have been summed into `buckets` and wait to be compacted away.
        var recent: [Entry] = []
        var head = 0
        var newest: Double?
    }

    private let lock = NSLock()
    private var stores = Array(repeating: TrackStore(), count: Track.allCases.count)
    private var bucketCount = 0
    /// Where the meter last read, on this ledger's axis: what eviction keeps around.
    private var playhead: Double?
    private let bucketCapacity: Int

    init(maxBuckets: Int = PlayedMediaLedger.maxBuckets) {
        bucketCapacity = max(1, maxBuckets)
    }

    /// Records one played packet. `pts` is in seconds on the source axis, the axis the playhead the
    /// sampler reads with is on.
    func record(_ track: Track, pts: Double, bytes: Int) {
        guard pts.isFinite, abs(pts) < Self.maxSeconds, bytes > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if bucketCount >= bucketCapacity { evictBehindPlayheadLocked() }

        var store = stores[track.rawValue]
        stores[track.rawValue] = TrackStore()
        defer { stores[track.rawValue] = store }

        if let newest = store.newest, pts < newest - Self.rereadThresholdSeconds {
            // A re-read: everything from here on is delivered again, and may differ (another audio track).
            cutLocked(&store, from: pts)
        }
        var index = store.recent.count
        while index > store.head, store.recent[index - 1].pts > pts { index -= 1 }
        if index > store.head, store.recent[index - 1].pts == pts {
            store.recent[index - 1].bytes = bytes
            return
        }
        store.recent.insert(Entry(pts: pts, bytes: bytes), at: index)
        store.newest = max(store.newest ?? pts, pts)
        foldLocked(&store)
    }

    /// Bytes of `tracks` presented in `[from, to)`. Reading changes nothing, so the playhead can cross the
    /// same span again after a skip back. A summed span counts where it starts, so consecutive reads count
    /// each one once.
    func bytes(from: Double, to: Double, tracks: Set<Track> = [.video, .audio]) -> Int64 {
        guard from.isFinite, to.isFinite, from < to,
              abs(from) < Self.maxSeconds, abs(to) < Self.maxSeconds else { return 0 }
        let startBucket = Int((from / Self.bucketSeconds).rounded(.up))
        let endBucket = Int((to / Self.bucketSeconds).rounded(.up))
        lock.lock()
        defer { lock.unlock() }
        var total: Int64 = 0
        for track in tracks {
            let store = stores[track.rawValue]
            var b = Self.firstBucket(store.buckets, atOrAfter: startBucket)
            while b < store.buckets.count, store.buckets[b].index < endBucket {
                total += store.buckets[b].bytes
                b += 1
            }
            var r = Self.firstEntry(store.recent, from: store.head, atOrAfter: from)
            while r < store.recent.count, store.recent[r].pts < to {
                total += Int64(store.recent[r].bytes)
                r += 1
            }
        }
        return total
    }

    /// The meter's playhead, so eviction keeps what is around it.
    func notePlayhead(_ seconds: Double) {
        guard seconds.isFinite, abs(seconds) < Self.maxSeconds else { return }
        lock.lock()
        defer { lock.unlock() }
        playhead = seconds
    }

    /// Packets held one by one plus summed spans, across all tracks.
    var entryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return bucketCount + stores.reduce(0) { $0 + $1.recent.count - $1.head }
    }

    // MARK: - Under the lock

    private func cutLocked(_ store: inout TrackStore, from pts: Double) {
        let firstCut = Self.firstEntry(store.recent, from: store.head, atOrAfter: pts)
        store.recent.removeSubrange(firstCut...)
        let firstCutBucket = Self.firstBucket(store.buckets, atOrAfter: Self.bucketIndex(pts))
        bucketCount -= store.buckets.count - firstCutBucket
        store.buckets.removeSubrange(firstCutBucket...)
        store.newest = store.recent.count > store.head ? store.recent.last?.pts : nil
    }

    /// Sums every packet older than the re-read threshold into its span.
    private func foldLocked(_ store: inout TrackStore) {
        guard let newest = store.newest else { return }
        let horizon = newest - Self.rereadThresholdSeconds
        while store.head < store.recent.count, store.recent[store.head].pts < horizon {
            let entry = store.recent[store.head]
            store.head += 1
            addLocked(&store, index: Self.bucketIndex(entry.pts), bytes: Int64(entry.bytes))
        }
        if store.head >= 4_096, store.head * 2 >= store.recent.count {
            store.recent.removeFirst(store.head)
            store.head = 0
        }
    }

    private func addLocked(_ store: inout TrackStore, index: Int, bytes: Int64) {
        // Folding runs in pts order, so a span lands on or after the last one; the search is a safety net.
        var at = store.buckets.count
        if let last = store.buckets.last, last.index >= index {
            at = Self.firstBucket(store.buckets, atOrAfter: index)
        }
        if at < store.buckets.count, store.buckets[at].index == index {
            store.buckets[at].bytes += bytes
            return
        }
        guard bucketCount < bucketCapacity else { return }
        store.buckets.insert(Bucket(index: index, bytes: bytes), at: at)
        bucketCount += 1
    }

    /// Frees an eighth of the cap from the spans furthest behind the playhead, oldest first and in
    /// proportion to what each track holds there. Nothing behind the playhead, nothing freed.
    private func evictBehindPlayheadLocked() {
        guard let playhead else { return }
        let playheadBucket = Self.bucketIndex(playhead)
        let behind = stores.map { Self.firstBucket($0.buckets, atOrAfter: playheadBucket) }
        let totalBehind = behind.reduce(0, +)
        guard totalBehind > 0 else { return }
        let target = min(totalBehind, max(1, bucketCapacity / 8))
        for track in stores.indices where behind[track] > 0 {
            let share = min(behind[track],
                            Int((Double(behind[track]) * Double(target) / Double(totalBehind)).rounded(.up)))
            stores[track].buckets.removeFirst(share)
            bucketCount -= share
        }
    }

    private static func bucketIndex(_ pts: Double) -> Int {
        Int((pts / bucketSeconds).rounded(.down))
    }

    private static func firstBucket(_ buckets: [Bucket], atOrAfter index: Int) -> Int {
        var low = 0, high = buckets.count
        while low < high {
            let mid = (low + high) / 2
            if buckets[mid].index < index { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private static func firstEntry(_ entries: [Entry], from start: Int, atOrAfter pts: Double) -> Int {
        var low = start, high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].pts < pts { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

/// AE#514 round 2: a bitrate over the media the playhead crossed. Advanced once per sampler tick with the
/// playhead on the ledger's axis. The sampler runs two: the played video and audio for both bitrate
/// fields, and the bridge's encoded output for `audioBridgeBitrateMbps`.
///
/// A step forward no larger than playback could have covered in the tick is charged: its bytes from the
/// ledger, its media seconds as the divisor. Anything else is a seek or a jump and charges nothing, and a
/// paused playhead does not move, so both values stand still through a pause on every route, live
/// included. A step whose span the ledger holds no bytes for is left out of both values: an unmeasured span
/// is a gap, never a zero.
struct PlayedBitrateMeter {

    /// Fastest playback the charge accepts, as media seconds per wall second, plus a fixed slack for
    /// tick jitter. Past that the playhead jumped. A step back no larger than the slack is jitter too.
    static let maxRate: Double = 4.0
    static let stepSlackSeconds: Double = 0.5

    /// Steps of playback the instant value covers, about the last ten seconds.
    static let windowTicks = 10

    /// The ledger tracks this meter charges.
    let tracks: Set<PlayedMediaLedger.Track>

    /// One step of playback. `bytes` is nil for a step the ledger held nothing for, so a long
    /// unmeasured stretch ages the instant value out instead of holding it.
    private struct Step {
        let bytes: Int64?
        let seconds: Double
    }

    private var lastPlayhead: Double?
    /// The last `windowTicks` steps of playback.
    private var window: [Step] = []
    /// A jump happened and the window still describes where the playhead was before it: the first
    /// measured step after the landing replaces it.
    private var restartsWindow = false
    private(set) var lifetimeBytes: Int64 = 0
    private(set) var lifetimeSeconds: Double = 0

    init(tracks: Set<PlayedMediaLedger.Track> = [.video, .audio]) {
        self.tracks = tracks
    }

    mutating func advance(to playhead: Double?, wallSeconds: Double, ledger: PlayedMediaLedger) {
        guard let playhead, playhead.isFinite else { return }
        ledger.notePlayhead(playhead)
        defer { lastPlayhead = playhead }
        guard let last = lastPlayhead else { return }
        let step = playhead - last
        // Standing still (a pause), or a nudge back of the size an axis correction makes.
        guard step > 0 || step < -Self.stepSlackSeconds else { return }
        guard step > 0, step <= max(0, wallSeconds) * Self.maxRate + Self.stepSlackSeconds else {
            // A seek: nothing was played across it, and the instant value moves to the landing.
            restartsWindow = true
            return
        }
        let bytes = ledger.bytes(from: last, to: playhead, tracks: tracks)
        guard bytes > 0 else {
            appendToWindow(Step(bytes: nil, seconds: step))
            return
        }
        if restartsWindow {
            window.removeAll()
            restartsWindow = false
        }
        appendToWindow(Step(bytes: bytes, seconds: step))
        lifetimeBytes += bytes
        lifetimeSeconds += step
    }

    private mutating func appendToWindow(_ step: Step) {
        window.append(step)
        if window.count > Self.windowTicks { window.removeFirst(window.count - Self.windowTicks) }
    }

    /// Mean rate of the measured steps among the last `windowTicks`. nil when none of them was measured.
    var instantMbps: Double? {
        var bytes: Int64 = 0
        var seconds = 0.0
        for step in window {
            guard let stepBytes = step.bytes else { continue }
            bytes += stepBytes
            seconds += step.seconds
        }
        return Self.mbps(bytes: bytes, seconds: seconds)
    }

    /// Mean rate of everything played this session. nil before the first charged tick.
    var averageMbps: Double? { Self.mbps(bytes: lifetimeBytes, seconds: lifetimeSeconds) }

    private static func mbps(bytes: Int64, seconds: Double) -> Double? {
        guard seconds > 0, bytes > 0 else { return nil }
        return Double(bytes) * 8.0 / seconds / 1_000_000.0
    }
}
