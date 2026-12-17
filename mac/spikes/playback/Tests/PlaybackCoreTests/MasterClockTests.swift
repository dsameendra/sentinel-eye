// Case-for-case port of tools/test_masterclock.mjs (the web master clock), run against the Swift port in
// Sources/PlaybackCore/MasterClock.swift. Case names are the .mjs names verbatim, so
//     node tools/test_masterclock.mjs   and   swift test
// can be compared line by line. One @Test runs the whole file in the same order so the printed PASS/FAIL list
// reads like the .mjs output; every case is also an #expect.
import Foundation
import Testing
@testable import PlaybackCore

private var passed = 0, failed = 0
private func check(_ name: String, _ ok: Bool, _ extra: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
    if ok { passed += 1 } else { failed += 1 }
    print("\(ok ? "PASS" : "FAIL") \(name)\(extra.isEmpty ? "" : "  [\(extra)]")")
    #expect(ok, Comment(rawValue: name), sourceLocation: sourceLocation)
}
private func near(_ a: Double, _ b: Double, _ eps: Double = 1e-9) -> Bool { abs(a - b) < eps }
private let T = 1_800_000_000.0
private func fps15(_ from: Double, _ n: Int) -> [Double] { (0..<n).map { from + Double($0) / 15 } }

@Test func masterClockPort() {
    passed = 0; failed = 0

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
    c.setWaiting(true); c.setWaiting(true); now = 30000; c.setWaiting(false)
    check("setWaiting is idempotent", near(c.time(), T + 101))

    // ---- frame selection
    let times = fps15(T, 30)
    check("frameAt: exact frame time", frameAt(times, T + 3.0 / 15) == 3)
    check("frameAt: between frames -> the earlier", frameAt(times, T + 3.5 / 15) == 3)
    check("frameAt: 1 ms early still counts as the frame (label rounding)", frameAt(times, T + 5.0 / 15 - 0.001) == 5)
    check("frameAt: before the first -> -1", frameAt(times, T - 1) == -1)
    check("frameAt: after the last -> the last", frameAt(times, T + 100) == 29)
    check("frameAt: empty", frameAt([], T) == -1)
    check("shownIndex: a first frame a moment after T (calibration scatter) is shown", shownIndex(times, T - 1) == 0)
    check("shownIndex: but not one further off than GAP_S", shownIndex(times, T - GAP_S - 0.5) == -1)
    check("stepTime: next frame", near(stepTime(times, T + 4.0 / 15, 1)!, T + 5.0 / 15))
    check("stepTime: previous frame", near(stepTime(times, T + 4.0 / 15, -1)!, T + 3.0 / 15))
    check("stepTime: from between frames steps from the one shown", near(stepTime(times, T + 4.6 / 15, 1)!, T + 5.0 / 15))
    check("stepTime: none past either end", stepTime(times, T + 29.0 / 15, 1) == nil && stepTime(times, T, -1) == nil)
    // Two panes, 15 fps with different phases: every T picks each pane's newest frame <= T, so they never differ by
    // more than a frame interval.
    let a = fps15(T + 0.01, 300), b = fps15(T + 0.05, 300)
    var worst = 0.0
    var t = T + 1
    while t < T + 19 {
        let ta = a[frameAt(a, t)], tb = b[frameAt(b, t)]
        worst = max(worst, t - ta, t - tb, abs(ta - tb))
        t += 0.013
    }
    check("two panes on one T stay within one frame interval of T and of each other", worst <= 1.0 / 15 + 1e-9, String(format: "%.4f", worst))

    // ---- pane state
    func P(off: Bool = false, first: Double? = T, newest: Double? = T + 10, ended: Bool = false,
           cur: Double? = T + 5, next: Double? = T + 5 + 1.0 / 15, shownOk: Bool = true) -> PaneInfo {
        PaneInfo(off: off, first: first, newest: newest, ended: ended, cur: cur, next: next, shownOk: shownOk)
    }
    check("state ok", paneState(P(), T + 5) == .ok)
    check("state off (error)", paneState(P(off: true), T + 5) == .off)
    check("state connecting (nothing yet)", paneState(P(first: nil, newest: nil, cur: nil, next: nil), T) == .connecting)
    check("state starved: its feed hasn't reached T", paneState(P(newest: T + 4), T + 5) == .starved)
    check("state decoding: the frame for T arrived, not decoded yet", paneState(P(shownOk: false), T + 5) == .decoding)
    check("state gap: its first frame is well after T", paneState(P(first: T + 60), T) == .gap)
    check("state gap: mid-stream recording hole", paneState(P(newest: T + 3700, cur: T, next: T + 3600), T + 30) == .gap)
    check("state: a feed that ended past T is not starved", paneState(P(newest: T + 4, ended: true, cur: T + 4, next: nil), T + 4.5) == .ok)
    check("state: an ended feed far behind T is a gap, not a wait", paneState(P(newest: T + 4, ended: true, cur: T + 4, next: nil), T + 10) == .gap)
    check("aheadWall: media ahead / speed", near(aheadWall(ended: false, newest: T + 10, T: T + 2, speed: 4), 2) && aheadWall(ended: false, newest: T + 10, T: T + 2, speed: 1) == 8)
    check("aheadWall: ended -> infinite, nothing -> 0", aheadWall(ended: true, newest: T + 10, T: T, speed: 1) == .infinity && aheadWall(ended: false, newest: nil, T: T, speed: 1) == 0)

    // ---- strict sync
    func ok(_ ahead: Double = 5) -> (state: PaneStatus, ahead: Double) { (.ok, ahead) }
    check("wait while any pane connects, starves or decodes",
          [PaneStatus.connecting, .starved, .decoding].allSatisfy { shouldWait([ok(), ($0, 0)], waiting: false) })
    check("no wait for panes that are off or in a gap", !shouldWait([ok(), (.off, 0), (.gap, 0)], waiting: false))
    check("hysteresis: once waiting, restart only with resumeAhead buffered everywhere",
          shouldWait([ok(), ok(FEED.resumeAhead / 2)], waiting: true) && !shouldWait([ok(), ok(FEED.resumeAhead / 2)], waiting: false)
              && !shouldWait([ok(), ok(FEED.resumeAhead)], waiting: true))
    check("gapJump: every pane in a gap -> the earliest next footage",
          gapJump([(.gap, T + 50), (.gap, T + 20), (.off, nil)], T) == T + 20)
    check("gapJump: not while any pane has a picture", gapJump([(.gap, T + 50), (.ok, nil)], T) == nil)

    // ---- feed regulation
    check("niceAtLeast / niceAtMost", niceAtLeast(3) == "4" && niceAtLeast(100) == "16" && niceAtMost(3) == "2" && niceAtMost(0.01) == "0.125")
    var f = feedPlan(ahead: 0, cur: FeedState(hold: false, scale: "4"), speed: 1, maxSpeed: "4")
    check("short of footage: fastest the budget allows", f.scale == "4" && !f.hold, "\(f)")
    f = feedPlan(ahead: FEED.steadyAbove + 1, cur: FeedState(hold: false, scale: "4"), speed: 1, maxSpeed: "4")
    check("comfortably ahead: steady 2x the playing speed", f.scale == "2" && !f.hold, "\(f)")
    f = feedPlan(ahead: FEED.holdAbove + 1, cur: FeedState(hold: false, scale: "2"), speed: 1, maxSpeed: "4")
    check("far enough ahead: hold the feed", f.hold)
    f = feedPlan(ahead: (FEED.holdAbove + FEED.resumeBelow) / 2, cur: FeedState(hold: true, scale: "2"), speed: 1, maxSpeed: "4")
    check("hysteresis: a held feed stays held until it falls below resumeBelow", f.hold)
    f = feedPlan(ahead: FEED.resumeBelow - 1, cur: FeedState(hold: true, scale: "2"), speed: 1, maxSpeed: "4")
    check("...then resumes", !f.hold)
    f = feedPlan(ahead: (FEED.boostBelow + FEED.steadyAbove) / 2, cur: FeedState(hold: false, scale: "4"), speed: 1, maxSpeed: "4")
    check("between boost and steady: keeps the current speed (no flapping)", f.scale == "4")
    f = feedPlan(ahead: 0, cur: FeedState(hold: false, scale: "1"), speed: 4, maxSpeed: "4")
    check("4 cameras at 4x: the feed is 4x (never above the budget, never below the playing speed)", f.scale == "4")
    f = feedPlan(ahead: 20, cur: FeedState(hold: false, scale: "16"), speed: 0.25, maxSpeed: "16")
    check("slow playback: steady feed is still at least 1x", f.scale == "1")
    f = feedPlan(ahead: 5, cur: FeedState(hold: false, scale: "16"), speed: 1, maxSpeed: "8")
    check("a feed above the budget is brought under it", Double(f.scale!)! <= 8)
    f = feedPlan(ahead: 0, cur: FeedState(hold: false, scale: "2"), speed: 1, maxSpeed: "4", bytes: FEED.maxBytes + 1)
    check("too much data held: hold whatever the time", f.hold)
    f = feedPlan(ahead: 0, cur: FeedState(hold: false, scale: nil), speed: 1, maxSpeed: "1")
    check("a viewer (1x only) is never asked to go faster", f.scale == "1")

    // ---- decoded-frame bounds
    check("decodeAhead: at least 6 (the AI enhancer takes 5 either side)", decodeAhead(0.125) == 6 && decodeAhead(1) == 6)
    check("decodeAhead: grows with speed, capped at 48", decodeAhead(4) == 24 && decodeAhead(16) == 48)
    let tr = trimDecoded(fps15(T, 40), T + 20.0 / 15, keepBehind: 5, keepAhead: 6)
    check("trimDecoded: keeps 5 behind and 6 ahead of the frame for T", tr.count == 40 - 12 && !tr.contains(15) && !tr.contains(26) && tr.contains(14) && tr.contains(27))
    let sk = skew([T + 9.98, T + 9.95, nil], T + 10)
    check("skew: worst lag behind T and spread across panes", near(sk.max!, 0.05, 1e-6) && near(sk.spread!, 0.03, 1e-6))

    print("\n\(passed)/\(passed + failed) passed")
    #expect(failed == 0)
}

@Test func protocolAndAnnexB() {
    // frame header: key flag + float64 big-endian
    var d = Data([1])
    var bits = (1_792_000_123.456).bitPattern.bigEndian
    d.append(Data(bytes: &bits, count: 8))
    d.append(contentsOf: [0, 0, 0, 1, 0x67, 1, 2, 3, 0, 0, 1, 0x68, 9, 0, 0, 0, 1, 0x65, 0xAA, 0xBB])
    let (h, au) = parseFrame(d)!
    #expect(h.key && h.t == 1_792_000_123.456)
    let cu = convertAccessUnit(au, codec: .h264)
    #expect(cu.key && cu.params.sps == Data([0x67, 1, 2, 3]) && cu.params.pps == Data([0x68, 9]))
    #expect(cu.sample == Data([0, 0, 0, 3, 0x65, 0xAA, 0xBB]))
    #expect(parseNote(#"{"type":"feed","scale":"2","hold":true,"refused":"8"}"#) == .feed(FeedAck(scale: "2", hold: true, refused: "8")))
    #expect(parseNote(#"{"type":"error","message":"x"}"#) == .error("x"))
    #expect(maxSpeedFor(4) == "4" && maxSpeedFor(2) == "8" && maxSpeedFor(1) == "16")
}
