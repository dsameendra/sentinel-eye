// What one playback pane holds for one recorder session (U-40): the encoded footage, the decode worker and the
// feed state. A reopen replaces the whole `PaneSession`, so late events and decodes cannot reach the new one.
import Foundation
import SentinelCore

/// Encoded frames in arrival order. Indexes are absolute: dropping old footage does not move them.
struct FrameHistory {
    struct Unit {
        let frame: PlaybackFrame
        /// The segment the frame arrived under: its label and codec, not those of a later one.
        let segment: PlaybackSegment?
        let bytesThrough: Int
    }

    private var units: [Unit] = []
    private(set) var base = 0
    /// Ascending times of the frames that are newer than all before them. A recorder that restarts from a
    /// keyframe repeats older ones: they are decoded for what follows but never shown, so the picture cannot
    /// jump back.
    private(set) var times: [Double] = []
    /// The arrival index of each entry of `times`.
    private(set) var indexes: [Int] = []
    private var total = 0
    private var dropped = 0

    var end: Int { base + units.count }
    var count: Int { units.count }
    var bytes: Int { total - dropped }

    subscript(index: Int) -> Unit { units[index - base] }

    mutating func append(_ frame: PlaybackFrame, segment: PlaybackSegment?) {
        total += frame.accessUnit.count
        if frame.time > (times.last ?? -.infinity) + MasterClock.shownNewestTolerance {
            times.append(frame.time)
            indexes.append(end)
        }
        units.append(Unit(frame: frame, segment: segment, bytesThrough: total))
    }

    func bytesAhead(of index: Int) -> Int { total - self[index].bytesThrough }

    /// The keyframe at or before `index`, from which decoding can reach it.
    func keyframe(atOrBefore index: Int) -> Int? {
        var i = min(index, end - 1)
        while i >= base {
            if self[i].frame.isKeyframe { return i }
            i -= 1
        }
        return nil
    }

    /// The newest keyframe recorded at or before `time`, no later than `index`.
    func keyframe(recordedBy time: Double, upTo index: Int) -> Int? {
        var found: Int?
        var i = base + 1
        while i <= min(index, end - 1), self[i].frame.time <= time {
            if self[i].frame.isKeyframe { found = i }
            i += 1
        }
        return found
    }

    mutating func drop(before cut: Int) {
        guard cut > base, cut <= end else { return }
        dropped = self[cut - 1].bytesThrough
        units.removeFirst(cut - base)
        base = cut
        let gone = indexes.prefix { $0 < cut }.count
        times.removeFirst(gone)
        indexes.removeFirst(gone)
    }
}

/// Decodes one session's frames in order on its own queue, off the main actor. One batch at a time.
final class PaneDecodeWorker: @unchecked Sendable {
    /// The real decoder trims the store around the frame it has just decoded, which is ahead of the frame on
    /// screen, so the step-back window here is the whole cap.
    let store: PaneStore
    private let queue = DispatchQueue(label: "com.sentineleye.playback.decode", qos: .userInitiated)
    private let lock = NSLock()
    private var _busy = false
    private var _cancelled = false
    /// Frames handed to the decoder that gave no picture: lost, waiting for a keyframe, or silently dropped.
    private var _blank: Set<Double> = []
    private var _failedKeyframes = 0
    private var _madePicture: Bool
    private var needsKeyframe = true   // touched on `queue` only

    init(pane: Int, madePicture: Bool) {
        _madePicture = madePicture
        store = PaneStore(paneID: pane, stepBackWindow: PaneStoreConstants.maxDecodedFrames)
    }

    var isBusy: Bool { lock.withLock { _busy } }
    var madePicture: Bool { lock.withLock { _madePicture } }
    /// Decoding the same frame again would give nothing either.
    func isBlank(_ time: Double) -> Bool { lock.withLock { _blank.contains(time) } }

    /// Nothing is going to come of this stream: several keyframes in a row failed, or the first one did and there
    /// is no picture to fall back on.
    var hasGivenUp: Bool {
        lock.withLock { _failedKeyframes >= 5 || (!_madePicture && _failedKeyframes > 0 && _blank.count > 5) }
    }

    func has(_ time: Double) -> Bool { store.decodedTimes.contains { abs($0 - time) < 1e-4 } }

    func cancel() { lock.withLock { _cancelled = true } }

    /// `restart`: decoding goes back to a keyframe (the first of `frames`), so decoder and records start afresh.
    func submit(_ frames: [PlaybackFrame], to decoder: any PaneDecoderProtocol, restart: Bool) {
        lock.withLock { _busy = true }
        queue.async { [self] in
            defer { lock.withLock { _busy = false } }
            if restart {
                decoder.reset()
                store.reset(forSeek: frames.first?.time ?? 0)
                needsKeyframe = true
                lock.withLock { _blank.removeAll() }
            }
            for frame in frames {
                if lock.withLock({ _cancelled }) { return }
                if needsKeyframe && !frame.isKeyframe {
                    lock.withLock { _ = _blank.insert(frame.time) }
                    continue
                }
                needsKeyframe = false
                let evicted = store.stats.evictedDecodedFrames
                var made = false
                do {
                    try decoder.decode(frame, into: store)
                    made = has(frame.time) || store.stats.evictedDecodedFrames > evicted
                } catch {
                    needsKeyframe = true   // nothing after a lost frame decodes until the next keyframe
                }
                lock.withLock {
                    if made {
                        _blank.remove(frame.time)
                        _madePicture = true
                        _failedKeyframes = 0
                    } else {
                        _blank.insert(frame.time)
                        if frame.isKeyframe { _failedKeyframes += 1 }
                    }
                }
            }
        }
    }
}

/// One connection to the recorder and everything that came out of it.
@MainActor
final class PaneSession {
    let connection: PlaybackConnection
    let worker: PaneDecodeWorker
    var reader: Task<Void, Never>?
    var history = FrameHistory()
    var segment: PlaybackSegment?
    /// The feed has finished: nothing more will arrive.
    var ended = false
    /// What was last asked of the server.
    var feed: FeedPlan.State
    var refusedScale: String?
    var refusedAt = 0.0

    var decoder: (any PaneDecoderProtocol)?
    var codec: PaneCodec?
    /// Arrival index of the next frame to decode.
    var cursor = 0
    /// The shown frame decoding went back for; still missing afterwards, it is given up as undecodable.
    var restartedFor: Double?
    var undecodable: Double?

    init(connection: PlaybackConnection, pane: Int, scale: String, madePicture: Bool) {
        self.connection = connection
        self.worker = PaneDecodeWorker(pane: pane, madePicture: madePicture)
        self.feed = FeedPlan.State(hold: false, scale: scale)
    }

    func close() {
        reader?.cancel()
        worker.cancel()
        connection.close()
    }

    deinit { connection.close() }
}
