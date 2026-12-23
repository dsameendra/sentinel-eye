// U-40 / AC-405, AC-406, AC-402, F-073, F-083, W-002: the playback controller against a scripted recorder.
//
// Interface required (app, Playback/PlaybackController.swift):
//   @MainActor public final class PlaybackController {
//       init(channels: [String],                       // one pane per camera id, pane index = position
//            connector: @escaping PlaybackConnector,   // one connection per recorder session
//            makeDecoder: @escaping @Sendable (PaneCodec) -> any PaneDecoderProtocol,
//            canChangeFeedSpeed: Bool,                 // false for a viewer
//            utcOffsetMinutes: Int?,                   // recorder offset; nil = unknown
//            now: @escaping @Sendable () -> Double)    // milliseconds, drives MasterClock and the rate limits
//       var focusPane: Int                             // default 0
//       var masterTime: Double { get };  var isPlaying: Bool { get };  var isWaiting: Bool { get }
//       var speed: Double { get }
//       var seekProgress: Double? { get }              // nil when no seek is in progress, else 0...1
//       func seek(to epoch: Double)                    // keeps play/pause; starts paused
//       func play();  func pause();  func setSpeed(_ speed: Double)
//       func step(_ direction: Int) async              // +1 / -1 frame of the focus pane
//       func tick()                                    // once per display frame
//       func close()                                   // closes every connection
//       func shownTime(pane: Int) -> Double?           // time of the frame this pane presents at masterTime
//       func paneStatus(pane: Int) -> PaneStatus
//       func paneFinish(pane: Int) -> PlaybackCloseDisposition?  // how its socket ended, when it did not end normally
//       func paneError(pane: Int) -> String?           // the server's error message
//       func timeLabel(pane: Int) -> TimeLabel? }      // label of the shown frame
import Foundation
import SentinelCore
import XCTest

@testable import SentinelEye

final class PlaybackControllerTests: XCTestCase {
    private let t = 1_792_000_000.0

    @MainActor
    private func make(_ channels: [String] = ["ch1"], operatorRole: Bool = true, offset: Int? = 0,
                      clock: TestClock = TestClock(frozen: true), log: DecoderLog = DecoderLog())
        -> (PlaybackController, FakeRecorder) {
        let rec = FakeRecorder()
        let c = PlaybackController(channels: channels, connector: rec.connector,
                                   makeDecoder: { codec in log.made(codec); return FakePaneDecoder(log: log) },
                                   canChangeFeedSpeed: operatorRole, utcOffsetMinutes: offset, now: { clock.now() })
        return (c, rec)
    }

    @MainActor
    private func finishUp(_ c: PlaybackController, _ rec: FakeRecorder) {
        c.close()
        rec.endAll()
    }

    /// Seeks and waits for one new session per pane.
    @MainActor
    private func seek(_ c: PlaybackController, _ rec: FakeRecorder, to target: Double, panes: Int = 1,
                      file: StaticString = #filePath, line: UInt = #line) async -> [FakeSession] {
        let before = rec.sessions.count
        c.seek(to: target)
        let opened = await tickUntil(c) { rec.sessions.count >= before + panes }
        XCTAssertTrue(opened, "expected \(panes) new session(s)", file: file, line: line)
        var new = Array(rec.sessions.dropFirst(before))
        while new.count < panes {   // placeholders: a missing session fails the assertions instead of crashing the run
            new.append(FakeSession(channel: "ch\(new.count + 1)", start: "", speed: ""))
        }
        return new
    }

    @MainActor
    private func shows(_ c: PlaybackController, _ pane: Int, _ expected: Double?) async -> Bool {
        await tickUntil(c) {
            guard let e = expected, let s = c.shownTime(pane: pane) else { return false }
            return abs(s - e) < 1e-6
        }
    }

    // MARK: sessions and speeds

