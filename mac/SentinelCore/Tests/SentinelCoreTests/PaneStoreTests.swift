// U-39 / AC-417, AC-419, F-075: PaneStore, PaneStoreRegistry, and DisplayLinkScheduler tests.
//
// Pure Foundation unit tests (no display, no VideoToolbox, no network) verifying:
//   - Bounded, non-blocking per-pane frame store (encoded FIFO + decoded ring buffer)
//   - Producer never blocks; concurrent enqueue/dequeue/trim safety under Swift 6 strict concurrency
//   - GOP-preserving eviction when the encoded byte cap is exceeded (no orphaned leading delta frames)
//   - Decoded-frame cap of 48 per pane with an 8-frame step-back window (AC-417)
//   - Accurate observability stats (accepted, evicted decoded, dropped encoded, buffered bytes, keyframes)
//   - `reset(forSeek:)` clears buffers/ended state and bumps `seekGeneration`
//   - Multi-pane isolation across 4+ panes via `PaneStoreRegistry`
//   - `MasterClock` integration: `frame(at:)`, `aheadBytes(after:)`, `paneStateInput(at:)`
//   - High-rate 4 x 4 Mbit/s synthetic burst with reader stalled 3 s losing 0 frames (AC-419)
//   - `DisplayLinkScheduler` 60 Hz frame-selection cadence contract (AC-419)
//
// Public Swift API expected from implementer (module `SentinelCore`, e.g. `Sources/SentinelCore/PaneStore/**`):
//
//   public enum PaneStoreConstants {
//       public static let maxDecodedFrames: Int = 48
//       public static let stepBackWindow: Int = 8
//       public static let targetRefreshHz: Double = 60.0
//       public static let tickIntervalSeconds: Double = 1.0 / 60.0
//   }
//
//   public struct PaneStoreStats: Equatable, Sendable {
//       public var acceptedFrames: Int
//       public var evictedDecodedFrames: Int
//       public var droppedEncodedFrames: Int
//       public var bufferedEncodedBytes: Int
//       public var keyframeCount: Int
//       public var lastSequence: UInt64
//
//       public init(
//           acceptedFrames: Int = 0,
//           evictedDecodedFrames: Int = 0,
//           droppedEncodedFrames: Int = 0,
//           bufferedEncodedBytes: Int = 0,
//           keyframeCount: Int = 0,
//           lastSequence: UInt64 = 0
//       )
//   }
//
//   public struct DecodedFrameRecord: Equatable, Sendable {
//       public let sequence: UInt64
//       public let time: Double
//       public let isKeyframe: Bool
//       public let parameterSetGeneration: Int
//
//       public init(
//           sequence: UInt64,
//           time: Double,
//           isKeyframe: Bool,
//           parameterSetGeneration: Int = 0
//       )
//   }
//
//   public final class PaneStore: @unchecked Sendable {
//       public let paneID: Int
//       public let maxEncodedBytes: Int
//       public let maxDecodedFrames: Int
//       public let stepBackWindow: Int
//
//       public init(
//           paneID: Int,
//           maxEncodedBytes: Int = FeedConstants.maxBytes,
//           maxDecodedFrames: Int = PaneStoreConstants.maxDecodedFrames,
//           stepBackWindow: Int = PaneStoreConstants.stepBackWindow
//       )
//
//       /// Enqueues an encoded frame from the receive loop. Never blocks.
//       /// Assigns a monotonically increasing sequence number starting at 1.
//       /// If adding the frame exceeds `maxEncodedBytes`, evicts the oldest complete GOP(s)
//       /// so remaining encoded frames always begin on a keyframe when possible, and increments
//       /// `stats.droppedEncodedFrames` for every evicted frame.
//       @discardableResult
//       public func enqueue(_ frame: PlaybackFrame) -> Bool
//
//       /// Pops the oldest encoded frame in FIFO order, or `nil` if empty.
//       public func dequeueEncoded() -> PlaybackFrame?
//
//       /// Current count of buffered encoded frames.
//       public var encodedCount: Int { get }
//
//       /// Records a decoded frame metadata entry in ascending `time` order.
//       /// Never blocks. Enforces `maxDecodedFrames` (48) and increments `stats.evictedDecodedFrames`.
//       public func recordDecoded(_ record: DecodedFrameRecord)
//
//       /// Trims decoded frames relative to master time `t` using `MasterClock.trimDecoded` rules:
//       /// keeps at most `stepBackWindow` (8) frames before the shown frame at `t` and at most
//       /// `maxDecodedFrames` (48) total. Returns evicted records and increments `stats.evictedDecodedFrames`.
//       @discardableResult
//       public func trimDecoded(at t: Double) -> [DecodedFrameRecord]
//
//       /// Retained decoded frames sorted ascending by `time`.
//       public var decodedFrames: [DecodedFrameRecord] { get }
//
//       /// Sorted timestamps of retained decoded frames.
//       public var decodedTimes: [Double] { get }
//
//       /// Decoded frame to display at master time `t` using `MasterClock.shownIndex(_:_:)`.
//       public func frame(at t: Double) -> DecodedFrameRecord?
//
//       /// Total encoded bytes buffered with `frame.time > t` (for FeedPlan ahead-of-T budget).
//       public func aheadBytes(after t: Double) -> Int
//
//       /// Marks this pane's current segment as ended.
//       public func markEnded()
//
//       /// Marks this pane as off (disabled) or active.
//       public func setOff(_ off: Bool)
//
//       /// Builds a `PaneStateInput` snapshot for `MasterClock.paneState(_:_:)`.
//       public func paneStateInput(at t: Double) -> PaneStateInput
//
//       /// Clears encoded and decoded buffers and ended state for a seek.
//       /// Increments `seekGeneration`.
//       public func reset(forSeek targetTime: Double)
//
//       /// Monotonically increasing seek generation (starts at 0).
//       public var seekGeneration: Int { get }
//
//       /// Snapshot of producer/consumer/eviction stats.
//       public var stats: PaneStoreStats { get }
//   }
//
//   public final class PaneStoreRegistry: @unchecked Sendable {
//       public init(paneCount: Int)
//       public var paneCount: Int { get }
//       public func store(for paneID: Int) -> PaneStore?
//       public var allStores: [PaneStore] { get }
//       public func resetAll(forSeek targetTime: Double)
//   }
//
//   public struct DisplayLinkTick: Equatable, Sendable {
//       public let tickIndex: Int
//       public let masterTime: Double
//       public let selectedFrames: [Int: DecodedFrameRecord?]
//
//       public init(tickIndex: Int, masterTime: Double, selectedFrames: [Int: DecodedFrameRecord?])
//   }
//
//   public final class DisplayLinkScheduler: @unchecked Sendable {
//       public let refreshHz: Double
//       public let tickIntervalSeconds: Double
//
//       public init(refreshHz: Double = PaneStoreConstants.targetRefreshHz)
//       public func shouldTick(elapsedSeconds: Double) -> Bool
//       public func tick(masterTime: Double, registry: PaneStoreRegistry) -> DisplayLinkTick
//       public var tickCount: Int { get }
//       public func reset()
//   }

