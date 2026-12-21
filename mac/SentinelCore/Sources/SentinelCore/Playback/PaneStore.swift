// Bounded, non-blocking per-pane playback frame store and registry for U-39 (AC-417, AC-419, F-075).
import Foundation

public enum PaneStoreConstants {
    public static let maxDecodedFrames: Int = 48
    public static let stepBackWindow: Int = 8
    public static let targetRefreshHz: Double = 60.0
    public static let tickIntervalSeconds: Double = 1.0 / 60.0
}

public struct PaneStoreStats: Equatable, Sendable {
    public var acceptedFrames: Int
    public var evictedDecodedFrames: Int
    public var droppedEncodedFrames: Int
    public var bufferedEncodedBytes: Int
    public var keyframeCount: Int
    public var lastSequence: UInt64

    public init(
        acceptedFrames: Int = 0,
        evictedDecodedFrames: Int = 0,
        droppedEncodedFrames: Int = 0,
        bufferedEncodedBytes: Int = 0,
        keyframeCount: Int = 0,
        lastSequence: UInt64 = 0
    ) {
        self.acceptedFrames = acceptedFrames
        self.evictedDecodedFrames = evictedDecodedFrames
        self.droppedEncodedFrames = droppedEncodedFrames
        self.bufferedEncodedBytes = bufferedEncodedBytes
        self.keyframeCount = keyframeCount
        self.lastSequence = lastSequence
    }
}

public struct DecodedFrameRecord: Equatable, Sendable {
    public let sequence: UInt64
    public let time: Double
    public let isKeyframe: Bool
    public let parameterSetGeneration: Int

    public init(
        sequence: UInt64,
        time: Double,
        isKeyframe: Bool,
        parameterSetGeneration: Int = 0
    ) {
        self.sequence = sequence
        self.time = time
        self.isKeyframe = isKeyframe
        self.parameterSetGeneration = parameterSetGeneration
    }
}

/// Thread-safe, non-blocking per-pane store holding a bounded encoded FIFO and a decoded ring buffer.
public final class PaneStore: @unchecked Sendable {
    public let paneID: Int
    public let maxEncodedBytes: Int
    public let maxDecodedFrames: Int
    public let stepBackWindow: Int

    private let lock = NSLock()
    private var encodedQueue: [PlaybackFrame] = []
    private var encodedHead: Int = 0
    private var encodedBytes: Int = 0
    private var encodedKeyframes: Int = 0
    private var decoded: [DecodedFrameRecord] = []
    private var ended: Bool = false
    private var off: Bool = false
    private var _seekGeneration: Int = 0
    private var _stats = PaneStoreStats()

    public init(
        paneID: Int,
        maxEncodedBytes: Int = FeedConstants.maxBytes,
        maxDecodedFrames: Int = PaneStoreConstants.maxDecodedFrames,
        stepBackWindow: Int = PaneStoreConstants.stepBackWindow
    ) {
        self.paneID = paneID
        self.maxEncodedBytes = max(0, maxEncodedBytes)
        self.maxDecodedFrames = max(0, maxDecodedFrames)
        self.stepBackWindow = max(0, stepBackWindow)
    }

    /// Enqueues an encoded frame from the receive loop. Never blocks.
    /// Assigns a monotonically increasing sequence number starting at 1.
    /// If adding the frame exceeds `maxEncodedBytes`, evicts the oldest complete GOP(s)
    /// so remaining encoded frames always begin on a keyframe when possible, and increments
    /// `stats.droppedEncodedFrames` for every evicted frame.
    @discardableResult
    public func enqueue(_ frame: PlaybackFrame) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        _stats.lastSequence &+= 1
        _stats.acceptedFrames += 1

        encodedQueue.append(frame)
        encodedBytes += frame.accessUnit.count
        if frame.isKeyframe {
            encodedKeyframes += 1
        }