    @MainActor
    func testSeekOpensOneSessionPerPaneAtTheBudgetSpeed() async throws {
        for (n, speed) in [(1, "16"), (2, "8"), (4, "4")] {
            let ids = (1...n).map { "ch\($0)" }
            let (c, rec) = make(ids)
            let s = await seek(c, rec, to: t + 0.25, panes: n)
            XCTAssertEqual(s.map(\.channel).sorted(), ids)
            XCTAssertEqual(Set(s.map(\.speed)), [speed], "\(n) panes")
            XCTAssertEqual(Set(s.map(\.start)), [SeekPlanner.startString(t + 0.25)])
            XCTAssertEqual(c.masterTime, t + 0.25, accuracy: 1e-6)
            XCTAssertFalse(c.isPlaying, "seek keeps the paused state")
            finishUp(c, rec)
        }
    }

    @MainActor
    func testAViewerConnectsAtSpeed1AndNeverSendsSpeed() async throws {
        let (c, rec) = make(operatorRole: false)
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        XCTAssertEqual(s.speed, "1")
        s.playing(displayFrom: t)
        s.frames(from: t, to: t + 1)     // short of footage: an operator would ask for 16x here
        await tickFor(c, 0.5)
        XCTAssertEqual(s.speedCommands, [], "speed is ignored for viewers and must not be sent")
        s.frames(from: t + 1, to: t + 20)
        let held = await tickUntil(c) { s.sent.contains(.hold) }
        XCTAssertTrue(held, "hold is allowed for every role")
        c.setSpeed(4)
        await tickFor(c)
        XCTAssertEqual(s.speedCommands, [])
    }

