// A line-for-line Swift port of web/js/masterclock.js: the master clock for frame-locked playback and the pure
// scheduling decisions around it (frame choice, strict sync, feed regulation). No AppKit, no VideoToolbox.
// Names, constants and edge cases match the JavaScript so Tests/PlaybackCoreTests/MasterClockTests.swift can
// replay tools/test_masterclock.mjs case by case. Times are epoch seconds (Double); the clock's `now` is in
// milliseconds, like performance.now().
import Foundation

public let niceSpeeds = ["0.125", "0.25", "0.5", "1", "2", "4", "8", "16"]
public let EPS = 0.002          // label rounding: a frame at T +- 2 ms is "at T"
public let GAP_S = 2.0          // a pane's next frame further than this past T: no picture for T (a recording gap)

public enum FEED {
    public static let boostBelow = 4.0
    public static let steadyAbove = 8.0
    public static let holdAbove = 14.0
    public static let resumeBelow = 9.0
    public static let resumeAhead = 1.0
    public static let maxBytes = 48e6
}

public final class MasterClock {
    public var now: () -> Double
    public private(set) var T0 = 0.0
    public private(set) var t0: Double
    public private(set) var speed = 1.0
    public private(set) var playing = false
    public private(set) var waiting = false   // strict sync: a pane can't show T yet, so T stands still

    public init(now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime * 1000 }) {
        self.now = now
        self.t0 = now()
    }

    public var running: Bool { playing && !waiting }

    /// Master time T, epoch seconds.
    public func time() -> Double {
        running ? T0 + ((now() - t0) / 1000) * speed : T0
    }

    private func rebase() { T0 = time(); t0 = now() }

    public func seek(_ T: Double) { T0 = T; t0 = now() }
    public func play() { rebase(); playing = true }
    public func pause() { rebase(); playing = false }
    public func setSpeed(_ s: Double) { rebase(); speed = max(0.01, s.isFinite && s != 0 ? s : 1) }
    public func setWaiting(_ w: Bool) { if w != waiting { rebase(); waiting = w } }
}

/// Index of the newest time <= T (+EPS) in ascending `times`, or -1 when every one is later.
public func frameAt(_ times: [Double], _ T: Double) -> Int {
    var lo = 0, hi = times.count - 1, ans = -1
    while lo <= hi {
        let mid = (lo + hi) >> 1
        if times[mid] <= T + EPS { ans = mid; lo = mid + 1 } else { hi = mid - 1 }
    }
    return ans
}

/// The time of the frame after (dir > 0) or before (dir < 0) the one shown at T, or nil when `times` has none.
public func stepTime(_ times: [Double], _ T: Double, _ dir: Int) -> Double? {
    let i = frameAt(times, T)
    if dir > 0 { return i + 1 < times.count ? times[i + 1] : nil }
    return i - 1 >= 0 ? times[i - 1] : nil
}

/// Which of ascending `times` a pane shows at T: the newest <= T, or its very first frame when that is a moment
/// after T (calibration scatter: labels are good to about a second) rather than nothing.
public func shownIndex(_ times: [Double], _ T: Double) -> Int {
    let i = frameAt(times, T)
    if i < 0, let f = times.first, f <= T + GAP_S { return 0 }
    return i
}

public enum PaneStatus: String { case off, connecting, gap, starved, decoding, ok }

public struct PaneInfo {
    public var off = false
    public var first: Double?
    public var newest: Double?
    public var ended = false
    public var cur: Double?
    public var next: Double?
    public var shownOk = false
    public init(off: Bool = false, first: Double? = nil, newest: Double? = nil, ended: Bool = false,
                cur: Double? = nil, next: Double? = nil, shownOk: Bool = false) {
        self.off = off; self.first = first; self.newest = newest; self.ended = ended
        self.cur = cur; self.next = next; self.shownOk = shownOk
    }
}

