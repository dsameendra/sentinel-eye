// U-38 / AC-403, AC-404, F-074, F-075, D-03: MasterClock, FeedPlan, and PaneStatus port tests.
//
// Ports ALL 56 cases from `tools/test_masterclock.mjs` with the EXACT same case names in the EXACT same order as
// `tools/vectors/masterclock.json` (loaded from disk and asserted 1-to-1).
//
// Also covers AC-404:
//   - Feed-plan thresholds (hold > 14 s, resume < 9 s, boost < 4 s, steady 2x above 8 s, hold when ahead-bytes > 48 MB)
//   - `FeedPlan.maxSpeedFor(panes:)` (1->16, 2->8, 3->4, 4->4)
//   - 4-pane 4x simulation with 4 Mbit/s feeds:
//       - positive: counting ahead-of-T bytes only -> within 2% of 4.00x with 0 waiting ticks
//       - negative control: counting total buffer bytes (web rule) -> stalls near ~1.22x with waiting ticks
//
// Public Swift API assumed (SentinelCore, Sources/SentinelCore/MasterClock/**):
//   public enum FeedConstants {
//       public static let resumeAhead: Double   // 1.0 s
//       public static let boostBelow: Double    // 4.0 s
//       public static let steadyAbove: Double   // 8.0 s
//       public static let resumeBelow: Double   // 9.0 s
//       public static let holdAbove: Double     // 14.0 s
//       public static let maxBytes: Int         // 48 * 1024 * 1024
//   }
//
//   public enum PaneStatus: String, Equatable, Sendable {
//       case off, connecting, gap, starved, decoding, ok
//   }
//
//   public struct PaneStateInput: Equatable, Sendable {
//       public var off: Bool
//       public var first: Double?
//       public var newest: Double?
//       public var ended: Bool
//       public var cur: Double?
//       public var next: Double?
//       public var shownOk: Bool
//       public init(off: Bool = false, first: Double? = nil, newest: Double? = nil,
//                   ended: Bool = false, cur: Double? = nil, next: Double? = nil, shownOk: Bool = true)
//   }
//
//   public struct PaneSyncInfo: Equatable, Sendable {
//       public var state: PaneStatus
//       public var ahead: Double
//       public var next: Double?
//       public init(state: PaneStatus, ahead: Double = 0, next: Double? = nil)
//   }
//
//   public struct Skew: Equatable, Sendable {
//       public let max: Double
//       public let spread: Double
//       public init(max: Double, spread: Double)
//   }
//
//   public final class MasterClock {
//       public static let eps: Double                    // 0.002 (2 ms)
//       public static let gapSeconds: Double             // 2.0 (2 s)
//       public static let shownNewestTolerance: Double   // 1e-6 (1 µs)
//       public init(now: @escaping () -> Double)         // milliseconds
//       public var playing: Bool { get }
//       public var waiting: Bool { get }
//       public var running: Bool { get }
//       public var speed: Double { get }
//       public func time() -> Double
//       public func seek(_ t: Double)
//       public func play()
//       public func pause()
//       public func setSpeed(_ s: Double)
//       public func setWaiting(_ w: Bool)
//       public static func frameAt(_ times: [Double], _ t: Double) -> Int
//       public static func shownIndex(_ times: [Double], _ t: Double) -> Int
//       public static func stepTime(_ times: [Double], _ t: Double, _ dir: Int) -> Double?
//       public static func paneState(_ pane: PaneStateInput, _ t: Double) -> PaneStatus
//       public static func aheadWall(_ pane: PaneStateInput, _ t: Double, _ speed: Double) -> Double
//       public static func shouldWait(_ panes: [PaneSyncInfo], _ waiting: Bool) -> Bool
//       public static func gapJump(_ panes: [PaneSyncInfo], _ t: Double) -> Double?
//       public static func decodeAhead(_ speed: Double) -> Int
//       public static func trimDecoded(_ times: [Double], _ t: Double, _ behind: Int, _ ahead: Int) -> [Int]
//       public static func skew(_ shownTimes: [Double?], _ t: Double) -> Skew
//   }
//
//   public enum FeedPlan {
//       public struct State: Equatable, Sendable {
//           public var hold: Bool
//           public var scale: String?
//           public init(hold: Bool, scale: String?)
//       }
//       public struct Options: Equatable, Sendable {
//           public var speed: Double
//           public var maxSpeed: String
//           public var bytes: Int
//           public init(speed: Double, maxSpeed: String, bytes: Int = 0)
//       }
//       public struct Decision: Equatable, Sendable {
//           public var hold: Bool
//           public var scale: String
//           public init(hold: Bool, scale: String)
//       }
//       public static func niceAtLeast(_ x: Double) -> String
//       public static func niceAtMost(_ x: Double) -> String
//       public static func maxSpeedFor(panes: Int) -> String
//       public static func plan(_ aheadWall: Double, _ current: State, _ options: Options) -> Decision
//   }
import Foundation
import Testing

