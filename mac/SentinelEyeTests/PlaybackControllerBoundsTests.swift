// U-40: what the frozen controller tests' decoder cannot show. The real `VideoToolboxPaneDecoder` trims the store
// around each frame it decodes, a server may ignore "hold", and a frame may fail to decode.
import Foundation
import SentinelCore
import XCTest

@testable import SentinelEye

/// The frozen fake plus the two things the real decoder does: trim after every frame, and fail on a bad one.
private final class RealisticDecoder: PaneDecoderProtocol, @unchecked Sendable {
    private let inner: FakePaneDecoder
    private let fails: @Sendable (Double) -> Bool
    init(log: DecoderLog, fails: @escaping @Sendable (Double) -> Bool) {
        inner = FakePaneDecoder(log: log)
        self.fails = fails
    }
    var parameterSetGeneration: Int { 0 }
    func decode(_ frame: PlaybackFrame, into store: PaneStore) throws {
        if fails(frame.time) { throw PaneDecoderError.decodeFailed(-1) }
        try inner.decode(frame, into: store)
        store.trimDecoded(at: frame.time)
    }
    func reset() { inner.reset() }
}

final class PlaybackControllerBoundsTests: XCTestCase {
    private let t = 1_792_000_000.0

    @MainActor
    private func make(log: DecoderLog, clock: TestClock,
                      fails: @escaping @Sendable (Double) -> Bool = { _ in false }) -> (PlaybackController, FakeRecorder) {
        let rec = FakeRecorder()
        let c = PlaybackController(channels: ["ch1"], connector: rec.connector,
                                   makeDecoder: { _ in RealisticDecoder(log: log, fails: fails) },
                                   canChangeFeedSpeed: true, utcOffsetMinutes: 0, now: { clock.now() })
        return (c, rec)
    }

    @MainActor
    private func started(_ c: PlaybackController, _ rec: FakeRecorder) async -> FakeSession {
        c.seek(to: t)
        _ = await tickUntil(c) { !rec.sessions.isEmpty }
        let s = rec.sessions[0]
        s.playing(displayFrom: t)
        return s
    }

    /// Plays in display-sized steps: every frame for T must be the one shown, with no decoding done twice.
    @MainActor
    func testFastPlaybackWithATrimmingDecoderShowsTheFrameForTWithoutRestarting() async throws {
        for speed in [2.0, 4, 8, 16] {
            let log = DecoderLog()
            let clock = TestClock(frozen: true)
            let (c, rec) = make(log: log, clock: clock)
            let s = await started(c, rec)
            let times = s.frames(from: t, to: t + 40)
            c.setSpeed(speed)
            c.play()
            let primed = await tickUntil(c) { !c.isWaiting && c.shownTime(pane: 0) != nil }
            XCTAssertTrue(primed, "\(speed)x")
            for step in 1...20 {
                clock.advance(seconds: 0.05)
                let landed = await tickUntil(c) {
                    !c.isWaiting && c.shownTime(pane: 0) == frameNotAfter(times, c.masterTime)
                }
                XCTAssertTrue(landed, "\(speed)x step \(step): T+\(c.masterTime - t), shown "
                              + "\(String(describing: c.shownTime(pane: 0).map { $0 - self.t }))")
                if !landed { break }
            }
            XCTAssertEqual(c.masterTime, t + speed, accuracy: 0.01, "\(speed)x: the clock waited")
            let needed = times.filter { $0 <= c.masterTime }.count + 48
            XCTAssertLessThanOrEqual(log.decoded, needed, "\(speed)x: frames were decoded again")
            c.close()
            rec.endAll()
        }
    }

    @MainActor
    func testAServerThatIgnoresHoldIsClosedInsteadOfFillingMemory() async throws {
        let (c, rec) = make(log: DecoderLog(), clock: TestClock(frozen: true))
        defer { c.close(); rec.endAll() }
        let s = await started(c, rec)
        let unit = Data(count: 1 << 20)
        for i in 0..<(2 * FeedConstants.maxBytes / unit.count + 8) {
            s.push(.frame(PlaybackFrame(isKeyframe: i % 30 == 0, time: t + Double(i) / 15, accessUnit: unit)))
        }
        // no ticks: the cap holds even when nothing is drawn
        let deadline = ContinuousClock.now + .seconds(5)
        while !s.closed && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(s.closed, "consumed \(s.consumed)")
        XCTAssertNil(c.paneFinish(pane: 0), "an overfull feed is reopened later, not failed")
        XCTAssertNil(c.paneError(pane: 0))
    }

