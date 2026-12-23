// U-40 / AC-405, F-073, F-071: the pure decisions of a seek (port of playback.js seekTo / stepFrame / _onSegment).
//
// Interface required (SentinelCore, Playback/SeekPlanner.swift):
//   public struct PaneBuffer: Equatable, Sendable { var sessionOpen: Bool; var first: Double?; var newest: Double?
//       init(sessionOpen: Bool, first: Double?, newest: Double?) }
//   public enum SeekPlanner {
//       static func canReuse(_ pane: PaneBuffer, for target: Double) -> Bool
//       static func panesNeedingSession(_ panes: [PaneBuffer], target: Double) -> [Int]
//       static func rewindTarget(displayFrom: Double, seekTarget: Double, masterTime: Double) -> Double?
//       enum Step: Equatable, Sendable { case move(to: Double), waitForNext, reopen(at: Double), none }
//       static func step(times: [Double], from: Double, direction: Int, sessionOpen: Bool) -> Step
//       static let nextFrameTimeout: Duration
//       static func startString(_ epoch: Double) -> String          // as Date.toISOString(): ...:ss.SSSZ
//       static func progress(first: Double?, newest: Double?, target: Double) -> Double }   // 0...1
import Foundation
import Testing

@testable import SentinelCore

@Suite("SeekPlanner")
struct SeekPlannerTests {
    let t = 1_792_000_000.0

    func open(_ first: Double, _ newest: Double) -> PaneBuffer { PaneBuffer(sessionOpen: true, first: first, newest: newest) }

    @Test("a pane holding T..T+1 on an open session is reused")
    func reuse() {
        #expect(SeekPlanner.canReuse(open(t - 10, t + 10), for: t))
        #expect(SeekPlanner.canReuse(open(t, t + 1), for: t), "exactly T..T+1")
        #expect(SeekPlanner.canReuse(open(t + 0.0015, t + 0.9985), for: t), "within EPS (2 ms) at both ends")
    }

    @Test("a pane that lacks either end, has no frames or no session needs a new one")
    func noReuse() {
        #expect(!SeekPlanner.canReuse(open(t + 0.01, t + 10), for: t), "starts after T")
        #expect(!SeekPlanner.canReuse(open(t - 10, t + 0.99), for: t), "T+1 not buffered")
        #expect(!SeekPlanner.canReuse(open(t - 100, t - 50), for: t), "behind")
        #expect(!SeekPlanner.canReuse(PaneBuffer(sessionOpen: true, first: nil, newest: nil), for: t))
        #expect(!SeekPlanner.canReuse(PaneBuffer(sessionOpen: false, first: t - 10, newest: t + 10), for: t))
    }

    @Test("panesNeedingSession returns the indexes of the panes that cannot be reused, in order")
    func needing() {
        let panes = [open(t - 10, t + 10), open(t - 10, t), PaneBuffer(sessionOpen: false, first: nil, newest: nil),
                     open(t - 1, t + 2)]
        #expect(SeekPlanner.panesNeedingSession(panes, target: t) == [1, 2])
        #expect(SeekPlanner.panesNeedingSession([], target: t) == [])
    }

    @Test("display_from more than 1 s before the seek target and before T moves the clock back")
    func rewind() {
        #expect(SeekPlanner.rewindTarget(displayFrom: t - 90, seekTarget: t, masterTime: t) == t - 90)
        #expect(SeekPlanner.rewindTarget(displayFrom: t - 1.001, seekTarget: t, masterTime: t) == t - 1.001)
        #expect(SeekPlanner.rewindTarget(displayFrom: t - 1, seekTarget: t, masterTime: t) == nil, "not strictly < target - 1")
        #expect(SeekPlanner.rewindTarget(displayFrom: t - 0.5, seekTarget: t, masterTime: t) == nil)
        #expect(SeekPlanner.rewindTarget(displayFrom: t, seekTarget: t, masterTime: t) == nil)
        #expect(SeekPlanner.rewindTarget(displayFrom: t - 5, seekTarget: t, masterTime: t - 20) == nil,
                "the clock is already earlier: it is never moved forward")
    }

    @Test("frame step forward: the next received frame, else wait on an open session, else nothing")
    func stepForward() {
        let times = [t, t + 0.1, t + 0.2]
        #expect(SeekPlanner.step(times: times, from: t + 0.1, direction: 1, sessionOpen: true) == .move(to: t + 0.2))
        #expect(SeekPlanner.step(times: times, from: t + 0.15, direction: 1, sessionOpen: false) == .move(to: t + 0.2))
        #expect(SeekPlanner.step(times: times, from: t + 0.2, direction: 1, sessionOpen: true) == .waitForNext)
        #expect(SeekPlanner.step(times: times, from: t + 0.2, direction: 1, sessionOpen: false) == .none)
        #expect(SeekPlanner.step(times: [], from: t, direction: 1, sessionOpen: true) == .waitForNext)
        #expect(SeekPlanner.nextFrameTimeout == .seconds(3))
    }

    @Test("frame step back: the previous frame, else re-open just before (T - 1/15)")
    func stepBack() {
        let times = [t, t + 0.1, t + 0.2]
        #expect(SeekPlanner.step(times: times, from: t + 0.2, direction: -1, sessionOpen: true) == .move(to: t + 0.1))
        #expect(SeekPlanner.step(times: times, from: t + 0.1, direction: -1, sessionOpen: false) == .move(to: t))
        for open in [true, false] {
            guard case .reopen(let at) = SeekPlanner.step(times: times, from: t, direction: -1, sessionOpen: open) else {
                Issue.record("stepping back from the oldest frame must re-open (sessionOpen \(open))"); continue
            }
            #expect(abs(at - (t - 1.0 / 15)) < 1e-6)
        }
        guard case .reopen = SeekPlanner.step(times: [], from: t, direction: -1, sessionOpen: true) else {
            Issue.record("no frames at all: re-open"); return
        }
    }

    @Test("start parameter: UTC ISO 8601 with milliseconds and Z, as the web client sends it")
    func startString() throws {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for s in ["2026-01-02T03:04:05.250Z", "2026-01-02T23:59:59.500Z", "2026-03-29T00:00:00.000Z"] {
            let d = try #require(f.date(from: s))
            #expect(SeekPlanner.startString(d.timeIntervalSince1970) == s)
        }
        let out = SeekPlanner.startString(t + 0.1234)
        #expect(out.count <= 64 && out.hasSuffix("Z"))
        let back = try #require(f.date(from: out))
        #expect(abs(back.timeIntervalSince1970 - (t + 0.1234)) <= 0.001)
    }

    @Test("progress runs through the pre-roll from the first frame to the target")
    func progress() {
        #expect(SeekPlanner.progress(first: nil, newest: nil, target: t) == 0)
        #expect(SeekPlanner.progress(first: t - 50, newest: t - 50, target: t) == 0)
        #expect(abs(SeekPlanner.progress(first: t - 50, newest: t - 25, target: t) - 0.5) < 1e-9)
        #expect(abs(SeekPlanner.progress(first: t - 20, newest: t - 5, target: t) - 0.75) < 1e-9)
        #expect(SeekPlanner.progress(first: t - 50, newest: t + 3, target: t) == 1)
        #expect(SeekPlanner.progress(first: t + 0.5, newest: t + 0.5, target: t) == 1, "no pre-roll: already there")
    }
}