import Foundation
import SentinelCore
import XCTest

final class PaneStoreTests: XCTestCase {
    private func makeFrame(
        time: Double,
        isKeyframe: Bool,
        payloadSize: Int = 1024,
        fill: UInt8 = 0xAB
    ) -> PlaybackFrame {
        PlaybackFrame(
            isKeyframe: isKeyframe,
            time: time,
            accessUnit: Data(repeating: fill, count: payloadSize)
        )
    }

    // MARK: - Constants

    func testConstantsMatchAC417AndAC419() {
        XCTAssertEqual(PaneStoreConstants.maxDecodedFrames, 48, "AC-417 decoded frame cap must be 48")
        XCTAssertEqual(PaneStoreConstants.stepBackWindow, 8, "AC-417 step-back window must be 8")
        XCTAssertEqual(PaneStoreConstants.targetRefreshHz, 60.0, accuracy: 1e-9, "AC-419 display link is 60 Hz")
        XCTAssertEqual(
            PaneStoreConstants.tickIntervalSeconds,
            1.0 / 60.0,
            accuracy: 1e-9,
            "tick interval must equal 1 / 60 s"
        )
    }

    // MARK: - Encoded FIFO & Stats

    func testEnqueueDequeuePreservesFIFOOrderAndStats() {
        let store = PaneStore(paneID: 0)
        let f1 = makeFrame(time: 100.0, isKeyframe: true, payloadSize: 4096, fill: 0x01)
        let f2 = makeFrame(time: 100.067, isKeyframe: false, payloadSize: 1024, fill: 0x02)
        let f3 = makeFrame(time: 100.133, isKeyframe: false, payloadSize: 512, fill: 0x03)

        XCTAssertTrue(store.enqueue(f1))
        XCTAssertTrue(store.enqueue(f2))
        XCTAssertTrue(store.enqueue(f3))

        XCTAssertEqual(store.encodedCount, 3)
        let s1 = store.stats
        XCTAssertEqual(s1.acceptedFrames, 3)
        XCTAssertEqual(s1.droppedEncodedFrames, 0)
        XCTAssertEqual(s1.bufferedEncodedBytes, 4096 + 1024 + 512)
        XCTAssertEqual(s1.keyframeCount, 1)
        XCTAssertEqual(s1.lastSequence, 3)

        XCTAssertEqual(store.dequeueEncoded(), f1)
        XCTAssertEqual(store.dequeueEncoded(), f2)
        XCTAssertEqual(store.encodedCount, 1)
        XCTAssertEqual(store.stats.bufferedEncodedBytes, 512)
        XCTAssertEqual(store.dequeueEncoded(), f3)
        XCTAssertNil(store.dequeueEncoded())
        XCTAssertEqual(store.stats.bufferedEncodedBytes, 0)
    }

