// Pure 60 Hz display-link frame-selection scheduler for multi-pane playback (U-39, AC-419).
import Foundation

public struct DisplayLinkTick: Equatable, Sendable {
    public let tickIndex: Int
    public let masterTime: Double
    public let selectedFrames: [Int: DecodedFrameRecord?]

    public init(tickIndex: Int, masterTime: Double, selectedFrames: [Int: DecodedFrameRecord?]) {
        self.tickIndex = tickIndex
        self.masterTime = masterTime
        self.selectedFrames = selectedFrames
    }
}

/// Coordinates display-link ticks against a `PaneStoreRegistry` using `MasterClock.shownIndex`.
public final class DisplayLinkScheduler: @unchecked Sendable {
    public let refreshHz: Double
    public let tickIntervalSeconds: Double

    private let lock = NSLock()
    private var _tickCount: Int = 0

    public init(refreshHz: Double = PaneStoreConstants.targetRefreshHz) {
        let validHz = refreshHz.isFinite && refreshHz > 0 ? refreshHz : PaneStoreConstants.targetRefreshHz
        self.refreshHz = validHz
        self.tickIntervalSeconds = 1.0 / validHz
    }

    /// Returns true once `elapsedSeconds` has reached one tick interval.
    public func shouldTick(elapsedSeconds: Double) -> Bool {
        elapsedSeconds.isFinite && elapsedSeconds >= tickIntervalSeconds - 1e-9
    }

    /// Advances the tick counter and selects the decoded frame for every pane at `masterTime`.
    public func tick(masterTime: Double, registry: PaneStoreRegistry) -> DisplayLinkTick {
        let index: Int
        lock.lock()
        _tickCount += 1
        index = _tickCount
        lock.unlock()

        var selected: [Int: DecodedFrameRecord?] = [:]
        selected.reserveCapacity(registry.paneCount)
        for store in registry.allStores {
            selected[store.paneID] = store.frame(at: masterTime)
        }
        return DisplayLinkTick(tickIndex: index, masterTime: masterTime, selectedFrames: selected)
    }

    public var tickCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _tickCount
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        _tickCount = 0
    }
}