@testable import SentinelCore

private struct MasterClockVectorFile: Decodable {
    let suite: String
    let cases: [VectorCase]

    struct VectorCase: Decodable {
        let name: String
        let ok: Bool
    }
}

private struct CaseResult {
    let name: String
    let ok: Bool
    let extra: String
}

private func near(_ a: Double, _ b: Double, _ eps: Double = 1e-9) -> Bool {
    abs(a - b) < eps
}

private func fps15(from: Double, count: Int) -> [Double] {
    (0..<count).map { from + Double($0) / 15.0 }
}

private func loadVectors() throws -> MasterClockVectorFile {
    // MasterClockTests.swift -> SentinelCoreTests -> Tests -> SentinelCore -> mac -> repo root
    let thisFile = URL(fileURLWithPath: #filePath)
    let repoRoot = thisFile
        .deletingLastPathComponent() // SentinelCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // SentinelCore
        .deletingLastPathComponent() // mac
        .deletingLastPathComponent() // repo root
    let vectorURL = repoRoot.appendingPathComponent("tools/vectors/masterclock.json")
    let data = try Data(contentsOf: vectorURL)
    return try JSONDecoder().decode(MasterClockVectorFile.self, from: data)
}

private func runAll56VectorCases() -> [CaseResult] {
    var results: [CaseResult] = []
    func check(_ name: String, _ ok: Bool, _ extra: String = "") {
        results.append(CaseResult(name: name, ok: ok, extra: extra))
    }

    let T = 1_800_000_000.0

    // ---- the clock
    var now = 0.0
    let c = MasterClock(now: { now })
    c.seek(T)
    check("a new clock is paused at its seek time", !c.playing && c.time() == T)
    now = 5000
    check("paused: time stands still", c.time() == T)
    c.play()
    now = 7000
    check("playing at 1x: T advances with wall time", near(c.time(), T + 2))
    c.setSpeed(4)
    now = 8000
    check("a speed change rebases: no jump, then 4x", near(c.time(), T + 2 + 4))
    c.setWaiting(true)
    now = 9000
    check("waiting (strict sync): T holds", near(c.time(), T + 6) && !c.running)
    c.setWaiting(false)
    now = 9500
    check("released: carries on from where it held, not from where it would have been", near(c.time(), T + 8))
    c.pause()
    let held = c.time()
    now = 20000
    check("pause freezes T", c.time() == held)
    c.seek(T + 100)
    check("seek while paused moves T, stays paused", c.time() == T + 100 && !c.playing)
    c.setSpeed(0.125)
    c.play()
    now = 28000
    check("1/8x", near(c.time(), T + 101))
    c.setSpeed(1)
    c.pause()
    c.play()
    check("pause/play/setSpeed never move T by themselves", near(c.time(), T + 101))
    now = 28000
    c.setWaiting(true)
    c.setWaiting(true)
    now = 30000
    c.setWaiting(false)
    check("setWaiting is idempotent", near(c.time(), T + 101))

    // ---- frame selection
    let times = fps15(from: T, count: 30)
    check("frameAt: exact frame time", MasterClock.frameAt(times, T + 3.0 / 15.0) == 3)
    check("frameAt: between frames -> the earlier", MasterClock.frameAt(times, T + 3.5 / 15.0) == 3)
    check("frameAt: 1 ms early still counts as the frame (label rounding)", MasterClock.frameAt(times, T + 5.0 / 15.0 - 0.001) == 5)
    check("frameAt: before the first -> -1", MasterClock.frameAt(times, T - 1) == -1)
    check("frameAt: after the last -> the last", MasterClock.frameAt(times, T + 100) == 29)
    check("frameAt: empty", MasterClock.frameAt([], T) == -1)
    check("shownIndex: a first frame a moment after T (calibration scatter) is shown", MasterClock.shownIndex(times, T - 1) == 0)
    check("shownIndex: but not one further off than GAP_S", MasterClock.shownIndex(times, T - MasterClock.gapSeconds - 0.5) == -1)
    check("stepTime: next frame", {
        guard let v = MasterClock.stepTime(times, T + 4.0 / 15.0, 1) else { return false }
        return near(v, T + 5.0 / 15.0)
    }())
    check("stepTime: previous frame", {
        guard let v = MasterClock.stepTime(times, T + 4.0 / 15.0, -1) else { return false }
        return near(v, T + 3.0 / 15.0)
    }())
    check("stepTime: from between frames steps from the one shown", {
        guard let v = MasterClock.stepTime(times, T + 4.6 / 15.0, 1) else { return false }
        return near(v, T + 5.0 / 15.0)
    }())
    check(
        "stepTime: none past either end",
        MasterClock.stepTime(times, T + 29.0 / 15.0, 1) == nil && MasterClock.stepTime(times, T, -1) == nil
    )

    // Two panes, 15 fps with different phases: every T picks each pane's newest frame <= T, so they never differ by
    // more than a frame interval.
    let a = fps15(from: T + 0.01, count: 300)
    let b = fps15(from: T + 0.05, count: 300)
    var worst = 0.0
    var tScan = T + 1.0
    while tScan < T + 19.0 {
        let ta = a[MasterClock.frameAt(a, tScan)]
        let tb = b[MasterClock.frameAt(b, tScan)]
        worst = max(worst, tScan - ta, tScan - tb, abs(ta - tb))
        tScan += 0.013
    }
    check(
        "two panes on one T stay within one frame interval of T and of each other",
        worst <= 1.0 / 15.0 + 1e-9,
        String(format: "%.4f", worst)
    )

    // ---- pane state
    func P(
        off: Bool = false,
        first: Double? = T,
        newest: Double? = T + 10,
        ended: Bool = false,
        cur: Double? = T + 5,
        next: Double? = T + 5 + 1.0 / 15.0,
        shownOk: Bool = true
    ) -> PaneStateInput {
        PaneStateInput(off: off, first: first, newest: newest, ended: ended, cur: cur, next: next, shownOk: shownOk)
    }

    check("state ok", MasterClock.paneState(P(), T + 5) == .ok)
    check("state off (error)", MasterClock.paneState(P(off: true), T + 5) == .off)
    check("state connecting (nothing yet)", MasterClock.paneState(P(first: nil, newest: nil, cur: nil, next: nil), T) == .connecting)
    check("state starved: its feed hasn't reached T", MasterClock.paneState(P(newest: T + 4), T + 5) == .starved)
    check("state decoding: the frame for T arrived, not decoded yet", MasterClock.paneState(P(shownOk: false), T + 5) == .decoding)
    check("state gap: its first frame is well after T", MasterClock.paneState(P(first: T + 60), T) == .gap)
    check("state gap: mid-stream recording hole", MasterClock.paneState(P(newest: T + 3700, cur: T, next: T + 3600), T + 30) == .gap)
    check("state: a feed that ended past T is not starved", MasterClock.paneState(P(newest: T + 4, ended: true, cur: T + 4, next: nil), T + 4.5) == .ok)
    check("state: an ended feed far behind T is a gap, not a wait", MasterClock.paneState(P(newest: T + 4, ended: true, cur: T + 4, next: nil), T + 10) == .gap)
    check("aheadWall: media ahead / speed", near(MasterClock.aheadWall(P(), T + 2, 4), 2) && MasterClock.aheadWall(P(), T + 2, 1) == 8)
    check("aheadWall: ended -> infinite, nothing -> 0", MasterClock.aheadWall(P(ended: true), T, 1) == .infinity && MasterClock.aheadWall(P(newest: nil), T, 1) == 0)

    // ---- strict sync
    func okInfo(_ ahead: Double = 5) -> PaneSyncInfo {
        PaneSyncInfo(state: .ok, ahead: ahead)
    }

    check(
        "wait while any pane connects, starves or decodes",
        [PaneStatus.connecting, .starved, .decoding].allSatisfy { s in
            MasterClock.shouldWait([okInfo(), PaneSyncInfo(state: s, ahead: 0)], false)
        }
    )
    check(
        "no wait for panes that are off or in a gap",
        !MasterClock.shouldWait([okInfo(), PaneSyncInfo(state: .off, ahead: 0), PaneSyncInfo(state: .gap, ahead: 0)], false)
    )
    check(
        "hysteresis: once waiting, restart only with resumeAhead buffered everywhere",
        MasterClock.shouldWait([okInfo(), okInfo(FeedConstants.resumeAhead / 2)], true)
            && !MasterClock.shouldWait([okInfo(), okInfo(FeedConstants.resumeAhead / 2)], false)
            && !MasterClock.shouldWait([okInfo(), okInfo(FeedConstants.resumeAhead)], true)
    )
    check(
        "gapJump: every pane in a gap -> the earliest next footage",
        MasterClock.gapJump([
            PaneSyncInfo(state: .gap, next: T + 50),
            PaneSyncInfo(state: .gap, next: T + 20),
            PaneSyncInfo(state: .off),
        ], T) == T + 20
    )
    check(
        "gapJump: not while any pane has a picture",
        MasterClock.gapJump([PaneSyncInfo(state: .gap, next: T + 50), okInfo()], T) == nil
    )

    // ---- feed regulation
    check(
        "niceAtLeast / niceAtMost",
        FeedPlan.niceAtLeast(3) == "4"
            && FeedPlan.niceAtLeast(100) == "16"
            && FeedPlan.niceAtMost(3) == "2"
            && FeedPlan.niceAtMost(0.01) == "0.125"
    )
    var f = FeedPlan.plan(0, FeedPlan.State(hold: false, scale: "4"), FeedPlan.Options(speed: 1, maxSpeed: "4"))
    check("short of footage: fastest the budget allows", f.scale == "4" && !f.hold, "\(f)")
    f = FeedPlan.plan(FeedConstants.steadyAbove + 1, FeedPlan.State(hold: false, scale: "4"), FeedPlan.Options(speed: 1, maxSpeed: "4"))
    check("comfortably ahead: steady 2x the playing speed", f.scale == "2" && !f.hold, "\(f)")
    f = FeedPlan.plan(FeedConstants.holdAbove + 1, FeedPlan.State(hold: false, scale: "2"), FeedPlan.Options(speed: 1, maxSpeed: "4"))
    check("far enough ahead: hold the feed", f.hold)
    f = FeedPlan.plan((FeedConstants.holdAbove + FeedConstants.resumeBelow) / 2, FeedPlan.State(hold: true, scale: "2"), FeedPlan.Options(speed: 1, maxSpeed: "4"))
    check("hysteresis: a held feed stays held until it falls below resumeBelow", f.hold)
    f = FeedPlan.plan(FeedConstants.resumeBelow - 1, FeedPlan.State(hold: true, scale: "2"), FeedPlan.Options(speed: 1, maxSpeed: "4"))
    check("...then resumes", !f.hold)
    f = FeedPlan.plan((FeedConstants.boostBelow + FeedConstants.steadyAbove) / 2, FeedPlan.State(hold: false, scale: "4"), FeedPlan.Options(speed: 1, maxSpeed: "4"))
    check("between boost and steady: keeps the current speed (no flapping)", f.scale == "4")
    f = FeedPlan.plan(0, FeedPlan.State(hold: false, scale: "1"), FeedPlan.Options(speed: 4, maxSpeed: "4"))
    check("4 cameras at 4x: the feed is 4x (never above the budget, never below the playing speed)", f.scale == "4")
    f = FeedPlan.plan(20, FeedPlan.State(hold: false, scale: "16"), FeedPlan.Options(speed: 0.25, maxSpeed: "16"))
    check("slow playback: steady feed is still at least 1x", f.scale == "1")
    f = FeedPlan.plan(5, FeedPlan.State(hold: false, scale: "16"), FeedPlan.Options(speed: 1, maxSpeed: "8"))
    check("a feed above the budget is brought under it", (Double(f.scale) ?? .infinity) <= 8)
    f = FeedPlan.plan(0, FeedPlan.State(hold: false, scale: "2"), FeedPlan.Options(speed: 1, maxSpeed: "4", bytes: FeedConstants.maxBytes + 1))
    check("too much data held: hold whatever the time", f.hold)
    f = FeedPlan.plan(0, FeedPlan.State(hold: false, scale: nil), FeedPlan.Options(speed: 1, maxSpeed: "1"))
    check("a viewer (1x only) is never asked to go faster", f.scale == "1")

    // ---- decoded-frame bounds
    check("decodeAhead: at least 6 (the AI enhancer takes 5 either side)", MasterClock.decodeAhead(0.125) == 6 && MasterClock.decodeAhead(1) == 6)
    check("decodeAhead: grows with speed, capped at 48", MasterClock.decodeAhead(4) == 24 && MasterClock.decodeAhead(16) == 48)
    let tr = MasterClock.trimDecoded(fps15(from: T, count: 40), T + 20.0 / 15.0, 5, 6)
    check(
        "trimDecoded: keeps 5 behind and 6 ahead of the frame for T",
        tr.count == 40 - 12 && !tr.contains(15) && !tr.contains(26) && tr.contains(14) && tr.contains(27)
    )
    let sk = MasterClock.skew([T + 9.98, T + 9.95, nil], T + 10)
    check("skew: worst lag behind T and spread across panes", near(sk.max, 0.05, 1e-6) && near(sk.spread, 0.03, 1e-6))

    return results
}

/// Deterministic 4-pane, 4x playback simulation with 4 Mbit/s feeds (500 KB/s media bitrate, 50 s keyframe spacing,
/// 60 s behind-T retention). When `countTotalBytes` is false (native rule), only encoded bytes strictly ahead of T are
/// passed to `FeedPlan.plan`. When true (web rule), total buffer bytes (behind + ahead of T) are passed.
private func simulateFourPane4x(countTotalBytes: Bool, wallDurationSeconds: Double = 82.0) -> (effectiveSpeed: Double, waitingTicks: Int, totalTicks: Int) {
    let paneCount = 4
    let speed = 4.0
    let maxSpeed = FeedPlan.maxSpeedFor(panes: paneCount)
    let bytesPerMediaSecond = 500_000.0 // 4 Mbit/s
    let fps = 15.0
    let frameDt = 1.0 / fps
    let frameBytes = Int((bytesPerMediaSecond / fps).rounded())
    let keyframeInterval = 50.0
    let keepBehindSeconds = 60.0
    let tickDt = 1.0 / 60.0

    struct EncodedFrame {
        let time: Double
        let isKeyframe: Bool
        let bytes: Int
    }

    struct SimPane {
        var frames: [EncodedFrame] = []
        var nextMediaTime: Double = 0.0
        var lastKeyframeIndex: Int = 0
        var feedState: FeedPlan.State
    }

    // Seed each pane with 4 s wall (16 s media) already buffered starting at t = 0.
    var panes = (0..<paneCount).map { _ -> SimPane in
        var p = SimPane(feedState: FeedPlan.State(hold: false, scale: maxSpeed))
        let initialMedia = 16.0
        var idx = 0
        while p.nextMediaTime < initialMedia {
            let isKey = (idx % Int(keyframeInterval * fps)) == 0
            p.frames.append(EncodedFrame(time: p.nextMediaTime, isKeyframe: isKey, bytes: frameBytes))
            p.nextMediaTime += frameDt
            idx += 1
        }
        return p
    }

    var nowMs = 0.0
    let clock = MasterClock(now: { nowMs })
    clock.seek(0.0)
    clock.setSpeed(speed)
    clock.play()

    let totalTicks = Int((wallDurationSeconds / tickDt).rounded())
    var waitingTicks = 0

    for _ in 0..<totalTicks {
        nowMs += tickDt * 1000.0
        let t = clock.time()

        // Evict only frames before the latest keyframe strictly older than `t - keepBehindSeconds`.
        for i in 0..<paneCount {
            let cutoff = t - keepBehindSeconds
            if let evictTo = panes[i].frames.lastIndex(where: { $0.isKeyframe && $0.time < cutoff }), evictTo > 0 {
                panes[i].frames.removeFirst(evictTo)
            }
        }

        // Compute pane sync info & steer each pane's feed.
        var syncInfos: [PaneSyncInfo] = []
        for i in 0..<paneCount {
            let newest = panes[i].frames.last?.time
            let first = panes[i].frames.first?.time
            let input = PaneStateInput(
                off: false,
                first: first,
                newest: newest,
                ended: false,
                cur: newest.map { min($0, t) },
                next: newest.map { $0 + frameDt },
                shownOk: true
            )
            let st = MasterClock.paneState(input, t)
            let ahead = MasterClock.aheadWall(input, t, speed)
            syncInfos.append(PaneSyncInfo(state: st, ahead: ahead))

            var aheadBytes = 0
            var totalBytes = 0
            for f in panes[i].frames {
                totalBytes += f.bytes
                if f.time > t {
                    aheadBytes += f.bytes
                }
            }
            let reportedBytes = countTotalBytes ? totalBytes : aheadBytes
            let decision = FeedPlan.plan(ahead, panes[i].feedState, FeedPlan.Options(speed: speed, maxSpeed: maxSpeed, bytes: reportedBytes))
            panes[i].feedState = FeedPlan.State(hold: decision.hold, scale: decision.scale)
        }

        // Update strict sync wait state.
        let shouldWaitNow = MasterClock.shouldWait(syncInfos, clock.waiting)
        clock.setWaiting(shouldWaitNow)
        if clock.waiting {
            waitingTicks += 1
        }

        // Deliver media for non-held feeds.
        for i in 0..<paneCount {
            guard !panes[i].feedState.hold, let scale = Double(panes[i].feedState.scale ?? maxSpeed) else { continue }
            let target = panes[i].nextMediaTime + scale * tickDt
            while panes[i].nextMediaTime < target {
                let frameNumber = Int((panes[i].nextMediaTime * fps).rounded())
                let isKey = (frameNumber % Int(keyframeInterval * fps)) == 0
                panes[i].frames.append(EncodedFrame(time: panes[i].nextMediaTime, isKeyframe: isKey, bytes: frameBytes))
                panes[i].nextMediaTime += frameDt
            }
        }
    }

    let effectiveSpeed = clock.time() / wallDurationSeconds
    return (effectiveSpeed: effectiveSpeed, waitingTicks: waitingTicks, totalTicks: totalTicks)
}

@Suite("MasterClock")
struct MasterClockTests {
    @Test("All 56 vector cases match tools/vectors/masterclock.json names and order 1-to-1, and all pass")
    func all56Vectors() throws {
        let vectors = try loadVectors()
        #expect(vectors.suite == "masterclock")
        #expect(vectors.cases.count == 56)

        let results = runAll56VectorCases()
        #expect(results.map(\.name) == vectors.cases.map(\.name))

        for (result, expected) in zip(results, vectors.cases) {
            #expect(result.ok == expected.ok, "\(result.name)\(result.extra.isEmpty ? "" : " [\(result.extra)]")")
        }
    }

    @Test("AC-403 constants: EPS 2 ms, GAP_S 2 s, shownNewestTolerance 1 µs, resumeAhead 1 s")
    func ac403Constants() {
        #expect(MasterClock.eps == 0.002)
        #expect(MasterClock.gapSeconds == 2.0)
        #expect(MasterClock.shownNewestTolerance == 1e-6)
        #expect(FeedConstants.resumeAhead == 1.0)
    }

    @Test("AC-403 shown-only-if boundary: t > newest + 1 µs is starved, t <= newest + 1 µs is ok")
    func shownNewestToleranceBoundary() {
        let T = 1_800_000_000.0
        let p = PaneStateInput(first: T, newest: T + 5.0, ended: false, cur: T + 5.0, next: T + 5.0 + 1.0 / 15.0, shownOk: true)
        #expect(MasterClock.paneState(p, T + 5.0 + 0.5e-6) == .ok)
        #expect(MasterClock.paneState(p, T + 5.0 + 2.0e-6) == .starved)
    }

    @Test("AC-404 feed-plan constants: 4/8/9/14 s and 48 MB")
    func ac404Constants() {
        #expect(FeedConstants.boostBelow == 4.0)
        #expect(FeedConstants.steadyAbove == 8.0)
        #expect(FeedConstants.resumeBelow == 9.0)
        #expect(FeedConstants.holdAbove == 14.0)
        #expect(FeedConstants.maxBytes == 48 * 1024 * 1024)
    }

    @Test("AC-404 maxSpeedFor(panes): 1->16, 2->8, 3->4, 4->4")
    func maxSpeedForPanes() {
        #expect(FeedPlan.maxSpeedFor(panes: 1) == "16")
        #expect(FeedPlan.maxSpeedFor(panes: 2) == "8")
        #expect(FeedPlan.maxSpeedFor(panes: 3) == "4")
        #expect(FeedPlan.maxSpeedFor(panes: 4) == "4")
    }

    @Test("AC-404 feed-plan thresholds: hold > 14, resume < 9, boost < 4, steady 2x above 8, hold > 48 MB ahead")
    func feedPlanThresholds() {
        let opt = FeedPlan.Options(speed: 1, maxSpeed: "4")
        #expect(FeedPlan.plan(14.0, FeedPlan.State(hold: false, scale: "2"), opt).hold == false)
        #expect(FeedPlan.plan(14.1, FeedPlan.State(hold: false, scale: "2"), opt).hold == true)
        #expect(FeedPlan.plan(9.0, FeedPlan.State(hold: true, scale: "2"), opt).hold == true)
        #expect(FeedPlan.plan(8.9, FeedPlan.State(hold: true, scale: "2"), opt).hold == false)
        #expect(FeedPlan.plan(3.9, FeedPlan.State(hold: false, scale: "1"), opt).scale == "4")
        #expect(FeedPlan.plan(8.1, FeedPlan.State(hold: false, scale: "4"), opt).scale == "2")
        #expect(FeedPlan.plan(
            1.0,
            FeedPlan.State(hold: false, scale: "4"),
            FeedPlan.Options(speed: 1, maxSpeed: "4", bytes: FeedConstants.maxBytes)
        ).hold == false)
        #expect(FeedPlan.plan(
            1.0,
            FeedPlan.State(hold: false, scale: "4"),
            FeedPlan.Options(speed: 1, maxSpeed: "4", bytes: FeedConstants.maxBytes + 1)
        ).hold == true)
    }

    @Test("AC-404 4-pane 4x simulation: ahead-of-T bytes reaches ~4.00x (within 2%) with 0 waiting ticks; web rule stalls near ~1.22x")
    func fourPane4xSimulation() {
        let native = simulateFourPane4x(countTotalBytes: false)
        #expect(abs(native.effectiveSpeed - 4.0) <= 4.0 * 0.02, "native effectiveSpeed=\(native.effectiveSpeed)")
        #expect(native.waitingTicks == 0, "native waitingTicks=\(native.waitingTicks)")

        let web = simulateFourPane4x(countTotalBytes: true)
        #expect(web.waitingTicks > 0, "web rule should stall and wait")
        #expect(web.effectiveSpeed < 1.5, "web rule effectiveSpeed=\(web.effectiveSpeed) should stall near ~1.22x")
        #expect(abs(web.effectiveSpeed - 1.22) <= 0.15, "web rule effectiveSpeed=\(web.effectiveSpeed)")
    }
}