    func testAheadBytesCountsOnlyFramesAfterMasterTime() {
        let store = PaneStore(paneID: 0)
        store.enqueue(makeFrame(time: 10.0, isKeyframe: true, payloadSize: 1000))
        store.enqueue(makeFrame(time: 11.0, isKeyframe: false, payloadSize: 2000))
        store.enqueue(makeFrame(time: 12.0, isKeyframe: false, payloadSize: 3000))
        store.enqueue(makeFrame(time: 13.0, isKeyframe: true, payloadSize: 4000))

        XCTAssertEqual(store.aheadBytes(after: 9.0), 10_000)
        XCTAssertEqual(store.aheadBytes(after: 10.0), 9_000)
        XCTAssertEqual(store.aheadBytes(after: 11.5), 7_000)
        XCTAssertEqual(store.aheadBytes(after: 13.0), 0)
    }

    // MARK: - GOP Continuity & Bounded Eviction

    func testEncodedEvictionDropsWholeOldestGOPAndKeepsLeadingKeyframe() {
        // Budget fits slightly more than 2 GOPs of 3 frames x 1000 bytes each = 3000 bytes/GOP.
        let store = PaneStore(paneID: 0, maxEncodedBytes: 6500)

        // GOP 0: t = 1.0, 1.1, 1.2 (3000 bytes)
        store.enqueue(makeFrame(time: 1.0, isKeyframe: true, payloadSize: 1000, fill: 0x10))
        store.enqueue(makeFrame(time: 1.1, isKeyframe: false, payloadSize: 1000, fill: 0x11))
        store.enqueue(makeFrame(time: 1.2, isKeyframe: false, payloadSize: 1000, fill: 0x12))

        // GOP 1: t = 2.0, 2.1, 2.2 (3000 bytes -> total 6000 <= 6500)
        store.enqueue(makeFrame(time: 2.0, isKeyframe: true, payloadSize: 1000, fill: 0x20))
        store.enqueue(makeFrame(time: 2.1, isKeyframe: false, payloadSize: 1000, fill: 0x21))
        store.enqueue(makeFrame(time: 2.2, isKeyframe: false, payloadSize: 1000, fill: 0x22))
        XCTAssertEqual(store.stats.droppedEncodedFrames, 0)

        // GOP 2 keyframe: total would be 7000 > 6500 -> must drop GOP 0 (3 frames) cleanly.
        store.enqueue(makeFrame(time: 3.0, isKeyframe: true, payloadSize: 1000, fill: 0x30))

        XCTAssertEqual(store.stats.droppedEncodedFrames, 3, "must drop entire oldest GOP of 3 frames")
        XCTAssertLessThanOrEqual(store.stats.bufferedEncodedBytes, 6500)

        let head = store.dequeueEncoded()
        XCTAssertNotNil(head)
        XCTAssertTrue(head?.isKeyframe == true, "head after eviction must be a keyframe for GOP continuity")
        XCTAssertEqual(head?.time, 2.0)
    }