/// A pane's status for master time T (see masterclock.js paneState for the meaning of each).
public func paneState(_ p: PaneInfo, _ T: Double) -> PaneStatus {
    if p.off { return .off }
    guard let first = p.first, let newest = p.newest else { return p.ended ? .off : .connecting }
    if first > T + GAP_S { return .gap }
    if newest < T - EPS && !p.ended { return .starved }
    if let cur = p.cur, cur < T - GAP_S {
        if let next = p.next { if next > T + GAP_S { return .gap } } else if p.ended { return .gap }
    }
    return p.shownOk ? .ok : .decoding
}

/// Playing time a pane has buffered ahead of T, seconds (infinity once its feed has ended).
public func aheadWall(ended: Bool, newest: Double?, T: Double, speed: Double) -> Double {
    if ended { return .infinity }
    guard let newest else { return 0 }
    return max(0, newest - T) / max(0.125, speed.isFinite && speed != 0 ? speed : 1)
}

private let holds: Set<PaneStatus> = [.connecting, .starved, .decoding]

/// Strict sync: should the clock wait? While waiting it restarts only once every ok pane has resumeAhead buffered.
public func shouldWait(_ panes: [(state: PaneStatus, ahead: Double)], waiting: Bool) -> Bool {
    if panes.contains(where: { holds.contains($0.state) }) { return true }
    if !waiting { return false }
    return panes.contains { $0.state == .ok && $0.ahead < FEED.resumeAhead }
}

/// When every live pane is in a recording gap, the next instant any has footage; else nil.
public func gapJump(_ panes: [(state: PaneStatus, next: Double?)], _ T: Double) -> Double? {
    let live = panes.filter { $0.state != .off }
    if live.isEmpty || !live.allSatisfy({ $0.state == .gap }) { return nil }
    let n = live.compactMap { $0.next }.filter { $0 > T }
    return n.min()
}

public func niceAtLeast(_ v: Double) -> String { niceSpeeds.first { Double($0)! >= v - 1e-9 } ?? niceSpeeds.last! }
public func niceAtMost(_ v: Double) -> String { niceSpeeds.reversed().first { Double($0)! <= v + 1e-9 } ?? niceSpeeds[0] }

public struct FeedState: Equatable {
    public var hold: Bool
    public var scale: String?
    public init(hold: Bool, scale: String?) { self.hold = hold; self.scale = scale }
}

/// How the recorder should feed one pane: {hold, scale} (see masterclock.js feedPlan).
public func feedPlan(ahead: Double, cur: FeedState, speed: Double, maxSpeed: String, bytes: Double = 0) -> FeedState {
    let boost = niceAtMost(Double(maxSpeed) ?? 1)
    let steady = niceAtMost(min(Double(boost)!, max(1, 2 * (speed == 0 ? 1 : speed))))
    var scale = cur.scale
    if ahead < FEED.boostBelow { scale = boost } else if ahead > FEED.steadyAbove || scale == nil { scale = steady }
    if Double(scale!)! > Double(boost)! { scale = boost }
    if Double(scale!)! < Double(steady)! { scale = steady }
    let hold = bytes > FEED.maxBytes || (cur.hold ? ahead > FEED.resumeBelow : ahead > FEED.holdAbove)
    return FeedState(hold: hold, scale: scale)
}

/// Decoded frames to keep ready ahead of T: ~0.4 s of playing time, at least 6, at most 48.
public func decodeAhead(_ speed: Double, fps: Double = 15) -> Int {
    max(6, min(48, Int((((speed == 0 ? 1 : speed) * fps * 0.4)).rounded(.up))))
}

/// Which decoded frames to close: older than `keepBehind` before the one shown at T, or past `keepAhead` after it.
public func trimDecoded(_ times: [Double], _ T: Double, keepBehind: Int, keepAhead: Int) -> [Int] {
    let i = frameAt(times, T)
    let lo = max(0, i - keepBehind), hi = i + keepAhead
    return times.indices.filter { $0 < lo || $0 > hi }
}

/// Cross-pane skew stats: worst lag behind T and spread across panes.
public func skew(_ shown: [Double?], _ T: Double) -> (max: Double?, spread: Double?) {
    let v = shown.compactMap { $0 }
    if v.isEmpty { return (nil, nil) }
    return (v.map { T - $0 }.max(), v.max()! - v.min()!)
}