    @MainActor
    func testHoldSteadySpeedAndResumeFollowTheFeedPlan() async throws {
        let log = DecoderLog()
        let (c, rec) = make(log: log)
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t, scale: "16")
        let times = s.frames(from: t, to: t + 20)
        let steered = await tickUntil(c) { s.sent.contains(.hold) && s.sent.contains(.speed("2")) }
        XCTAssertTrue(steered, "20 s ahead: hold and drop to 2x, sent \(s.sent)")
        await tickFor(c)
        XCTAssertEqual(s.count(.hold), 1, "a command is sent on change, not every tick")
        XCTAssertEqual(s.count(.speed("2")), 1)
        let landed = await shows(c, 0, frameNotAfter(times, t))
        XCTAssertTrue(landed, "300 frames ahead must not push the frame for T out of the decoded ones")
        XCTAssertLessThanOrEqual(log.decoded, 60, "only a few frames are decoded ahead of T")
        c.seek(to: t + 12)               // still covered; about 8 s ahead, below the 9 s resume line
        let resumed = await tickUntil(c) { s.sent.contains(.resume) }
        XCTAssertTrue(resumed, "sent \(s.sent)")
        XCTAssertEqual(rec.sessions.count, 1)
    }

    @MainActor
    func testARefusedSpeedIsNotAskedAgainFor10Seconds() async throws {
        let clock = TestClock(frozen: true)
        let (c, rec) = make(clock: clock)
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t, scale: "1")
        s.frames(from: t, to: t + 1.5)
        let boosted = await tickUntil(c) { s.count(.speed("16")) == 1 }
        XCTAssertTrue(boosted, "short of footage with 1x granted: ask for 16x, sent \(s.sent)")
        s.push(.note(.feed(scale: "1", hold: false, refused: "16")))
        await tickFor(c, 0.5)
        XCTAssertEqual(s.count(.speed("16")), 1)
        clock.advance(seconds: 9)
        await tickFor(c, 0.3)
        XCTAssertEqual(s.count(.speed("16")), 1, "asked again after 9 s")
        clock.advance(seconds: 2)
        let again = await tickUntil(c) { s.count(.speed("16")) == 2 }
        XCTAssertTrue(again, "after 10 s it is asked again")
    }

    @MainActor
    func testPlayingSpeedDrivesTheMasterClock() async throws {
        let clock = TestClock(frozen: true)
        let (c, rec) = make(clock: clock)
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t)
        let times = s.frames(from: t, to: t + 40)
        _ = await shows(c, 0, frameNotAfter(times, t))
        c.setSpeed(4)
        c.play()
        await tickFor(c, 0.2)
        clock.advance(seconds: 1)
        await tickFor(c, 0.2)
        XCTAssertEqual(c.speed, 4)
        XCTAssertEqual(c.masterTime, t + 4, accuracy: 0.01)
        c.pause()
        clock.advance(seconds: 5)
        await tickFor(c, 0.1)
        XCTAssertEqual(c.masterTime, t + 4, accuracy: 0.01)
    }

    // MARK: pre-roll and landing

    @MainActor
    func testPreRollIsDecodedButNeverShownPastTheTarget() async throws {
        let (c, rec) = make()
        defer { finishUp(c, rec) }
        let target = t + 0.21
        let s = await seek(c, rec, to: target)[0]
        s.playing(displayFrom: target)
        var times: [Double] = []
        for (from, to) in [(target - 20.03, target - 10), (target - 9.99, target - 1), (target - 0.98, target + 2)] {
            times += s.frames(from: from, to: to)
            await tickFor(c, 0.4) {
                if let shown = c.shownTime(pane: 0) { XCTAssertLessThanOrEqual(shown, target + 0.002) }
            }
        }
        let landed = await shows(c, 0, frameNotAfter(times, target))
        XCTAssertTrue(landed, "shown \(String(describing: c.shownTime(pane: 0)))")
        XCTAssertEqual(c.paneStatus(pane: 0), .ok)
        XCTAssertEqual(c.masterTime, target, accuracy: 1e-6)
    }

    @MainActor
    func testALongGOPIsDecodedThroughFromItsOnlyKeyframe() async throws {
        let log = DecoderLog()
        let (c, rec) = make(log: log)
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t)
        let times = s.frames(from: t - 20.01, to: t + 2, keyInterval: 100)   // the recorder's GOP is 14-50 s
        let landed = await tickUntil(c, 10) {
            guard let shown = c.shownTime(pane: 0) else { return false }
            XCTAssertLessThanOrEqual(shown, t + 0.002, "pre-roll shown past T")
            return abs(shown - frameNotAfter(times, t)!) < 1e-6
        }
        XCTAssertTrue(landed, "shown \(String(describing: c.shownTime(pane: 0))), decoded \(log.decoded)")
        XCTAssertGreaterThanOrEqual(log.decoded, 300, "every pre-roll frame has to be decoded")
    }

    @MainActor
    func testARecorderRestartFromAKeyframeIsDecodedAndThePictureNeverJumpsBack() async throws {
        let (c, rec) = make()
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t)
        let before = s.frames(from: t - 3.01, to: t - 0.5)
        _ = await shows(c, 0, before.last)
        var newest = before.last!
        let noJumpBack = {
            guard let shown = c.shownTime(pane: 0) else { return }
            XCTAssertGreaterThanOrEqual(shown, newest - 1e-6, "the picture jumped back")
            newest = max(newest, shown)
        }
        s.frames(from: t - 1.51, to: before.last!)   // restarts at a keyframe, labels already received
        await tickFor(c, 0.4, each: noJumpBack)
        // new footage carries on as delta frames of the restarted GOP: there is no other keyframe to start from
        let after = (0..<38).map { before.last! + Double($0 + 1) / 15 }
        after.forEach { s.frame(at: $0, key: false) }
        let landed = await shows(c, 0, frameNotAfter(after, t))
        XCTAssertTrue(landed, "shown \(String(describing: c.shownTime(pane: 0)))")
    }

    @MainActor
    func testPausedSeekLandsOnTheExactFrameTenTimesOutOfTenOnTwoPanes() async throws {
        let (c, rec) = make(["ch1", "ch2"])
        defer { finishUp(c, rec) }
        var landed = 0
        for i in 0..<10 {
            let target = t - Double(i) * 97.37
            let s = await seek(c, rec, to: target, panes: 2)
            guard s.count == 2 else { break }
            let a = s.first { $0.channel == "ch1" }!
            let b = s.first { $0.channel == "ch2" }!
            a.playing(displayFrom: target)
            b.playing(displayFrom: target)
            let ta = a.frames(from: target - 3.01, to: target + 2)
            let tb = b.frames(from: target - 2.47, to: target + 2, fps: 12)
            let ok = await tickUntil(c) {
                guard let x = c.shownTime(pane: 0), let y = c.shownTime(pane: 1) else { return false }
                return abs(x - frameNotAfter(ta, target)!) < 1e-6 && abs(y - frameNotAfter(tb, target)!) < 1e-6
            }
            if ok { landed += 1 }
        }
        XCTAssertEqual(landed, 10)
    }

    @MainActor
    func testAFirstFrameJustAfterTIsShownAndOneBeyond2SecondsIsAGap() async throws {
        let (c, rec) = make()
        defer { finishUp(c, rec) }
        let near = await seek(c, rec, to: t)[0]
        near.playing(displayFrom: t)
        near.frames(from: t + 1.5, to: t + 3)
        let shown = await shows(c, 0, t + 1.5)
        XCTAssertTrue(shown, "a first frame up to 2 s after T is shown")
        let far = await seek(c, rec, to: t + 1000)[0]
        far.playing(displayFrom: t + 1000)
        far.frames(from: t + 1002.5, to: t + 1004)
        let gap = await tickUntil(c) { c.paneStatus(pane: 0) == .gap }
        XCTAssertTrue(gap, "status \(c.paneStatus(pane: 0))")
        XCTAssertNil(c.shownTime(pane: 0))
        XCTAssertEqual(c.masterTime, t + 1000, accuracy: 1e-6, "paused: no gap jump")
    }

    // MARK: new socket per seek, reuse

    @MainActor
    func testAPaneCoveringTtoTPlus1IsReused() async throws {
        let (c, rec) = make()
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t)
        let times = s.frames(from: t - 2, to: t + 5)
        _ = await shows(c, 0, frameNotAfter(times, t))
        c.seek(to: t + 2)
        let moved = await shows(c, 0, frameNotAfter(times, t + 2))
        XCTAssertTrue(moved)
        await tickFor(c)
        XCTAssertEqual(rec.sessions.count, 1, "covered seek opened a session")
        XCTAssertFalse(s.closed)
        c.seek(to: t + 4.5)              // T + 1 is past the newest frame
        let reopened = await tickUntil(c) { rec.sessions.count == 2 }
        XCTAssertTrue(reopened)
        XCTAssertTrue(s.closed, "the replaced session must be released")
    }

    @MainActor
    func testASeekOpensANewSocketAndIgnoresTheOldOnesLateEvents() async throws {
        let (c, rec) = make()
        defer { finishUp(c, rec) }
        let a = await seek(c, rec, to: t)[0]
        a.playing(displayFrom: t)
        a.frames(from: t - 1, to: t + 1)
        _ = await tickUntil(c) { c.shownTime(pane: 0) != nil }
        let b = await seek(c, rec, to: t + 500)[0]
        XCTAssertTrue(a.closed)
        XCTAssertEqual(b.start, SeekPlanner.startString(t + 500))
        a.frames(from: t + 499, to: t + 501)
        a.push(.finished(.failed, closeCode: nil))
        await tickFor(c, 0.4) { XCTAssertNil(c.shownTime(pane: 0), "old session's picture at the new position") }
        XCTAssertNil(c.paneFinish(pane: 0), "the old session's end must not reach the pane")
        b.playing(displayFrom: t + 500)
        let times = b.frames(from: t + 498.97, to: t + 502)
        let landed = await shows(c, 0, frameNotAfter(times, t + 500))
        XCTAssertTrue(landed)
    }

    // MARK: display_from

    @MainActor
    func testDisplayFromWellBeforeTheTargetMovesTheClockBack() async throws {
        let (c, rec) = make()
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t - 90)
        let moved = await tickUntil(c) { abs(c.masterTime - (t - 90)) < 1e-6 }
        XCTAssertTrue(moved, "master time \(c.masterTime - t)")
        let times = s.frames(from: t - 110, to: t - 85)
        let landed = await shows(c, 0, frameNotAfter(times, t - 90))
        XCTAssertTrue(landed)
    }

    @MainActor
    func testDisplayFromWithinASecondLeavesTheClock() async throws {
        let (c, rec) = make()
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t - 0.5)
        s.frames(from: t - 2, to: t + 2)
        await tickFor(c, 0.4)
        XCTAssertEqual(c.masterTime, t, accuracy: 1e-6)
    }

    // MARK: strict sync, gap jump

    @MainActor
    func testTheClockWaitsForTheSlowestPane() async throws {
        let clock = TestClock(frozen: true)
        let (c, rec) = make(["ch1", "ch2"], clock: clock)
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t, panes: 2)
        c.play()
        s[0].playing(displayFrom: t)
        s[0].frames(from: t - 1, to: t + 10)
        await tickFor(c, 0.3)
        clock.advance(seconds: 2)
        await tickFor(c, 0.3)
        XCTAssertTrue(c.isWaiting)
        XCTAssertEqual(c.masterTime, t, accuracy: 0.01)
        s[1].playing(displayFrom: t)
        s[1].frames(from: t - 1, to: t + 10)
        let running = await tickUntil(c) { !c.isWaiting }
        XCTAssertTrue(running)
        clock.advance(seconds: 1)
        await tickFor(c, 0.2)
        XCTAssertEqual(c.masterTime, t + 1, accuracy: 0.01)
    }

    @MainActor
    func testWhenEveryPaneIsInAGapTheClockJumpsToTheNextFootage() async throws {
        let (c, rec) = make(["ch1", "ch2"])
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t, panes: 2)
        c.play()
        for (i, session) in s.enumerated() {
            session.playing(displayFrom: t)
            session.frames(from: t + 30 + Double(i), to: t + 45)
        }
        let jumped = await tickUntil(c) { abs(c.masterTime - (t + 30)) < 1e-6 }
        XCTAssertTrue(jumped, "master time \(c.masterTime - t)")
    }

    // MARK: frame step

    @MainActor
    func testFrameStepUsesTheFocusPanesNeighbourFrame() async throws {
        let (c, rec) = make(["ch1", "ch2"])
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t, panes: 2)
        let a = s.first { $0.channel == "ch1" }!
        let b = s.first { $0.channel == "ch2" }!
        a.playing(displayFrom: t)
        b.playing(displayFrom: t)
        a.frames(from: t - 2.01, to: t + 2)
        let tb = b.frames(from: t - 2.03, to: t + 2, fps: 12)
        let from = try XCTUnwrap(frameNotAfter(tb, t))
        _ = await shows(c, 1, from)
        c.focusPane = 1
        c.play()
        await c.step(1)
        XCTAssertFalse(c.isPlaying, "a step pauses")
        let next = try XCTUnwrap(tb.first { $0 > from + 0.002 })
        XCTAssertEqual(c.masterTime, next, accuracy: 1e-6)
        let shownNext = await shows(c, 1, next)
        XCTAssertTrue(shownNext)
        await c.step(-1)
        XCTAssertEqual(c.masterTime, from, accuracy: 1e-6)
        XCTAssertEqual(rec.sessions.count, 2, "stepping inside the buffer needs no recorder")
    }

    @MainActor
    func testSteppingBackTwentyFramesStaysInTheBuffer() async throws {
        let (c, rec) = make()
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t)
        let times = s.frames(from: t - 3, to: t + 2)
        var index = try XCTUnwrap(times.lastIndex { $0 <= t + 0.002 })
        _ = await shows(c, 0, times[index])
        for n in 1...20 {
            await c.step(-1)
            index -= 1
            let ok = await shows(c, 0, times[index])
            XCTAssertTrue(ok, "step \(n): shown \(String(describing: c.shownTime(pane: 0))), expected \(times[index])")
            if !ok { break }
        }
        XCTAssertEqual(rec.sessions.count, 1)
    }

    @MainActor
    func testAStepForwardPastTheNewestFrameWaitsForItToArrive() async throws {
        let (c, rec) = make(clock: TestClock())
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t)
        let times = s.frames(from: t - 1, to: t)
        _ = await shows(c, 0, times.last)
        let next = times.last! + 1.0 / 15
        let step = Task { await c.step(1) }
        try await Task.sleep(for: .milliseconds(500))
        s.frame(at: next, key: false)
        await step.value
        XCTAssertEqual(c.masterTime, next, accuracy: 1e-6)
    }

    @MainActor
    func testAStepForwardGivesUpAfterAbout3Seconds() async throws {
        let (c, rec) = make(clock: TestClock())
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t)
        let times = s.frames(from: t - 1, to: t)
        _ = await shows(c, 0, times.last)
        let started = ContinuousClock.now
        await c.step(1)
        let elapsed = ContinuousClock.now - started
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(2800))
        XCTAssertLessThanOrEqual(elapsed, .milliseconds(4500))
        XCTAssertEqual(c.masterTime, t, accuracy: 1e-6, "nothing arrived: T stays")
        XCTAssertEqual(rec.sessions.count, 1)
    }

    @MainActor
    func testAStepBackBeyondTheBufferReopensJustBefore() async throws {
        let (c, rec) = make()
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t)
        s.frames(from: t, to: t + 2)
        _ = await shows(c, 0, t)
        await c.step(-1)
        let reopened = await tickUntil(c) { rec.sessions.count == 2 }
        XCTAssertTrue(reopened)
        XCTAssertTrue(s.closed)
        XCTAssertEqual(rec.sessions.last?.start, SeekPlanner.startString(t - 1.0 / 15))
        XCTAssertEqual(c.masterTime, t - 1.0 / 15, accuracy: 1e-6)
        XCTAssertFalse(c.isPlaying)
    }

    // MARK: ended and failed sessions

    @MainActor
    func testAnEndedFeedIsReopenedAtTNearItsEndAtMostEvery5Seconds() async throws {
        let clock = TestClock(frozen: true)
        let (c, rec) = make(clock: clock)
        defer { finishUp(c, rec) }
        let a = await seek(c, rec, to: t)[0]
        a.playing(displayFrom: t)
        a.frames(from: t, to: t + 1.5)
        a.finish(.feedEnded, code: 1000)
        await tickFor(c, 0.4)
        XCTAssertEqual(rec.sessions.count, 1, "paused: nothing to reopen for")
        c.play()
        let second = await tickUntil(c) { rec.sessions.count == 2 }
        XCTAssertTrue(second)
        guard rec.sessions.count == 2 else { return }
        let b = rec.sessions[1]
        XCTAssertEqual(b.start, SeekPlanner.startString(t))
        b.playing(displayFrom: t)
        b.frames(from: t, to: t + 1.5)
        b.finish(.feedEnded, code: 1000)
        await tickFor(c, 0.4)
        XCTAssertEqual(rec.sessions.count, 2, "a session that keeps closing must not spin")
        clock.advance(seconds: 4)
        await tickFor(c, 0.4)
        XCTAssertEqual(rec.sessions.count, 2)
        clock.advance(seconds: 1.5)
        let third = await tickUntil(c) { rec.sessions.count == 3 }
        XCTAssertTrue(third)
    }

    @MainActor
    func testAFailedPaneDoesNotHoldTheOthersAndIsNotReopened() async throws {
        for finish in [PlaybackCloseDisposition.cannotOpen, .notSignedIn, .forbidden, .failed] {
            let clock = TestClock(frozen: true)
            let (c, rec) = make(["ch1", "ch2"], clock: clock)
            let s = await seek(c, rec, to: t, panes: 2)
            let a = s.first { $0.channel == "ch1" }!
            let b = s.first { $0.channel == "ch2" }!
            c.play()
            b.finish(finish)
            a.playing(displayFrom: t)
            a.frames(from: t - 1, to: t + 10)
            let noticed = await tickUntil(c) { c.paneFinish(pane: 1) == finish && !c.isWaiting }
            XCTAssertTrue(noticed, "\(finish): \(String(describing: c.paneFinish(pane: 1))) waiting \(c.isWaiting)")
            XCTAssertEqual(c.paneStatus(pane: 1), .off)
            XCTAssertNil(c.paneFinish(pane: 0))
            clock.advance(seconds: 6)
            await tickFor(c, 0.3)
            XCTAssertEqual(c.masterTime, t + 6, accuracy: 0.01)
            XCTAssertEqual(rec.sessions.filter { $0.channel == "ch2" }.count, 1, "\(finish) was reopened")
            finishUp(c, rec)
        }
    }

    @MainActor
    func testAServerErrorIsKeptPerPane() async throws {
        let clock = TestClock(frozen: true)
        let (c, rec) = make(clock: clock)
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        c.play()
        s.push(.note(.error("all playback sessions in use")))
        s.finish(.feedEnded, code: 1000)
        let noticed = await tickUntil(c) { c.paneError(pane: 0) == "all playback sessions in use" }
        XCTAssertTrue(noticed)
        XCTAssertEqual(c.paneStatus(pane: 0), .off)
        clock.advance(seconds: 20)
        await tickFor(c, 0.3)
        XCTAssertEqual(rec.sessions.count, 1, "an errored pane is not reopened by itself")
    }

    @MainActor
    func testALongPauseWhileBusyKeepsReadingAndHolds() async throws {
        let clock = TestClock(frozen: true)
        let (c, rec) = make(clock: clock)
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t)
        s.frames(from: t, to: t + 200)   // 3000 frames keep arriving while paused
        let drained = await tickUntil(c, 15) { s.consumed == 3001 }
        XCTAssertTrue(drained, "paused, the socket must still be read (else the pong and server pings stall): \(s.consumed)")
        XCTAssertTrue(s.sent.contains(.hold))
        clock.advance(seconds: 60)
        await tickFor(c, 0.3)
        XCTAssertEqual(rec.sessions.count, 1)
        XCTAssertFalse(s.closed)
        XCTAssertNil(c.paneFinish(pane: 0))
    }

    // MARK: labels, progress, decoder, close

    @MainActor
    func testTimeLabelsComeFromTheFrameTimeAndTheSegment() async throws {
        let (c, rec) = make(offset: 330)
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        XCTAssertNil(c.timeLabel(pane: 0))
        s.playing(displayFrom: t, source: "anchor")
        let times = s.frames(from: t - 40, to: t - 30)    // pre-roll only so far
        _ = await shows(c, 0, times.last)
        let seg = PlaybackSegment(codec: "h264", timeSource: "anchor", approx: true, displayFrom: t, firstUTC: t, boundS: 1)
        let label = try XCTUnwrap(c.timeLabel(pane: 0))
        XCTAssertEqual(label, TimeLabel(frameTime: times.last!, segment: seg, utcOffsetMinutes: 330),
                       "a pre-roll frame carries its own time, not the requested one")
        XCTAssertTrue(label.text.hasPrefix("≈ "))
        XCTAssertEqual(label.explanation, TimeLabel.approximateExplanation)
    }

    @MainActor
    func testNoLabelWithoutTheRecordersOffset() async throws {
        let (c, rec) = make(offset: nil)
        defer { finishUp(c, rec) }
        let s = await seek(c, rec, to: t)[0]
        s.playing(displayFrom: t)
        let times = s.frames(from: t - 1, to: t + 1)
        _ = await shows(c, 0, frameNotAfter(times, t))
        XCTAssertNil(c.timeLabel(pane: 0))
    }

    @MainActor
    func testASeekReportsProgressThroughThePreRoll() async throws {
        let (c, rec) = make()
        defer { finishUp(c, rec) }
        XCTAssertNil(c.seekProgress)
        let s = await seek(c, rec, to: t)[0]
        XCTAssertEqual(c.seekProgress, 0)
        s.playing(displayFrom: t)
        s.frames(from: t - 50, to: t - 25)
        let half = await tickUntil(c) { abs((c.seekProgress ?? -1) - 0.5) < 0.02 }
        XCTAssertTrue(half, "progress \(String(describing: c.seekProgress))")
        s.frames(from: t - 25, to: t + 2)
        let done = await tickUntil(c) { c.seekProgress == nil }
        XCTAssertTrue(done, "progress \(String(describing: c.seekProgress))")
    }

    @MainActor
    func testTheDecoderIsBuiltForTheSegmentsCodec() async throws {
        for (name, codec) in [("h264", PaneCodec.h264), ("hevc", PaneCodec.hevc)] {
            let log = DecoderLog()
            let (c, rec) = make(log: log)
            let s = await seek(c, rec, to: t)[0]
            s.playing(displayFrom: t, codec: name)
            s.frames(from: t - 1, to: t + 1)
            let made = await tickUntil(c) { log.decoded > 0 }
            XCTAssertTrue(made)
            XCTAssertEqual(log.codecs.last, codec)
            finishUp(c, rec)
        }
    }

    @MainActor
    func testCloseReleasesEverySession() async throws {
        let (c, rec) = make(["ch1", "ch2"])
        let s = await seek(c, rec, to: t, panes: 2)
        c.close()
        XCTAssertEqual(s.map(\.closed), [true, true])
        rec.endAll()
    }
}