    // MARK: - Decoded Cap (48) & Step-Back Window (8) (AC-417)

    func testDecodedFramesCappedAt48() {
        let store = PaneStore(paneID: 0)
        for i in 0..<80 {
            store.recordDecoded(
                DecodedFrameRecord(
                    sequence: UInt64(i + 1),
                    time: 100.0 + Double(i) * (1.0 / 15.0),
                    isKeyframe: i % 15 == 0
                )
            )
        }

        XCTAssertEqual(store.decodedFrames.count, 48, "AC-417 decoded buffer must cap at 48 frames")
        XCTAssertEqual(store.stats.evictedDecodedFrames, 32)
        // Confirm ascending order
        let times = store.decodedTimes
        for idx in 1..<times.count {
            XCTAssertLessThanOrEqual(times[idx - 1], times[idx])
        }
    }

    func testTrimDecodedEnforces8FrameStepBackWindow() {
        let store = PaneStore(paneID: 0)
        for i in 0..<40 {
            store.recordDecoded(
                DecodedFrameRecord(
                    sequence: UInt64(i + 1),
                    time: 1000.0 + Double(i),
                    isKeyframe: i % 10 == 0
                )
            )
        }

        // Master time at frame index 20 (t = 1020.0).
        // Keeping 8 frames behind => earliest kept index is 12 (t = 1012.0).
        let evicted = store.trimDecoded(at: 1020.0)
        XCTAssertEqual(evicted.count, 12, "frames 0..11 must be evicted when playhead is at 20 with window 8")
        XCTAssertEqual(store.stats.evictedDecodedFrames, 12)
        XCTAssertEqual(store.decodedFrames.first?.time, 1012.0)
        XCTAssertEqual(store.decodedFrames.last?.time, 1039.0)
    }

    func testFrameLookupUsesMasterClockShownIndex() {
        let store = PaneStore(paneID: 0)
        store.recordDecoded(DecodedFrameRecord(sequence: 1, time: 50.0, isKeyframe: true))
        store.recordDecoded(DecodedFrameRecord(sequence: 2, time: 50.5, isKeyframe: false))
        store.recordDecoded(DecodedFrameRecord(sequence: 3, time: 51.0, isKeyframe: false))

        // Before first frame within gapSeconds (2.0 s) -> shows first frame
        XCTAssertEqual(store.frame(at: 49.0)?.sequence, 1)
        // Too far before first frame (> 2.0 s) -> nil
        XCTAssertNil(store.frame(at: 47.0))
        // Exact match and eps tolerance (2 ms)
        XCTAssertEqual(store.frame(at: 50.499)?.sequence, 2)
        // Between frames -> newest <= t
        XCTAssertEqual(store.frame(at: 50.9)?.sequence, 2)
        // Past last frame -> newest
        XCTAssertEqual(store.frame(at: 60.0)?.sequence, 3)
    }

    // MARK: - Reset / Seek Generation / PaneState

