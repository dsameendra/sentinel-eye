// U-39 / AC-417, AC-419, F-075: CI-safe playback soak test using a fake decoder (no VideoToolbox).
//
// Drives 4 panes x 4 Mbit/s synthetic feed on background queues while stalling the main queue for 3 s,
// asserting 0 lost frames, clean pane state via MasterClock, and bounded decoded-frame retention.

import Foundation
import SentinelCore
import XCTest

final class PlaybackSoakTests: XCTestCase {
    private final class FakeDecoder: @unchecked Sendable {
        private let lock = NSLock()
        private var decodedCount = 0
        private var lastGeneration = 0

        func decode(frame: PlaybackFrame, into store: PaneStore) {
            // Minimal deterministic CPU stand-in for decoding off the main queue.
            let seq: UInt64
            let gen: Int
            lock.lock()
            decodedCount += 1
            seq = UInt64(decodedCount)
            if frame.isKeyframe {
                lastGeneration += 1
            }
            gen = lastGeneration
            lock.unlock()

            store.recordDecoded(
                DecodedFrameRecord(
                    sequence: seq,
                    time: frame.time,
                    isKeyframe: frame.isKeyframe,
                    parameterSetGeneration: gen
                )
            )
            store.trimDecoded(at: frame.time)
        }

        var totalDecoded: Int {
            lock.lock()
            defer { lock.unlock() }
            return decodedCount
        }
    }

    func testFourByFourMbitFeedWithMainQueueStalled3SecondsLosesZeroFrames() {
        let paneCount = 4
        let fps = 15
        let durationSeconds = 4
        let framesPerPane = fps * durationSeconds
        // 4 Mbit/s = 500,000 bytes/s -> ~33,333 bytes/frame average at 15 fps.
        let avgBytesPerFrame = 500_000 / fps

        let registry = PaneStoreRegistry(paneCount: paneCount)
        let scheduler = DisplayLinkScheduler(refreshHz: PaneStoreConstants.targetRefreshHz)
        let decoders = (0..<paneCount).map { _ in FakeDecoder() }

        let producerGroup = DispatchGroup()
        let decoderGroup = DispatchGroup()
        let producerQueue = DispatchQueue(label: "test.soak.producers", attributes: .concurrent)
        let decoderQueue = DispatchQueue(label: "test.soak.decoders", attributes: .concurrent)

        let doneFlags = DoneFlags(count: paneCount)

        // Start background fake decoders per pane (off the main queue).
        for paneID in 0..<paneCount {
            decoderGroup.enter()
            decoderQueue.async {
                let store = registry.store(for: paneID)!
                let decoder = decoders[paneID]
                while true {
                    if let frame = store.dequeueEncoded() {
                        decoder.decode(frame: frame, into: store)
                        continue
                    }
                    let producerDone = doneFlags.isDone(paneID)
                    if producerDone && store.encodedCount == 0 {
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.002)
                }
                decoderGroup.leave()
            }
        }

        // Start background 4 x 4 Mbit/s producers (off the main queue).
        for paneID in 0..<paneCount {
            producerGroup.enter()
            producerQueue.async {
                let store = registry.store(for: paneID)!
                for i in 0..<framesPerPane {
                    let isKey = (i % 30 == 0)
                    let payloadSize = isKey ? avgBytesPerFrame * 2 : max(64, avgBytesPerFrame - 1000)
                    let frame = PlaybackFrame(
                        isKeyframe: isKey,
                        time: 2000.0 + Double(i) / Double(fps),
                        accessUnit: Data(repeating: UInt8(paneID + 1), count: payloadSize)
                    )
                    store.enqueue(frame)
                    Thread.sleep(forTimeInterval: 0.040)
                }
                doneFlags.setDone(paneID)
                producerGroup.leave()
            }
        }

        // AC-419: Stall the main queue for 3 full seconds while receive + decode run off the main queue.
        Thread.sleep(forTimeInterval: 3.0)

        XCTAssertEqual(producerGroup.wait(timeout: .now() + 15.0), .success, "producers must finish without blocking")
        XCTAssertEqual(decoderGroup.wait(timeout: .now() + 15.0), .success, "decoders must drain without deadlock")

        let finalMasterTime = 2000.0 + Double(framesPerPane - 1) / Double(fps)
        let tick = scheduler.tick(masterTime: finalMasterTime, registry: registry)
        XCTAssertEqual(tick.tickIndex, 1)

        for paneID in 0..<paneCount {
            let store = registry.store(for: paneID)!
            XCTAssertEqual(store.stats.acceptedFrames, framesPerPane, "pane \(paneID) must accept every frame")
            XCTAssertEqual(store.stats.droppedEncodedFrames, 0, "pane \(paneID) must lose 0 frames during 3 s stall")
            XCTAssertEqual(decoders[paneID].totalDecoded, framesPerPane, "pane \(paneID) must decode every frame")
            XCTAssertEqual(store.encodedCount, 0, "pane \(paneID) encoded queue must be fully drained")
            XCTAssertLessThanOrEqual(
                store.decodedFrames.count,
                PaneStoreConstants.maxDecodedFrames,
                "pane \(paneID) decoded count must respect AC-417 cap of 48"
            )
            XCTAssertEqual(
                MasterClock.paneState(store.paneStateInput(at: finalMasterTime), finalMasterTime),
                .ok,
                "pane \(paneID) must report .ok state after soak"
            )
            XCTAssertNotNil(tick.selectedFrames[paneID] ?? nil, "display link must select a frame for pane \(paneID)")
        }
    }
}

/// Per-pane "producer finished" flags shared between queues (Swift 6.2 rejects a captured `var`).
private final class DoneFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var flags: [Bool]
    init(count: Int) { flags = Array(repeating: false, count: count) }
    func isDone(_ pane: Int) -> Bool { lock.withLock { flags[pane] } }
    func setDone(_ pane: Int) { lock.withLock { flags[pane] = true } }
}
