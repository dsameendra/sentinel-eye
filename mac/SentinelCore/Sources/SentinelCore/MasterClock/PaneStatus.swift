// Pure data types and feed-regulation constants for frame-locked playback (port of web/js/masterclock.js).
import Foundation

/// Feed-regulation thresholds, in seconds of playing time ahead of master time `T` (`media / speed`),
/// plus the encoded-buffer byte cap (bytes ahead of `T`).
public enum FeedConstants {
    public static let boostBelow: Double = 4.0
    public static let steadyAbove: Double = 8.0
    public static let resumeBelow: Double = 9.0
    public static let holdAbove: Double = 14.0
    public static let resumeAhead: Double = 1.0
    public static let maxBytes: Int = 48 * 1024 * 1024
}

/// Playback status of one pane relative to master time `T`.
public enum PaneStatus: String, Equatable, Sendable {
    case off
    case connecting
    case gap
    case starved
    case decoding
    case ok
}

/// Snapshot of a pane's received/decoded frame bounds passed to `MasterClock.paneState` and `MasterClock.aheadWall`.
public struct PaneStateInput: Equatable, Sendable {
    public var off: Bool
    public var first: Double?
    public var newest: Double?
    public var ended: Bool
    public var cur: Double?
    public var next: Double?
    public var shownOk: Bool

    public init(
        off: Bool = false,
        first: Double? = nil,
        newest: Double? = nil,
        ended: Bool = false,
        cur: Double? = nil,
        next: Double? = nil,
        shownOk: Bool = true
    ) {
        self.off = off
        self.first = first
        self.newest = newest
        self.ended = ended
        self.cur = cur
        self.next = next
        self.shownOk = shownOk
    }
}

/// Per-pane summary passed to `MasterClock.shouldWait` and `MasterClock.gapJump`.
public struct PaneSyncInfo: Equatable, Sendable {
    public var state: PaneStatus
    public var ahead: Double
    public var next: Double?

    public init(state: PaneStatus, ahead: Double = 0, next: Double? = nil) {
        self.state = state
        self.ahead = ahead
        self.next = next
    }
}

/// Cross-pane skew statistics relative to master time `T`.
public struct Skew: Equatable, Sendable {
    public let max: Double
    public let spread: Double

    public init(max: Double, spread: Double) {
        self.max = max
        self.spread = spread
    }
}