    func testResetForSeekClearsBuffersAndIncrementsGeneration() {
        let store = PaneStore(paneID: 1)
        XCTAssertEqual(store.seekGeneration, 0)

        store.enqueue(makeFrame(time: 10.0, isKeyframe: true, payloadSize: 2048))
        store.recordDecoded(DecodedFrameRecord(sequence: 1, time: 10.0, isKeyframe: true))
        store.markEnded()

        XCTAssertEqual(store.encodedCount, 1)
        XCTAssertEqual(store.decodedFrames.count, 1)
        XCTAssertTrue(store.paneStateInput(at: 10.0).ended)

        store.reset(forSeek: 200.0)
        XCTAssertEqual(store.seekGeneration, 1)
        XCTAssertEqual(store.encodedCount, 0)
        XCTAssertEqual(store.decodedFrames.count, 0)
        XCTAssertEqual(store.stats.bufferedEncodedBytes, 0)
        XCTAssertFalse(store.paneStateInput(at: 200.0).ended)

        // After reset, pane with no frames reports .connecting via MasterClock.paneState
        XCTAssertEqual(MasterClock.paneState(store.paneStateInput(at: 200.0), 200.0), .connecting)

        store.reset(forSeek: 300.0)
        XCTAssertEqual(store.seekGeneration, 2)
    }

    func testPaneStateIntegrationWithMasterClock() {
        let store = PaneStore(paneID: 2)
        XCTAssertEqual(MasterClock.paneState(store.paneStateInput(at: 100.0), 100.0), .connecting)

        store.setOff(true)
        XCTAssertEqual(MasterClock.paneState(store.paneStateInput(at: 100.0), 100.0), .off)

        store.setOff(false)
        store.enqueue(makeFrame(time: 100.0, isKeyframe: true))
        store.recordDecoded(DecodedFrameRecord(sequence: 1, time: 100.0, isKeyframe: true))
        XCTAssertEqual(MasterClock.paneState(store.paneStateInput(at: 100.0), 100.0), .ok)

        // Seeking beyond newest received frame without end -> .starved
        XCTAssertEqual(MasterClock.paneState(store.paneStateInput(at: 105.0), 105.0), .starved)

        // Ended with no frames -> .off
        store.reset(forSeek: 500.0)
        store.markEnded()
        XCTAssertEqual(MasterClock.paneState(store.paneStateInput(at: 500.0), 500.0), .off)
    }

    // MARK: - Multi-pane Isolation

    func testMultiPaneIsolationAcrossFourPlusPanes() {
        let registry = PaneStoreRegistry(paneCount: 6)
        XCTAssertEqual(registry.paneCount, 6)
        XCTAssertEqual(registry.allStores.count, 6)
        XCTAssertNil(registry.store(for: -1))
        XCTAssertNil(registry.store(for: 6))

        for paneID in 0..<6 {
            let store = registry.store(for: paneID)!
            store.enqueue(makeFrame(time: Double(100 * paneID), isKeyframe: true, payloadSize: 512, fill: UInt8(paneID)))
            store.recordDecoded(DecodedFrameRecord(sequence: UInt64(paneID + 1), time: Double(100 * paneID), isKeyframe: true))
        }

        // Reset only pane 2; all other panes must remain untouched.
        registry.store(for: 2)!.reset(forSeek: 999.0)
        for paneID in 0..<6 {
            let store = registry.store(for: paneID)!
            if paneID == 2 {
                XCTAssertEqual(store.encodedCount, 0)
                XCTAssertEqual(store.decodedFrames.count, 0)
                XCTAssertEqual(store.seekGeneration, 1)
            } else {
                XCTAssertEqual(store.encodedCount, 1)
                XCTAssertEqual(store.decodedFrames.count, 1)
                XCTAssertEqual(store.decodedFrames.first?.time, Double(100 * paneID))
                XCTAssertEqual(store.seekGeneration, 0)
            }
        }

        registry.resetAll(forSeek: 1234.0)
        for store in registry.allStores {
            XCTAssertEqual(store.encodedCount, 0)
            XCTAssertEqual(store.decodedFrames.count, 0)
            XCTAssertGreaterThanOrEqual(store.seekGeneration, 1)
        }
    }

