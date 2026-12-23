// U-32 / AC-304, F-164, F-166, F-179: the tile status machine, on a virtual clock (no sleeps, no real time).
//
// Public API the implementer must build in `mac/SentinelCore/Sources/SentinelCore/Live/TileStatusMachine.swift`.
// Every `Duration` is time since one arbitrary origin, supplied by the caller; the type never reads a clock.
//
//   public enum TileStatus: String, Equatable, Sendable { case live, wait, off }
//
//   public enum TileQuality: String, Equatable, Sendable {
//       case sd, hd
//       public var badge: String          // "SD" / "HD"
//       public var loadingText: String    // "Loading SD…" / "Loading HD…"
//   }
//
//   public enum TileAction: Equatable, Sendable {
//       case reconnect                    // restart the current stream
//       case dropUpgrade(TileQuality)     // give up on the pending stream of this quality, keep the current one
//   }
//
//   public struct TileStatusMachine: Sendable {
//       /// live: a frame advanced within 6 s (6000 ms inclusive). off: more than 6 s without one AND the stream is
//       /// more than 8 s old. Otherwise wait. `lastMove == nil` means no frame yet: never live, off after 8 s.
//       public static func status(now: Duration, lastMove: Duration?, born: Duration) -> TileStatus
//       public static func upgradeFailedMessage(camera: String?, quality: TileQuality) -> String
//
//       public private(set) var quality: TileQuality               // the stream on screen
//       public private(set) var pendingQuality: TileQuality?       // HD/SD switch still without a picture
//       public init(quality: TileQuality, now: Duration)           // `now` is the stream's birth
//       public func status(now: Duration) -> TileStatus
//       public mutating func frameAdvanced(now: Duration)          // a picture of the current stream
//       public mutating func decoderRestarted()                    // status is wait until the next frameAdvanced
//       public mutating func tick(now: Duration) -> [TileAction]
//       public mutating func streamReconnected(now: Duration)      // the stream reconnected by itself
//       public mutating func resume(now: Duration) -> [TileAction] // after system wake: always [.reconnect]
//       public mutating func appActivated(now: Duration) -> [TileAction] // the app became active: [] and no change
//                                                                  // while status(now:) is live, else as resume
//       public mutating func requestQuality(_ quality: TileQuality, now: Duration)
//       public mutating func pendingStreamAdvanced(now: Duration)  // first picture of the pending stream: switch
//   }
//
// A reconnect does not restart the 8 s "stream age" or the no-frame time (web parity: tile.js keeps `born` and
// `lastMove` when it calls `player.reconnect()`). "More than 12 s" / "within 30 s" are strict, as in tile.js.

import Testing
@testable import SentinelCore

private let base: Duration = .seconds(1000)

private func at(_ milliseconds: Int) -> Duration { base + .milliseconds(milliseconds) }

@Suite("TileStatus: status(now, lastMove, born) (AC-304, F-164)")
struct TileStatusTests {
    private func status(now: Int, lastMove: Int?, born: Int = 0) -> TileStatus {
        TileStatusMachine.status(now: at(now), lastMove: lastMove.map(at), born: at(born))
    }

    @Test("a stream that never produced a frame is never live, waits 8 s and is then off")
    func neverMoved() {
        #expect(status(now: 0, lastMove: nil) == .wait)
        #expect(status(now: 5_999, lastMove: nil) == .wait)
        #expect(status(now: 7_999, lastMove: nil) == .wait)
        #expect(status(now: 8_000, lastMove: nil) == .wait)
        #expect(status(now: 8_001, lastMove: nil) == .off)
        #expect(status(now: 600_000, lastMove: nil) == .off)
    }

    @Test("5.999 s without a frame is live, 6.001 s is not")
    func liveBoundary() {
        #expect(status(now: 25_999, lastMove: 20_000) == .live)
        #expect(status(now: 26_000, lastMove: 20_000) == .live)
        #expect(status(now: 26_001, lastMove: 20_000) == .off)
    }

    @Test("off needs BOTH more than 6 s without a frame and a stream older than 8 s")
    func offNeedsBothThresholds() {
        #expect(status(now: 7_001, lastMove: 1_000) == .wait)   // stalled 6.001 s, age 7.001 s
        #expect(status(now: 7_999, lastMove: 1_000) == .wait)   // stalled, age 7.999 s
        #expect(status(now: 8_001, lastMove: 1_000) == .off)    // stalled 7.001 s, age 8.001 s
        #expect(status(now: 8_001, lastMove: 2_002) == .live)   // age 8.001 s, stalled only 5.999 s
    }

    @Test("a frame in a young stream is live at once")
    func youngStreamWithFrame() {
        #expect(status(now: 100, lastMove: 100) == .live)
    }

    // PARITY F-164 and tile.js show `wait` after 2.5 s without a frame; AC-304 says live within 6 s. AC-304 is
    // tested here and the conflict is reported: a ruling for the web behaviour changes only this test and the
    // 5.999 s vectors above.
    @Test("AC-304: a 3 s stall is still live")
    func threeSecondStallIsLive() {
        #expect(status(now: 23_000, lastMove: 20_000) == .live)
    }
}

