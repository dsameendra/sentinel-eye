// Pure Swift port of web/js/masterclock.js: the master clock for frame-locked playback and the pure
// scheduling helpers around it (frame selection, pane state, strict sync, gap jump, decoded-frame bounds, skew).
// Times are epoch seconds (Double); the injected `now` closure returns milliseconds (like performance.now()).
import Foundation

public final class MasterClock {
    /// Label-rounding tolerance: a frame at `T +/- 2 ms` counts as "at T".
    public static let eps: Double = 0.002
    /// Next frame further than this past `T`: no picture for `T` (a recording gap).
    public static let gapSeconds: Double = 2.0
    /// Strict-sync boundary on the pane's newest received frame (AC-403): `t > newest + 1 µs` is starved.
    public static let shownNewestTolerance: Double = 1e-6

    private static let holdingStates: Set<PaneStatus> = [.connecting, .starved, .decoding]

    private let now: () -> Double
    private var baseTime: Double = 0
    private var baseWallMs: Double

    public private(set) var speed: Double = 1.0
    public private(set) var playing: Bool = false
    /// Strict sync: a pane cannot show `T` yet, so `T` stands still.
    public private(set) var waiting: Bool = false

    public var running: Bool { playing && !waiting }

    public init(now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime * 1000 }) {
        self.now = now
        self.baseWallMs = now()
    }

    /// Master time `T` in epoch seconds.
    public func time() -> Double {
        running ? baseTime + ((now() - baseWallMs) / 1000.0) * speed : baseTime
    }

    private func rebase() {
        baseTime = time()
        baseWallMs = now()
    }

    /// Jump to `t` (keeps playing/paused state as it was).
    public func seek(_ t: Double) {
        baseTime = t
        baseWallMs = now()
    }

    public func play() {
        rebase()
        playing = true
    }

    public func pause() {
        rebase()
        playing = false
    }

    public func setSpeed(_ s: Double) {
        rebase()
        let valid = s.isFinite && s != 0 ? s : 1.0
        speed = max(0.01, valid)
    }

    public func setWaiting(_ w: Bool) {
        if w != waiting {
            rebase()
            waiting = w
        }
    }

    /// Index of the newest time `<= t + eps` in ascending `times`, or `-1` when every frame is later.
    public static func frameAt(_ times: [Double], _ t: Double) -> Int {
        var lo = 0
        var hi = times.count - 1
        var ans = -1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if times[mid] <= t + eps {
                ans = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return ans
    }

    /// Index of the frame a pane shows at `t`: the newest `<= t`, or its very first frame when that frame is
    /// only slightly after `t` (within `gapSeconds`, covering calibration scatter).
    public static func shownIndex(_ times: [Double], _ t: Double) -> Int {
        let i = frameAt(times, t)
        if i < 0, let first = times.first, first <= t + gapSeconds {
            return 0
        }
        return i
    }

    /// Time of the frame after (`dir > 0`) or before (`dir <= 0`) the one shown at `t`, or `nil` past either end.
    public static func stepTime(_ times: [Double], _ t: Double, _ dir: Int) -> Double? {
        let i = frameAt(times, t)
        if dir > 0 {
            return i + 1 < times.count ? times[i + 1] : nil
        }
        return i - 1 >= 0 ? times[i - 1] : nil
    }

    /// A pane's status for master time `t`.
    /// Uses `shownNewestTolerance` (1 µs) for the starved boundary per AC-403.
    public static func paneState(_ pane: PaneStateInput, _ t: Double) -> PaneStatus {
        if pane.off { return .off }
        guard let first = pane.first, let newest = pane.newest else {
            return pane.ended ? .off : .connecting
        }
        if first > t + gapSeconds { return .gap }
        if newest < t - shownNewestTolerance && !pane.ended { return .starved }
        if let cur = pane.cur, cur < t - gapSeconds {
            if let next = pane.next {
                if next > t + gapSeconds { return .gap }
            } else if pane.ended {
                return .gap
            }
        }
        return pane.shownOk ? .ok : .decoding
    }

    /// Playing time a pane has buffered ahead of `t` in seconds (`.infinity` once its feed has ended).
    public static func aheadWall(_ pane: PaneStateInput, _ t: Double, _ speed: Double) -> Double {
        if pane.ended { return .infinity }
        guard let newest = pane.newest else { return 0 }
        let denom = max(0.125, speed.isFinite && speed != 0 ? speed : 1.0)
        return max(0, newest - t) / denom
    }

    /// Strict sync: should the clock wait? Once waiting, it restarts only after every ok pane has at least
    /// `FeedConstants.resumeAhead` seconds of playing time buffered.
    public static func shouldWait(_ panes: [PaneSyncInfo], _ waiting: Bool) -> Bool {
        if panes.contains(where: { holdingStates.contains($0.state) }) {
            return true
        }
        if !waiting { return false }
        return panes.contains { $0.state == .ok && $0.ahead < FeedConstants.resumeAhead }
    }

    /// When every live (non-off) pane is in a recording gap, returns the earliest next footage time `> t`; else `nil`.
    public static func gapJump(_ panes: [PaneSyncInfo], _ t: Double) -> Double? {
        let live = panes.filter { $0.state != .off }
        if live.isEmpty || !live.allSatisfy({ $0.state == .gap }) {
            return nil
        }
        return live.compactMap(\.next).filter { $0 > t }.min()
    }

    /// How many decoded frames to keep ready ahead of `t`: ~0.4 s of playing time, at least 6, at most 48.
    public static func decodeAhead(_ speed: Double) -> Int {
        decodeAhead(speed, fps: 15.0)
    }

    public static func decodeAhead(_ speed: Double, fps: Double) -> Int {
        let s = speed.isFinite && speed != 0 ? speed : 1.0
        return max(6, min(48, Int((s * fps * 0.4).rounded(.up))))
    }

    /// Indexes of decoded frames to evict: everything older than `behind` frames before the frame shown at `t`,
    /// and everything past `ahead` frames after it.
    public static func trimDecoded(_ times: [Double], _ t: Double, _ behind: Int, _ ahead: Int) -> [Int] {
        let i = frameAt(times, t)
        let lo = max(0, i - behind)
        let hi = i + ahead
        return times.indices.filter { $0 < lo || $0 > hi }
    }

    /// Cross-pane skew statistics relative to `t`: worst lag behind `t` and spread across panes with a shown time.
    public static func skew(_ shownTimes: [Double?], _ t: Double) -> Skew {
        let values = shownTimes.compactMap { $0 }
        guard let minVal = values.min(), let maxVal = values.max() else {
            return Skew(max: 0, spread: 0)
        }
        return Skew(max: t - minVal, spread: maxVal - minVal)
    }
}
