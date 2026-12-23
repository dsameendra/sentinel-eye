// U-40 review, fix round 1: an unusable seek time, a restart record left behind by a seek, the speed budget, the
// queued message, and the picture an earlier session of a pane already made.
import Foundation
import SentinelCore
import XCTest

@testable import SentinelEye

/// Holds the decode queue inside `decode` while closed.
private final class Gate: @unchecked Sendable {
    private let condition = NSCondition()
    private var closed = false
    private var held = false
    var isHolding: Bool { condition.withLock { held } }
    func close() { condition.withLock { closed = true } }
    func open() {
        condition.withLock {
            closed = false
            condition.broadcast()
        }
    }
    func pass() {
        condition.withLock {
            while closed {
                held = true
                condition.wait()
            }
            held = false
        }
    }
}

private final class GatedDecoder: PaneDecoderProtocol, @unchecked Sendable {
    private let inner: FakePaneDecoder
    private let gate: Gate
    private let fails: @Sendable (Double) -> Bool
    init(log: DecoderLog, gate: Gate, fails: @escaping @Sendable (Double) -> Bool) {
        inner = FakePaneDecoder(log: log)
        self.gate = gate
        self.fails = fails
    }
    var parameterSetGeneration: Int { 0 }
    func decode(_ frame: PlaybackFrame, into store: PaneStore) throws {
        gate.pass()
        if fails(frame.time) { throw PaneDecoderError.decodeFailed(-1) }
        try inner.decode(frame, into: store)
    }
    func reset() { inner.reset() }
}

final class PlaybackControllerFixTests: XCTestCase {
    private let t = 1_792_000_000.0

    @MainActor
    private func make(channels: [String] = ["ch1"], gate: Gate = Gate(), log: DecoderLog = DecoderLog(),
                      fails: @escaping @Sendable (Double) -> Bool = { _ in false })
        -> (PlaybackController, FakeRecorder) {
        let rec = FakeRecorder()
        let clock = TestClock(frozen: true)
        let c = PlaybackController(channels: channels, connector: rec.connector,
                                   makeDecoder: { _ in GatedDecoder(log: log, gate: gate, fails: fails) },
                                   canChangeFeedSpeed: true, utcOffsetMinutes: 0, now: { clock.now() })
        return (c, rec)
    }

    @MainActor
    func testASeekToAnUnusableTimeDoesNothing() {
        let (c, rec) = make()
        defer { c.close() }
        for bad in [1e300, -1e300, 1e11, Double.infinity, Double.nan] {
            c.seek(to: bad)
        }
        XCTAssertTrue(rec.sessions.isEmpty)
        XCTAssertEqual(c.masterTime, 0)
    }

    /// Lets the decode queue finish, without ticking.
    @MainActor
    private func settle(_ log: DecoderLog) async throws {
        var seen = -1
        while seen != log.decoded {
            seen = log.decoded
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Going back to A restarts decoding for it; B is asked for before A is ever shown, and decoding toward B
    /// evicts A again with nothing shown in between. Back at A, it must be decoded once more.
    @MainActor
    func testARestartRecordLeftBySeekingAwayDoesNotBlankTheFrame() async throws {
        let gate = Gate()
        let log = DecoderLog()
        let (c, rec) = make(gate: gate, log: log)
        defer { gate.open(); c.close(); rec.endAll() }
        c.seek(to: t)
        let s = rec.sessions[0]
        s.playing(displayFrom: t)
        let times = s.frames(from: t, to: t + 20, keyInterval: 100)
        let a = times[2], b = times[200]
        let buffered = await tickUntil(c) { s.consumed == 1 + times.count }
        XCTAssertTrue(buffered)
        c.seek(to: b)
        let atB = await tickUntil(c) { c.shownTime(pane: 0) == b }
        XCTAssertTrue(atB)
        try await settle(log)

        gate.close()
        c.seek(to: a)
        let restarting = await tickUntil(c) { gate.isHolding }
        XCTAssertTrue(restarting, "going back to A did not restart decoding")
        c.seek(to: b)
        gate.open()
        try await settle(log)
        for _ in 0..<2 {
            c.tick()
            try await settle(log)
        }
        XCTAssertNil(c.shownTime(pane: 0), "B was reached too early for this test")

        c.seek(to: a)
        let atA = await tickUntil(c) { c.shownTime(pane: 0) == a }
        XCTAssertTrue(atA, "status \(c.paneStatus(pane: 0)), shown \(String(describing: c.shownTime(pane: 0)))")
        XCTAssertEqual(rec.sessions.count, 1)
    }

    @MainActor
    func testSpeedsAboveTheRecorderBudgetAreRefused() {
        for (panes, most) in [(1, 16.0), (2, 8.0), (3, 4.0), (4, 4.0)] {
            let (c, _) = make(channels: (0..<panes).map { "ch\($0)" })
            XCTAssertTrue(c.setSpeed(most), "\(panes) panes at \(most)x")
            XCTAssertFalse(c.setSpeed(most * 2), "\(panes) panes at \(most * 2)x")
            XCTAssertEqual(c.speed, most)
            c.close()
        }
    }

    @MainActor
    func testAQueuedPaneSaysSoUntilItPlays() async throws {
        let (c, rec) = make()
        defer { c.close(); rec.endAll() }
        c.seek(to: t)
        let s = rec.sessions[0]
        XCTAssertNil(c.paneQueued(pane: 0))
        s.push(.note(.queued(busy: 4, limit: 3)))
        let queued = await tickUntil(c) { c.paneQueued(pane: 0) != nil }
        XCTAssertTrue(queued)
        XCTAssertEqual(c.paneQueued(pane: 0)?.busy, 4)
        XCTAssertEqual(c.paneQueued(pane: 0)?.limit, 3)
        s.playing(displayFrom: t)
        let playing = await tickUntil(c) { c.paneQueued(pane: 0) == nil }
        XCTAssertTrue(playing)
        XCTAssertNil(c.paneQueued(pane: 7))
    }

    /// The camera has decoded before, so one bad keyframe in a new session is not "this can't be decoded".
    @MainActor
    func testABadKeyframeAfterAReopenIsNotReportedAsUndecodable() async throws {
        let bad = t + 500
        let (c, rec) = make(fails: { abs($0 - bad) < 1e-6 })
        defer { c.close(); rec.endAll() }
        c.seek(to: t)
        rec.sessions[0].playing(displayFrom: t)
        rec.sessions[0].frames(from: t - 1, to: t + 1.5, keyInterval: 100)
        let shown = await tickUntil(c) { c.shownTime(pane: 0) != nil }
        XCTAssertTrue(shown)

        c.seek(to: bad)
        XCTAssertEqual(rec.sessions.count, 2)
        let s = rec.sessions[1]
        s.playing(displayFrom: bad)
        let times = s.frames(from: bad, to: bad + 2, keyInterval: 100)
        let read = await tickUntil(c) { s.consumed == 1 + times.count }
        XCTAssertTrue(read)
        await tickFor(c) {
            XCTAssertNil(c.paneError(pane: 0))
        }
        let more = s.frames(from: bad + 2, to: bad + 4, keyInterval: 100)
        let readMore = await tickUntil(c) { s.consumed == 1 + times.count + more.count }
        XCTAssertTrue(readMore)
        c.seek(to: bad + 2.5)
        XCTAssertEqual(rec.sessions.count, 2)
        let recovered = await tickUntil(c) { c.shownTime(pane: 0) != nil }
        XCTAssertTrue(recovered, "status \(c.paneStatus(pane: 0))")
        XCTAssertNil(c.paneError(pane: 0))
    }
}
