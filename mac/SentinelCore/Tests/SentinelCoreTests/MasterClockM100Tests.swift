// U-38 M100 survivor test: exact IEEE-754 equality boundary for M10 (MasterClock.shownNewestTolerance).

import Testing
@testable import SentinelCore

@Suite("MasterClockM100")
struct MasterClockM100Tests {
    @Test("paneState treats newest == t - shownNewestTolerance as ok and nextDown as starved (M10)")
    func shownNewestToleranceExactBoundary() {
        let t = 1000.0
        let newest = t - MasterClock.shownNewestTolerance
        #expect(newest < t)

        let atBoundary = PaneStateInput(
            first: t - 5.0,
            newest: newest,
            ended: false,
            cur: t,
            next: nil,
            shownOk: true
        )
        #expect(MasterClock.paneState(atBoundary, t) == .ok)

        let belowBoundary = PaneStateInput(
            first: t - 5.0,
            newest: newest.nextDown,
            ended: false,
            cur: t,
            next: nil,
            shownOk: true
        )
        #expect(MasterClock.paneState(belowBoundary, t) == .starved)
    }
}