    @MainActor
    func testACorruptFrameDoesNotHoldTheClockUntilTheEndOfPlayback() async throws {
        let log = DecoderLog()
        let clock = TestClock(frozen: true)
        let bad = t + 1
        let (c, rec) = make(log: log, clock: clock, fails: { abs($0 - bad) < 1e-6 })
        defer { c.close(); rec.endAll() }
        let s = await started(c, rec)
        let times = s.frames(from: t, to: t + 6)   // keyframes every 2 s
        c.play()
        _ = await tickUntil(c) { !c.isWaiting && c.shownTime(pane: 0) != nil }
        for _ in 0..<60 {
            clock.advance(seconds: 0.05)
            let running = await tickUntil(c, 2) { !c.isWaiting }
            XCTAssertTrue(running, "stuck at T+\(c.masterTime - t)")
            if !running { return }
        }
        let landed = await tickUntil(c) { c.shownTime(pane: 0) == frameNotAfter(times, c.masterTime) }
        XCTAssertTrue(landed, "decoding did not pick up at the next keyframe")
        XCTAssertEqual(c.masterTime, t + 3, accuracy: 0.01)
        XCTAssertNil(c.paneError(pane: 0))
    }

    /// The recorder's GOP is 14-50 s: a frame lost early in one must not send decoding round again for each later
    /// frame of it.
    @MainActor
    func testACorruptFrameInALongGOPIsNotDecodedAroundAgain() async throws {
        let log = DecoderLog()
        let clock = TestClock(frozen: true)
        let bad = t + 1
        let (c, rec) = make(log: log, clock: clock, fails: { abs($0 - bad) < 1e-6 })
        defer { c.close(); rec.endAll() }
        let s = await started(c, rec)
        // past the last T by more than the 1 s a waiting clock needs before it restarts
        let times = s.frames(from: t, to: t + 22, keyInterval: 100)
        c.play()
        _ = await tickUntil(c) { !c.isWaiting && c.shownTime(pane: 0) != nil }
        for _ in 0..<76 {
            clock.advance(seconds: 0.25)
            let running = await tickUntil(c, 2) { !c.isWaiting }
            XCTAssertTrue(running, "stuck at T+\(c.masterTime - t)")
            if !running { return }
        }
        XCTAssertEqual(c.masterTime, t + 19, accuracy: 0.01)
        XCTAssertLessThanOrEqual(log.decoded, times.count, "frames were decoded again")
        let shown = try XCTUnwrap(c.shownTime(pane: 0))
        XCTAssertTrue(shown > t + 0.5 && shown < bad, "the last good picture stays, shown T+\(shown - t)")
        XCTAssertNil(c.paneError(pane: 0))
    }

    @MainActor
    func testADecoderThatNeverProducesAPictureReportsAnError() async throws {
        let (c, rec) = make(log: DecoderLog(), clock: TestClock(frozen: true), fails: { _ in true })
        defer { c.close(); rec.endAll() }
        let s = await started(c, rec)
        s.frames(from: t - 1, to: t + 1, keyInterval: 100)
        let reported = await tickUntil(c) { c.paneError(pane: 0) != nil }
        XCTAssertTrue(reported, "status \(c.paneStatus(pane: 0))")
        XCTAssertEqual(c.paneStatus(pane: 0), .off)
    }

    /// Past 48 MB the footage behind T goes, never the frame on screen, even with a keyframe already decoded
    /// beyond it.
    @MainActor
    func testTheByteCapNeverDropsTheFrameOnScreen() async throws {
        let log = DecoderLog()
        let (c, rec) = make(log: log, clock: TestClock(frozen: true))
        defer { c.close(); rec.endAll() }
        let s = await started(c, rec)
        let first = s.frames(from: t - 1, to: t + 0.2, keyInterval: 100)
        let second = s.frames(from: t + 0.2, to: t + 1, keyInterval: 100)   // its keyframe is just past T
        let at = try XCTUnwrap(first.lastIndex { $0 <= t + 0.002 })
        let primed = await tickUntil(c) { c.shownTime(pane: 0) == first[at] && log.decoded > first.count }
        XCTAssertTrue(primed, "decoded \(log.decoded)")
        let unit = Data(count: 1 << 20)
        let large = 60
        for i in 1...large {
            s.push(.frame(PlaybackFrame(isKeyframe: false, time: second.last! + Double(i) / 15, accessUnit: unit)))
        }
        let drained = await tickUntil(c) { s.consumed == 1 + first.count + second.count + large }
        XCTAssertTrue(drained, "consumed \(s.consumed)")
        await tickFor(c) {
            XCTAssertEqual(c.shownTime(pane: 0), first[at])
        }
        XCTAssertEqual(c.masterTime, t, accuracy: 1e-6)
        XCTAssertFalse(s.closed, "below twice the cap")
        await c.step(-1)
        let stepped = await tickUntil(c) { c.shownTime(pane: 0) == first[at - 1] }
        XCTAssertTrue(stepped)
        XCTAssertEqual(rec.sessions.count, 1)
    }
}