        evictEncodedIfNeededLocked()
        compactEncodedIfNeededLocked()
        syncEncodedStatsLocked()
        return true
    }

    /// Pops the oldest encoded frame in FIFO order, or `nil` if empty.
    public func dequeueEncoded() -> PlaybackFrame? {
        lock.lock()
        defer { lock.unlock() }

        guard encodedHead < encodedQueue.count else { return nil }
        let frame = encodedQueue[encodedHead]
        encodedHead += 1
        encodedBytes -= frame.accessUnit.count
        if frame.isKeyframe {
            encodedKeyframes -= 1
        }

        compactEncodedIfNeededLocked()
        syncEncodedStatsLocked()
        return frame
    }

    /// Current count of buffered encoded frames.
    public var encodedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return encodedQueue.count - encodedHead
    }

    /// Records a decoded frame metadata entry in ascending `time` order.
    /// Never blocks. Enforces `maxDecodedFrames` and increments `stats.evictedDecodedFrames`.
    public func recordDecoded(_ record: DecodedFrameRecord) {
        lock.lock()
        defer { lock.unlock() }

        if let last = decoded.last, last.time <= record.time {
            decoded.append(record)
        } else {
            let idx = insertionIndexLocked(for: record.time)
            decoded.insert(record, at: idx)
        }

        if decoded.count > maxDecodedFrames {
            let overflow = decoded.count - maxDecodedFrames
            decoded.removeFirst(overflow)
            _stats.evictedDecodedFrames += overflow
        }
    }

    /// Trims decoded frames relative to master time `t` using `MasterClock.trimDecoded` rules:
    /// keeps at most `stepBackWindow` frames before the shown frame at `t` and at most
    /// `maxDecodedFrames` total. Returns evicted records and increments `stats.evictedDecodedFrames`.
    @discardableResult
    public func trimDecoded(at t: Double) -> [DecodedFrameRecord] {
        lock.lock()
        defer { lock.unlock() }

        guard !decoded.isEmpty else { return [] }
        let times = decoded.map(\.time)
        let evictIndexes = MasterClock.trimDecoded(times, t, stepBackWindow, maxDecodedFrames)

        var evicted: [DecodedFrameRecord] = []
        if !evictIndexes.isEmpty {
            let evictSet = Set(evictIndexes)
            var kept: [DecodedFrameRecord] = []
            kept.reserveCapacity(decoded.count - evictIndexes.count)
            evicted.reserveCapacity(evictIndexes.count)
            for (idx, record) in decoded.enumerated() {
                if evictSet.contains(idx) {
                    evicted.append(record)
                } else {
                    kept.append(record)
                }
            }
            decoded = kept
        }

        // Guarantee hard decoded-frame cap even if the retained window spans more than maxDecodedFrames.
        if decoded.count > maxDecodedFrames {
            let overflow = decoded.count - maxDecodedFrames
            evicted.append(contentsOf: decoded.prefix(overflow))
            decoded.removeFirst(overflow)
        }

        _stats.evictedDecodedFrames += evicted.count
        return evicted
    }

    /// Retained decoded frames sorted ascending by `time`.
    public var decodedFrames: [DecodedFrameRecord] {
        lock.lock()
        defer { lock.unlock() }
        return decoded
    }

    /// Sorted timestamps of retained decoded frames.
    public var decodedTimes: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return decoded.map(\.time)
    }

    /// Decoded frame to display at master time `t` using `MasterClock.shownIndex(_:_:)`.
    public func frame(at t: Double) -> DecodedFrameRecord? {
        lock.lock()
        defer { lock.unlock() }
        guard !decoded.isEmpty else { return nil }
        let idx = MasterClock.shownIndex(decoded.map(\.time), t)
        return idx >= 0 && idx < decoded.count ? decoded[idx] : nil
    }

    /// Total encoded bytes buffered with `frame.time > t` (for FeedPlan ahead-of-T budget).
    public func aheadBytes(after t: Double) -> Int {
        lock.lock()
        defer { lock.unlock() }
        var total = 0
        if encodedHead < encodedQueue.count {
            for idx in encodedHead..<encodedQueue.count {
                let frame = encodedQueue[idx]
                if frame.time > t {
                    total += frame.accessUnit.count
                }
            }
        }
        return total
    }

    /// Marks this pane's current segment as ended.
    public func markEnded() {
        lock.lock()
        defer { lock.unlock() }
        ended = true
    }

    /// Marks this pane as off (disabled) or active.
    public func setOff(_ off: Bool) {
        lock.lock()
        defer { lock.unlock() }
        self.off = off
    }

    /// Builds a `PaneStateInput` snapshot for `MasterClock.paneState(_:_:)`.
    public func paneStateInput(at t: Double) -> PaneStateInput {
        lock.lock()
        defer { lock.unlock() }

        let activeEncoded = encodedHead < encodedQueue.count ? encodedQueue[encodedHead...] : encodedQueue[encodedQueue.endIndex...]
        let encFirst = activeEncoded.first?.time
        let encNewest = activeEncoded.last?.time
        let decFirst = decoded.first?.time
        let decNewest = decoded.last?.time

        let first: Double? = switch (encFirst, decFirst) {
        case let (a?, b?): min(a, b)
        case let (a?, nil): a
        case let (nil, b?): b
        case (nil, nil): nil
        }

        let newest: Double? = switch (encNewest, decNewest) {
        case let (a?, b?): max(a, b)
        case let (a?, nil): a
        case let (nil, b?): b
        case (nil, nil): nil
        }

        let decodedTimesSnapshot = decoded.map(\.time)
        let shownIdx = MasterClock.shownIndex(decodedTimesSnapshot, t)
        let cur: Double? = shownIdx >= 0 && shownIdx < decoded.count ? decoded[shownIdx].time : nil
        let nextDecoded = decodedTimesSnapshot.first { $0 > t }
        let nextEncoded = activeEncoded.first { $0.time > t }?.time
        let next: Double? = switch (nextDecoded, nextEncoded) {
        case let (a?, b?): min(a, b)
        case let (a?, nil): a
        case let (nil, b?): b
        case (nil, nil): nil
        }

        let shownOk: Bool
        if first == nil {
            shownOk = true
        } else if cur != nil {
            shownOk = true
        } else {
            shownOk = ended
        }

        return PaneStateInput(
            off: off,
            first: first,
            newest: newest,
            ended: ended,
            cur: cur,
            next: next,
            shownOk: shownOk
        )
    }

    /// Clears encoded and decoded buffers and ended state for a seek.
    /// Increments `seekGeneration`.
    public func reset(forSeek targetTime: Double) {
        _ = targetTime
        lock.lock()
        defer { lock.unlock() }

        encodedQueue.removeAll(keepingCapacity: false)
        encodedHead = 0
        encodedBytes = 0
        encodedKeyframes = 0
        decoded.removeAll(keepingCapacity: false)
        ended = false
        _seekGeneration += 1
        syncEncodedStatsLocked()
    }

    /// Monotonically increasing seek generation (starts at 0).
    public var seekGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return _seekGeneration
    }

    /// Snapshot of producer/consumer/eviction stats.
    public var stats: PaneStoreStats {
        lock.lock()
        defer { lock.unlock() }
        return _stats
    }

    // MARK: - Lock-held helpers

    private func evictEncodedIfNeededLocked() {
        while encodedBytes > maxEncodedBytes && encodedHead < encodedQueue.count {
            var nextKeyframeIdx: Int?
            if encodedHead + 1 < encodedQueue.count {
                for idx in (encodedHead + 1)..<encodedQueue.count where encodedQueue[idx].isKeyframe {
                    nextKeyframeIdx = idx
                    break
                }
            }

            let dropEnd = nextKeyframeIdx ?? (encodedHead + 1)
            for idx in encodedHead..<dropEnd {
                let dropped = encodedQueue[idx]
                encodedBytes -= dropped.accessUnit.count
                if dropped.isKeyframe {
                    encodedKeyframes -= 1
                }
                _stats.droppedEncodedFrames += 1
            }
            encodedHead = dropEnd
        }
    }

    private func compactEncodedIfNeededLocked() {
        if encodedHead >= encodedQueue.count {
            encodedQueue.removeAll(keepingCapacity: true)
            encodedHead = 0
        } else if encodedHead >= 64 && encodedHead * 2 >= encodedQueue.count {
            encodedQueue.removeFirst(encodedHead)
            encodedHead = 0
        }
    }

    private func syncEncodedStatsLocked() {
        _stats.bufferedEncodedBytes = max(0, encodedBytes)
        _stats.keyframeCount = max(0, encodedKeyframes)
    }

    private func insertionIndexLocked(for time: Double) -> Int {
        var lo = 0
        var hi = decoded.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if decoded[mid].time <= time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }
}

/// Thread-safe registry owning one isolated `PaneStore` per playback pane.
public final class PaneStoreRegistry: @unchecked Sendable {
    private let stores: [PaneStore]

    public init(paneCount: Int) {
        let count = max(0, paneCount)
        self.stores = (0..<count).map { PaneStore(paneID: $0) }
    }

    public var paneCount: Int {
        stores.count
    }

    public func store(for paneID: Int) -> PaneStore? {
        guard paneID >= 0 && paneID < stores.count else { return nil }
        return stores[paneID]
    }

    public var allStores: [PaneStore] {
        stores
    }

    public func resetAll(forSeek targetTime: Double) {
        for store in stores {
            store.reset(forSeek: targetTime)
        }
    }
}
