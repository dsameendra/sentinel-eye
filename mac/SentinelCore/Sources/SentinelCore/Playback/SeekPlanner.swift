// The pure decisions of a playback seek and frame step (U-40, AC-405; port of playback.js seekTo / stepFrame /
// _onSegment). No state, no I/O: `PlaybackController` in the app applies them.
import Foundation

/// What one pane holds, as far as a seek cares: the first and newest recorded time received on its session.
public struct PaneBuffer: Equatable, Sendable {
    public var sessionOpen: Bool
    public var first: Double?
    public var newest: Double?

    public init(sessionOpen: Bool, first: Double?, newest: Double?) {
        self.sessionOpen = sessionOpen
        self.first = first
        self.newest = newest
    }
}

public enum SeekPlanner {
    /// How long a step forward past the newest frame waits for the next one.
    public static let nextFrameTimeout: Duration = .seconds(3)
    /// A step back past the buffer re-opens this far before the frame shown.
    static let reopenStep: Double = 1.0 / 15

    /// A pane already holding `target...target+1` on an open session needs no new recorder session.
    public static func canReuse(_ pane: PaneBuffer, for target: Double) -> Bool {
        guard pane.sessionOpen, let first = pane.first, let newest = pane.newest else { return false }
        return target >= first - MasterClock.eps && target + 1 <= newest + MasterClock.eps
    }

    public static func panesNeedingSession(_ panes: [PaneBuffer], target: Double) -> [Int] {
        panes.indices.filter { !canReuse(panes[$0], for: target) }
    }

    /// Where the clock moves back to when the session really starts more than 1 s before the instant asked for
    /// (the newest minutes of a recording are not playable yet). It is never moved forward.
    public static func rewindTarget(displayFrom: Double, seekTarget: Double, masterTime: Double) -> Double? {
        displayFrom < seekTarget - 1 && displayFrom < masterTime ? displayFrom : nil
    }

    public enum Step: Equatable, Sendable {
        case move(to: Double)
        case waitForNext
        case reopen(at: Double)
        case none
    }

    /// One frame on (`direction > 0`) or back from the frame at `from`, within the received `times` (ascending).
    public static func step(times: [Double], from: Double, direction: Int, sessionOpen: Bool) -> Step {
        if let time = MasterClock.stepTime(times, from, direction) { return .move(to: time) }
        if direction < 0 { return .reopen(at: from - reopenStep) }
        return sessionOpen ? .waitForNext : .none
    }

    /// The `start` query value, as `Date.toISOString()` writes it: milliseconds truncated, UTC, `Z`.
    public static func startString(_ epoch: Double) -> String {
        // The microsecond nudge keeps a value that is a whole millisecond from truncating to the one before.
        let milliseconds = Int((epoch * 1000 + 0.001).rounded(.down))
        let fraction = ((milliseconds % 1000) + 1000) % 1000
        let seconds = (milliseconds - fraction) / 1000
        let parts = TimeFormat.parts(fromEpoch: TimeInterval(seconds), offsetMinutes: 0)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
                      parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second, fraction)
    }

    /// How far through the keyframe pre-roll a seek is, from the first frame received to `target`.
    public static func progress(first: Double?, newest: Double?, target: Double) -> Double {
        guard let first, let newest else { return 0 }
        guard first < target else { return 1 }
        return min(1, max(0, (newest - first) / (target - first)))
    }
}