@Suite("TileStatus machine: reconnect (AC-304, F-166)")
struct TileStatusMachineReconnectTests {
    @Test("instance status follows frames from birth")
    func instanceStatus() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        #expect(machine.quality == .sd)
        #expect(machine.pendingQuality == nil)
        #expect(machine.status(now: at(0)) == .wait)
        machine.frameAdvanced(now: at(1_000))
        #expect(machine.status(now: at(1_000)) == .live)
        #expect(machine.status(now: at(6_999)) == .live)
        #expect(machine.status(now: at(8_001)) == .off)
        machine.frameAdvanced(now: at(9_000))
        #expect(machine.status(now: at(9_000)) == .live)
    }

    @Test("no frame for more than 12 s reconnects, then again only after another 12 s")
    func repeatsEveryTwelveSeconds() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        #expect(machine.tick(now: at(11_999)) == [])
        #expect(machine.tick(now: at(12_000)) == [])
        #expect(machine.tick(now: at(12_001)) == [.reconnect])
        #expect(machine.tick(now: at(12_002)) == [])
        #expect(machine.tick(now: at(23_999)) == [])
        #expect(machine.tick(now: at(24_002)) == [.reconnect])
        #expect(machine.tick(now: at(36_003)) == [.reconnect])
    }

    @Test("the 12 s are counted from the last frame, not from birth")
    func countsFromLastFrame() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        machine.frameAdvanced(now: at(100_000))
        #expect(machine.tick(now: at(111_999)) == [])
        #expect(machine.tick(now: at(112_001)) == [.reconnect])
        machine.frameAdvanced(now: at(113_000))
        #expect(machine.tick(now: at(125_000)) == [])
        #expect(machine.tick(now: at(125_001)) == [.reconnect])
    }

    @Test("a stream that keeps moving is never reconnected")
    func liveStreamLeftAlone() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        for second in 1...100 {
            machine.frameAdvanced(now: at(second * 1_000))
            #expect(machine.tick(now: at(second * 1_000 + 500)) == [])
        }
    }

    @Test("one long gap between ticks gives one reconnect, not a backlog")
    func noBacklog() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        #expect(machine.tick(now: at(100_000)) == [.reconnect])
        #expect(machine.tick(now: at(100_001)) == [])
    }

    @Test("a reconnect does not turn an off tile back into a young waiting one")
    func reconnectKeepsAge() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        #expect(machine.tick(now: at(12_001)) == [.reconnect])
        #expect(machine.status(now: at(12_002)) == .off)
    }

    @Test("a reconnect made by the stream itself counts, so the tile does not restart it again")
    func streamReconnectSuppressesTileReconnect() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        machine.streamReconnected(now: at(12_000))
        #expect(machine.tick(now: at(12_001)) == [])
        #expect(machine.tick(now: at(23_999)) == [])
        #expect(machine.tick(now: at(24_001)) == [.reconnect])
    }

    @Test("system wake reconnects at once, even while live or just after a reconnect")
    func resumeReconnectsImmediately() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        machine.frameAdvanced(now: at(1_000))
        #expect(machine.resume(now: at(1_100)) == [.reconnect])
        #expect(machine.resume(now: at(1_200)) == [.reconnect])
    }

    @Test("resume restarts the 12 s throttle")
    func resumeRestartsThrottle() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        #expect(machine.resume(now: at(50_000)) == [.reconnect])
        #expect(machine.tick(now: at(61_999)) == [])
        #expect(machine.tick(now: at(62_001)) == [.reconnect])
    }

    @Test("activation leaves a live stream alone, up to 6.000 s after its last frame")
    func activationLeavesLiveStreamAlone() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        machine.frameAdvanced(now: at(20_000))
        #expect(machine.appActivated(now: at(20_100)) == [])
        #expect(machine.appActivated(now: at(26_000)) == [])
        #expect(machine.status(now: at(26_000)) == .live)
    }

    @Test("activation of a live stream is not a reconnect: the 12 s throttle is untouched")
    func activationOfLiveStreamKeepsThrottle() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        machine.frameAdvanced(now: at(100_000))
        #expect(machine.appActivated(now: at(105_000)) == [])
        #expect(machine.tick(now: at(112_000)) == [])
        #expect(machine.tick(now: at(112_001)) == [.reconnect])
    }

    @Test("activation reconnects a stalled stream, whether it shows wait or off")
    func activationReconnectsStalledStream() {
        var waiting = TileStatusMachine(quality: .sd, now: at(0))
        waiting.frameAdvanced(now: at(1_000))
        #expect(waiting.status(now: at(7_001)) == .wait)
        #expect(waiting.appActivated(now: at(7_001)) == [.reconnect])

        var off = TileStatusMachine(quality: .sd, now: at(0))
        off.frameAdvanced(now: at(20_000))
        #expect(off.status(now: at(26_001)) == .off)
        #expect(off.appActivated(now: at(26_001)) == [.reconnect])
    }

    @Test("activation reconnects a tile without a frame at once, even just after a reconnect")
    func activationReconnectsTileWithoutFrame() {
        var young = TileStatusMachine(quality: .sd, now: at(0))
        #expect(young.appActivated(now: at(1_000)) == [.reconnect])

        var throttled = TileStatusMachine(quality: .sd, now: at(0))
        #expect(throttled.tick(now: at(12_001)) == [.reconnect])
        #expect(throttled.appActivated(now: at(12_100)) == [.reconnect])
    }

    @Test("a reconnect made by activation restarts the 12 s throttle")
    func activationReconnectRestartsThrottle() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        #expect(machine.appActivated(now: at(50_000)) == [.reconnect])
        #expect(machine.tick(now: at(61_999)) == [])
        #expect(machine.tick(now: at(62_001)) == [.reconnect])
    }

    @Test("activation goes by the status, not by the age of the last frame: a restarted decoder is not live")
    func activationReconnectsDuringDecoderRestart() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        machine.frameAdvanced(now: at(10_000))
        machine.decoderRestarted()
        #expect(machine.appActivated(now: at(10_001)) == [.reconnect])
    }

    @Test("a restarted decoder shows wait, although the last frame is recent")
    func decoderRestartShowsWait() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        machine.frameAdvanced(now: at(10_000))
        machine.decoderRestarted()
        #expect(machine.status(now: at(10_001)) == .wait)
        #expect(machine.status(now: at(12_000)) == .wait)
        machine.frameAdvanced(now: at(12_100))
        #expect(machine.status(now: at(12_100)) == .live)
    }
}