    // MARK: - High-rate Burst (4 x 4 Mbit/s, reader stalled 3 s)

    func testFourByFourMbitBurstWithReaderStalled3SecondsLosesZeroFrames() {
        // 4 Mbit/s = 500,000 bytes/s -> at 15 fps, ~33,333 bytes/frame.
        // 3 seconds = 45 frames per pane (~1.5 MB per pane; 6 MB total across 4 panes << 48 MB cap).
        let registry = PaneStoreRegistry(paneCount: 4)
        let fps = 15
        let durationSeconds = 3
        let framesPerPane = fps * durationSeconds
        let avgBytesPerFrame = 500_000 / fps

        let group = DispatchGroup()
        let queue = DispatchQueue(label: "test.panestore.burst", attributes: .concurrent)

        for paneID in 0..<4 {
            group.enter()
            queue.async {
                let store = registry.store(for: paneID)!
                for i in 0..<framesPerPane {
                    let isKey = (i % 15 == 0)
                    let payload = isKey ? avgBytesPerFrame * 2 : avgBytesPerFrame - (avgBytesPerFrame / 14)
                    let frame = PlaybackFrame(
                        isKeyframe: isKey,
                        time: 1000.0 + Double(i) / Double(fps),
                        accessUnit: Data(repeating: UInt8(paneID + 1), count: max(64, payload))
                    )
                    store.enqueue(frame)
                }
                group.leave()
            }
        }

        let finished = group.wait(timeout: .now() + 10.0)
        XCTAssertEqual(finished, .success, "producer burst must never block or deadlock")

        for paneID in 0..<4 {
            let store = registry.store(for: paneID)!
            XCTAssertEqual(store.stats.acceptedFrames, framesPerPane)
            XCTAssertEqual(store.stats.droppedEncodedFrames, 0, "AC-419: 0 lost frames on pane \(paneID)")
            XCTAssertEqual(store.encodedCount, framesPerPane)

            var drained = 0
            while store.dequeueEncoded() != nil {
                drained += 1
            }
            XCTAssertEqual(drained, framesPerPane)
        }
    }

    // MARK: - DisplayLinkScheduler (60 Hz Cadence)

    func testDisplayLinkSchedulerCadenceAndFrameSelection() {
        let registry = PaneStoreRegistry(paneCount: 4)
        for paneID in 0..<4 {
            let store = registry.store(for: paneID)!
            store.recordDecoded(DecodedFrameRecord(sequence: 1, time: 10.0, isKeyframe: true))
            store.recordDecoded(DecodedFrameRecord(sequence: 2, time: 10.5, isKeyframe: false))
        }

        let scheduler = DisplayLinkScheduler(refreshHz: 60.0)
        XCTAssertEqual(scheduler.tickCount, 0)
        XCTAssertFalse(scheduler.shouldTick(elapsedSeconds: 0.008))
        XCTAssertTrue(scheduler.shouldTick(elapsedSeconds: 1.0 / 60.0))
        XCTAssertTrue(scheduler.shouldTick(elapsedSeconds: 0.033))

        let tick1 = scheduler.tick(masterTime: 10.2, registry: registry)
        XCTAssertEqual(tick1.tickIndex, 1)
        XCTAssertEqual(tick1.masterTime, 10.2)
        XCTAssertEqual(scheduler.tickCount, 1)
        for paneID in 0..<4 {
            XCTAssertEqual(tick1.selectedFrames[paneID]??.sequence, 1)
        }

        let tick2 = scheduler.tick(masterTime: 10.6, registry: registry)
        XCTAssertEqual(tick2.tickIndex, 2)
        XCTAssertEqual(scheduler.tickCount, 2)
        for paneID in 0..<4 {
            XCTAssertEqual(tick2.selectedFrames[paneID]??.sequence, 2)
        }

        scheduler.reset()
        XCTAssertEqual(scheduler.tickCount, 0)
    }
}