@Suite("TileStatus machine: HD/SD switch (AC-304, F-165, F-166, F-179)")
struct TileStatusMachineUpgradeTests {
    /// Keeps the current stream moving so that only the upgrade rules can produce actions.
    private func run(_ machine: inout TileStatusMachine, from: Int, to: Int) -> [TileAction] {
        var actions: [TileAction] = []
        for time in stride(from: from, to: to, by: 1_000) {
            machine.frameAdvanced(now: at(time))
            actions += machine.tick(now: at(time))
        }
        machine.frameAdvanced(now: at(to))
        return actions + machine.tick(now: at(to))
    }

    @Test("a pending switch leaves the current stream on screen and is dropped after 30 s without a picture")
    func dropsAfterThirtySeconds() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        machine.requestQuality(.hd, now: at(5_000))
        #expect(machine.quality == .sd)
        #expect(machine.pendingQuality == .hd)
        #expect(run(&machine, from: 5_000, to: 34_999) == [])
        #expect(machine.tick(now: at(35_000)) == [])
        #expect(machine.tick(now: at(35_001)) == [.dropUpgrade(.hd)])
        #expect(machine.quality == .sd)
        #expect(machine.pendingQuality == nil)
        #expect(machine.status(now: at(35_001)) == .live)
        #expect(run(&machine, from: 36_000, to: 100_000) == [])
    }

    @Test("the first picture of the pending stream switches to it and cancels the timeout")
    func switchesOnFirstPicture() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        machine.requestQuality(.hd, now: at(1_000))
        machine.pendingStreamAdvanced(now: at(20_000))
        #expect(machine.quality == .hd)
        #expect(machine.pendingQuality == nil)
        #expect(machine.status(now: at(20_000)) == .live)
        #expect(run(&machine, from: 21_000, to: 60_000) == [])
    }

    @Test("a downgrade is dropped with its own quality")
    func downgradeDrop() {
        var machine = TileStatusMachine(quality: .hd, now: at(0))
        machine.requestQuality(.sd, now: at(1_000))
        let actions = run(&machine, from: 1_000, to: 32_000)
        #expect(actions == [.dropUpgrade(.sd)])
        #expect(machine.quality == .hd)
    }

    @Test("asking for the quality already on screen starts nothing and cancels a pending switch")
    func requestingCurrentQuality() {
        var machine = TileStatusMachine(quality: .sd, now: at(0))
        machine.requestQuality(.sd, now: at(1_000))
        #expect(machine.pendingQuality == nil)
        machine.requestQuality(.hd, now: at(2_000))
        machine.requestQuality(.sd, now: at(3_000))
        #expect(machine.pendingQuality == nil)
        #expect(run(&machine, from: 4_000, to: 60_000) == [])
    }

    @Test("toast text for a dropped switch (F-179)")
    func toastText() {
        #expect(TileStatusMachine.upgradeFailedMessage(camera: "Front", quality: .hd)
            == "Front: the HD stream could not be started. Keeping the current stream.")
        #expect(TileStatusMachine.upgradeFailedMessage(camera: "Yard", quality: .sd)
            == "Yard: the SD stream could not be started. Keeping the current stream.")
        for name in [nil, ""] as [String?] {
            #expect(TileStatusMachine.upgradeFailedMessage(camera: name, quality: .hd)
                == "Camera: the HD stream could not be started. Keeping the current stream.")
        }
    }

    @Test("badge and loading text (F-165)")
    func badgeText() {
        #expect(TileQuality.sd.badge == "SD")
        #expect(TileQuality.hd.badge == "HD")
        #expect(TileQuality.sd.loadingText == "Loading SD…")
        #expect(TileQuality.hd.loadingText == "Loading HD…")
    }
}
