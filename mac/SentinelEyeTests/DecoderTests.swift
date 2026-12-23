// U-32 / AC-303, AC-304, AC-323, F-164..F-166, M-020: the video decoder with its software fallback, and the tile
// pipeline that joins stream, decoder, status machine and veil. A fake session factory and a virtual clock drive the
// fallback; two tests decode tiny synthetic clips through real VideoToolbox. No backend, no footage, no rig.
//
// Public (module-internal) API the implementer must build.
//
// `mac/SentinelEye/Live/VideoDecoder.swift`
//
//   struct DecodedPicture: @unchecked Sendable {
//       let pixelBuffer: CVPixelBuffer; let pts: Int64; let timescale: UInt32
//       init(pixelBuffer: CVPixelBuffer, pts: Int64, timescale: UInt32)
//   }
//   enum DecodeOutput: Sendable { case picture(DecodedPicture), failed(OSStatus), dropped }
//
//   protocol VideoDecodeSession: AnyObject, Sendable {
//       var usesHardware: Bool { get }      // what VideoToolbox really did, not what was asked for
//       func decode(_ sample: FMP4Sample, completion: @escaping @Sendable (DecodeOutput) -> Void)
//       func invalidate()
//   }
//   protocol VideoDecodeSessionFactory: Sendable {
//       func makeSession(config: FMP4Config, hardware: Bool) throws -> any VideoDecodeSession
//   }
//   struct VideoToolboxSessionFactory: VideoDecodeSessionFactory { init() }
//
//   final class VideoDecoder: Sendable (or @unchecked Sendable) {
//       struct Policy: Equatable, Sendable {
//           var errorLimit: Int; var errorWindow: Duration; var silenceLimit: Duration
//           init(errorLimit: Int, errorWindow: Duration, silenceLimit: Duration)
//           static let standard: Policy          // 2 s window, 2 s silence; errorLimit is the implementer's `n`
//       }
//       enum Mode: Equatable, Sendable { case hardware, software }
//       struct Statistics: Equatable, Sendable {
//           var submitted: Int   // samples handed to a session
//           var decoded: Int     // pictures delivered
//           var errors: Int      // .failed completions and failed session creations
//           var dropped: Int     // .dropped completions
//       }
//       init(allowHardwareHEVC: Bool = false, policy: Policy = .standard,
//            factory: any VideoDecodeSessionFactory = VideoToolboxSessionFactory(),
//            now: @escaping @Sendable () -> Duration,
//            onPicture: @escaping @Sendable (DecodedPicture) -> Void,
//            onRestart: @escaping @Sendable () -> Void)      // once per fallback to software
//       var mode: Mode? { get }             // what the current session was asked for; nil before configure
//       var isRecovering: Bool { get }      // from a fallback until the new session's first picture
//       var statistics: Statistics { get }
//       func configure(_ config: FMP4Config)
//       func decode(_ sample: FMP4Sample)
//       func tick()                          // watchdog check, called by the owner about once a second or faster
//       func invalidate()
//   }
//
// Threading contract:
//   * The decoder has no queue of its own: configure/decode/tick are synchronous, and the software session is created
//     inside the call that decides to fall back.
//   * A completion is processed on whatever thread delivers it, before the completion returns. A fake calls it inside
//     decode on the calling thread; VideoToolbox calls it on its own thread WHILE decode is still blocked, so no lock
//     that the completion handler takes may be held across session.decode OR session.invalidate (that deadlocks:
//     decode on the stream's thread waits for the callback while the main thread invalidates).
//   * A completion from a session that has since been replaced is ignored.
//   * A fallback is sticky for the decoder: configuring it again with the same config (LiveStream delivers one after
//     every reconnect) must not ask for hardware again.
//
// `mac/SentinelEye/Live/TileView.swift`
//
//   @MainActor protocol TileStream: AnyObject {
//       var lastError: String? { get }
//       var isTerminal: Bool { get }        // .authRequired, .forbidden, .failed: the tile must not restart it
//       var isReconnecting: Bool { get }    // the stream is restarting itself: the tile must not restart it too
//       func start(); func stop()
//   }
//   extension LiveStream: TileStream
//   // Stream callbacks feed the decoder on the thread that calls them (LiveStream: off the main actor, one at a
//   // time); only UI state hops to the main actor.
//   // A config from the current stream means it has just (re)connected: the pipeline reports that to the machine
//   // (TileStatusMachine.streamReconnected), so the stream's own 12 s restart is not repeated by the tile.
//   typealias TileStreamMaker = @MainActor (_ quality: TileQuality,
//       _ onConfig: @escaping @Sendable (FMP4Config) -> Void,
//       _ onSample: @escaping @Sendable (FMP4Sample) -> Void) -> any TileStream
//
//   @MainActor @Observable final class TilePipeline {
//       init(cameraName: String?, quality: TileQuality, role: String?, recorderHost: String?,
//            now: @escaping @Sendable () -> Duration,
//            decoderFactory: any VideoDecodeSessionFactory = VideoToolboxSessionFactory(),
//            allowHardwareHEVC: Bool = false, policy: VideoDecoder.Policy = .standard,
//            makeStream: @escaping TileStreamMaker, onToast: @escaping @MainActor (String) -> Void)
//       func start(); func stop()
//       func tick()                       // machine and decoder watchdogs
//       func resume()                     // after system wake (NSWorkspace.didWakeNotification, screen unlock,
//                                         // M-024): restarts the stream, live or not
//       func appActivated()               // the app became active (NSApplication.didBecomeActiveNotification):
//                                         // restarts the stream only if the tile is not live at the time of the call
//       func requestQuality(_ quality: TileQuality)
//       var status: TileStatus { get }    // as of the last tick or stream event
//       var veil: TileVeil? { get }
//       var badge: String { get }
//       var loadingText: String? { get }
//       var statistics: VideoDecoder.Statistics { get }   // of the stream on screen
//   }
//   struct TileView: View { init(pipeline: TilePipeline) }   // AVSampleBufferDisplayLayer

import CoreMedia
import CoreVideo
import SentinelCore
import XCTest

@testable import SentinelEye

// MARK: - Decoder

final class DecoderTests: XCTestCase {
    private let limits = VideoDecoder.Policy(errorLimit: 3, errorWindow: .seconds(2), silenceLimit: .seconds(2))

    private func rig(_ codec: VideoCodec = .h264, allowHardwareHEVC: Bool = false,
                     factory: FakeFactory = FakeFactory()) -> Rig {
        let rig = Rig(factory: factory, policy: limits, allowHardwareHEVC: allowHardwareHEVC)
        rig.decoder.configure(Media.config(codec))
        return rig
    }

    // MARK: choice of decoder (AC-303, D-02)

    func testH264UsesHardware() {
        let rig = rig(.h264)
        XCTAssertEqual(rig.factory.requestedHardware, [true])
        XCTAssertEqual(rig.decoder.mode, .hardware)
        XCTAssertFalse(rig.decoder.isRecovering)
    }

    func testH265UsesSoftwareByDefault() {
        let rig = rig(.h265)
        XCTAssertEqual(rig.factory.requestedHardware, [false])
        XCTAssertEqual(rig.decoder.mode, .software)
    }

    func testH265HardwareOnlyWithTheToggle() {
        let rig = rig(.h265, allowHardwareHEVC: true)
        XCTAssertEqual(rig.factory.requestedHardware, [true])
        XCTAssertEqual(rig.decoder.mode, .hardware)
    }

    func testPicturesAreDeliveredAndCounted() {
        let rig = rig()
        rig.feed(milliseconds: 400)
        XCTAssertEqual(rig.pictures.count, 10)
        XCTAssertEqual(rig.decoder.statistics.submitted, 10)
        XCTAssertEqual(rig.decoder.statistics.decoded, 10)
        XCTAssertEqual(rig.decoder.statistics.errors, 0)
        XCTAssertEqual(rig.decoder.statistics.dropped, 0)
    }

    func testDroppedFramesAreCounted() {
        let rig = rig()
        rig.factory.set(hardware: .drop)
        rig.feed(milliseconds: 120)
        XCTAssertEqual(rig.decoder.statistics.dropped, 3)
        XCTAssertEqual(rig.decoder.statistics.decoded, 0)
        XCTAssertEqual(rig.decoder.statistics.errors, 0)
    }

    func testDecodeBeforeConfigureIsHarmless() {
        let rig = Rig(factory: FakeFactory(), policy: limits, allowHardwareHEVC: false)
        rig.decoder.decode(Media.sample(0, keyframe: true))
        rig.decoder.tick()
        XCTAssertNil(rig.decoder.mode)
        XCTAssertEqual(rig.pictures.count, 0)
    }

    func testAChangedConfigRebuildsTheSession() {
        let rig = rig(.h264)
        rig.feed(milliseconds: 80)
        rig.decoder.configure(Media.config(.h265))
        XCTAssertEqual(rig.factory.requestedHardware, [true, false])
        XCTAssertTrue(rig.factory.sessions[0].invalidated)
        XCTAssertEqual(rig.decoder.mode, .software)
    }

    func testInvalidateReleasesTheSession() {
        let rig = rig()
        rig.decoder.invalidate()
        XCTAssertTrue(rig.factory.sessions[0].invalidated)
    }

    // MARK: silence watchdog (AC-303: no output for 2 s while input flows)

    func testStandardPolicy() {
        XCTAssertEqual(VideoDecoder.Policy.standard.errorWindow, .seconds(2))
        XCTAssertEqual(VideoDecoder.Policy.standard.silenceLimit, .seconds(2))
        XCTAssertGreaterThanOrEqual(VideoDecoder.Policy.standard.errorLimit, 1)
    }

    func testNoOutputForTwoSecondsFallsBackToSoftware() {
        let rig = rig()
        rig.factory.set(hardware: .silent, software: .silent)
        rig.feed(milliseconds: 2000)  // last sample and tick at t = 1.96 s
        XCTAssertEqual(rig.factory.sessions.count, 1, "fell back before 2 s of silence")
        rig.feed(milliseconds: 120)   // past 2 s
        XCTAssertEqual(rig.factory.requestedHardware, [true, false])
        XCTAssertTrue(rig.factory.sessions[0].invalidated)
        XCTAssertEqual(rig.decoder.mode, .software)
        XCTAssertTrue(rig.decoder.isRecovering)
        XCTAssertEqual(rig.restarts.count, 1)
    }

    func testSlowOutputIsNotAStall() {
        let rig = rig()
        for index in 0..<200 {
            rig.factory.set(hardware: index % 37 == 0 ? .picture : .silent)  // a picture every 1.48 s
            rig.step(keyframe: index == 0)
        }
        XCTAssertEqual(rig.factory.sessions.count, 1)
        XCTAssertEqual(rig.restarts.count, 0)
    }

    func testNoInputIsNotAStall() {
        let rig = rig()
        rig.factory.set(hardware: .silent)
        rig.step(keyframe: true)  // one sample never answered, then the network goes quiet
        for _ in 0..<20 {
            rig.clock.advance(.seconds(1))
            rig.decoder.tick()
        }
        XCTAssertEqual(rig.factory.sessions.count, 1)
    }

    func testSilenceIsMeasuredAgainAfterAnInputGap() {
        let rig = rig()
        rig.feed(milliseconds: 400)
        rig.factory.set(hardware: .silent)
        rig.step()  // still unanswered when the network goes quiet
        for _ in 0..<10 {
            rig.clock.advance(.seconds(1))
            rig.decoder.tick()
        }
        rig.feed(milliseconds: 1900)
        XCTAssertEqual(rig.factory.sessions.count, 1, "a network gap is not a decoder stall")
        rig.feed(milliseconds: 320)
        XCTAssertEqual(rig.factory.sessions.count, 2)
    }

    // MARK: error watchdog (AC-303: n decode errors in 2 s)

    func testFewerThanTheLimitDoesNotFallBack() {
        let rig = rig()
        rig.factory.set(hardware: .fail)
        rig.feed(milliseconds: 80)
        rig.factory.set(hardware: .picture)
        rig.feed(milliseconds: 4000)
        XCTAssertEqual(rig.factory.sessions.count, 1)
        XCTAssertEqual(rig.decoder.statistics.errors, 2)
    }

    func testTheLimitWithinTwoSecondsFallsBack() {
        let rig = rig()
        rig.factory.set(hardware: .fail)
        rig.feed(milliseconds: 120)
        XCTAssertEqual(rig.factory.requestedHardware, [true, false])
        XCTAssertTrue(rig.factory.sessions[0].invalidated)
        XCTAssertEqual(rig.decoder.mode, .software)
        XCTAssertEqual(rig.restarts.count, 1)
        XCTAssertEqual(rig.decoder.statistics.errors, 3)
    }

    func testTheWindowSlides() {
        let rig = rig()
        rig.step(keyframe: true)                       // t = 0
        for at in [1900, 1940, 2100] {                 // three errors 200 ms apart, around the 2 s mark
            rig.factory.set(hardware: .picture)
            while rig.clock.milliseconds < at {
                rig.step()
            }
            rig.factory.set(hardware: .fail)
            rig.step()
        }
        XCTAssertEqual(rig.factory.requestedHardware, [true, false])
    }

    func testErrorsSpreadOverMoreThanTwoSecondsDoNotFallBack() {
        let rig = rig()
        for index in 0..<200 {
            rig.factory.set(hardware: index % 38 == 0 ? .fail : .picture)  // one error every 1.52 s
            rig.step(keyframe: index == 0)
        }
        XCTAssertEqual(rig.decoder.statistics.errors, 6)
        XCTAssertEqual(rig.factory.sessions.count, 1)
    }

    func testAHardwareSessionThatCannotBeCreatedFallsBack() {
        let factory = FakeFactory()
        factory.failCreation(hardware: true)
        let rig = rig(factory: factory)
        XCTAssertEqual(rig.decoder.mode, .software)
        rig.feed(milliseconds: 120)
        XCTAssertEqual(rig.pictures.count, 3)
    }

    func testNoSessionAtAllCountsAnErrorAndDoesNotCrash() {
        let factory = FakeFactory()
        factory.failCreation(hardware: true)
        factory.failCreation(hardware: false)
        let rig = rig(factory: factory)
        rig.feed(milliseconds: 3000)
        XCTAssertEqual(rig.pictures.count, 0)
        XCTAssertGreaterThan(rig.decoder.statistics.errors, 0)
    }

    // MARK: after the fallback

    func testRecoveryEndsWithTheFirstSoftwarePicture() {
        let rig = rig()
        rig.factory.set(hardware: .silent)
        rig.feed(milliseconds: 2400, keyEvery: 25)
        XCTAssertTrue(rig.decoder.isRecovering == (rig.pictures.count == 0))
        rig.feed(milliseconds: 1200, keyEvery: 25)
        XCTAssertFalse(rig.decoder.isRecovering)
        XCTAssertGreaterThan(rig.pictures.count, 0)
    }

    func testTheNewSessionStartsAtAKeyframe() {
        let rig = rig()
        rig.factory.set(hardware: .silent, software: .silent)
        rig.feed(milliseconds: 8100, keyEvery: 100)  // fallback at about 2 s, mid group; next keyframes at 4 and 8 s
        XCTAssertEqual(rig.factory.sessions.count, 2)
        XCTAssertEqual(rig.factory.sessions[1].samples.first?.isKeyframe, true)
    }

    func testLateCallbacksOfTheDiscardedSessionAreIgnored() {
        let rig = rig()
        rig.factory.set(hardware: .silent, software: .silent)
        rig.feed(milliseconds: 2200)
        XCTAssertEqual(rig.factory.sessions.count, 2)
        let errors = rig.decoder.statistics.errors
        rig.factory.sessions[0].complete(.picture(Media.picture(1)))
        for _ in 0..<5 { rig.factory.sessions[0].complete(.failed(-12909)) }
        XCTAssertEqual(rig.pictures.count, 0)
        XCTAssertTrue(rig.decoder.isRecovering)
        XCTAssertEqual(rig.decoder.statistics.errors, errors)
    }

    func testTheSameConfigAfterAFallbackStaysInSoftware() {
        let rig = rig()
        rig.factory.set(hardware: .silent)
        rig.feed(milliseconds: 2200)
        XCTAssertEqual(rig.decoder.mode, .software)
        rig.decoder.configure(Media.config(.h264))  // what a reconnect delivers
        rig.decoder.decode(Media.sample(1000, keyframe: true))
        XCTAssertEqual(rig.decoder.mode, .software)
        XCTAssertEqual(rig.factory.requestedHardware.filter { $0 }.count, 1)
    }

    func testSoftwareFailuresDoNotLoopOrReturnToHardware() {
        let rig = rig()
        rig.factory.set(hardware: .fail, software: .fail)
        rig.feed(milliseconds: 8000, keyEvery: 1)
        XCTAssertEqual(rig.factory.requestedHardware, [true, false])
        XCTAssertEqual(rig.restarts.count, 1)
    }

    func testFallbackAlsoAppliesToHardwareHEVC() {
        let rig = rig(.h265, allowHardwareHEVC: true)
        rig.factory.set(hardware: .fail)
        rig.feed(milliseconds: 120)
        XCTAssertEqual(rig.factory.requestedHardware, [true, false])
    }

    // MARK: threading (VideoToolbox calls back on its own thread while decode or invalidate is blocked)

    func testACompletionFromAnotherThreadDuringDecodeDoesNotDeadlock() {
        let rig = rig()
        rig.factory.set(hardware: .pictureFromAnotherThread)
        rig.step(keyframe: true)
        XCTAssertEqual(rig.factory.sessions[0].blockedCompletions, 0, "a lock was held across decode")
        XCTAssertEqual(rig.pictures.count, 1)
    }

    func testACompletionFromAnotherThreadDuringInvalidateDoesNotDeadlock() {
        for leave in [{ (decoder: VideoDecoder) in decoder.invalidate() },
                      { decoder in decoder.configure(Media.config(.h265)) }] {
            let rig = rig()
            rig.factory.set(hardware: .silent)
            rig.step(keyframe: true)
            rig.factory.sessions[0].completesDuringInvalidate()
            leave(rig.decoder)
            XCTAssertTrue(rig.factory.sessions[0].invalidated)
            XCTAssertEqual(rig.factory.sessions[0].blockedCompletions, 0, "a lock was held across invalidate")
        }
    }

    // MARK: real VideoToolbox on synthetic clips

    func testRealH264DecodesInSoftware() throws {
        let (config, samples) = try Media.demux(Media.h264Clip)
        let session = try VideoToolboxSessionFactory().makeSession(config: config, hardware: false)
        let outputs = Outputs()
        for sample in samples { session.decode(sample) { outputs.add($0) } }
        wait(for: outputs, count: samples.count)
        XCTAssertFalse(session.usesHardware)
        XCTAssertEqual(outputs.sizes, Array(repeating: [64, 64], count: samples.count))
        XCTAssertEqual(outputs.failures, [])
        session.invalidate()
    }

    func testRealDecodeThroughTheDecoder() throws {
        for (clip, codec) in [(Media.h264Clip, VideoCodec.h264), (Media.h265Clip, VideoCodec.h265)] {
            let (config, samples) = try Media.demux(clip)
            XCTAssertEqual(config.codec, codec)
            XCTAssertEqual(samples.count, 5)
            let pictures = Box<[Int64]>([])
            let decoder = VideoDecoder(
                now: { .zero },
                onPicture: { picture in pictures.update { $0.append(picture.pts) } },
                onRestart: {}
            )
            decoder.configure(config)
            samples.forEach { decoder.decode($0) }
            let deadline = Date().addingTimeInterval(5)
            while pictures.value.count < samples.count, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            XCTAssertEqual(pictures.value, samples.map(\.pts), "\(codec)")
            XCTAssertEqual(decoder.statistics.errors, 0, "\(codec)")
            XCTAssertEqual(decoder.mode, codec == .h264 ? .hardware : .software)
            decoder.invalidate()
        }
    }

    func testRealDecoderSurvivesGarbage() throws {
        let (config, _) = try Media.demux(Media.h264Clip)
        let session = try VideoToolboxSessionFactory().makeSession(config: config, hardware: false)
        let outputs = Outputs()
        session.decode(Media.sample(0, keyframe: true)) { outputs.add($0) }
        let deadline = Date().addingTimeInterval(5)
        while outputs.total == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(outputs.total, 1, "every decode gets exactly one completion")
        XCTAssertEqual(outputs.sizes, [], "garbage must not produce a picture")
        session.invalidate()
    }

    private func wait(for outputs: Outputs, count: Int) {
        let deadline = Date().addingTimeInterval(5)
        while outputs.total < count, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(outputs.total, count)
    }
}

// MARK: - Tile pipeline

@MainActor
final class TilePipelineTests: XCTestCase {
    private let clock = VirtualClock()
    private let factory = FakeFactory()
    private var streams: [FakeStream] = []
    private var toasts: [String] = []

    private func pipeline(role: String? = "viewer", quality: TileQuality = .sd) -> TilePipeline {
        let clock = clock
        let pipeline = TilePipeline(
            cameraName: "Front", quality: quality, role: role, recorderHost: "nvr.lan",
            now: { clock.now },
            decoderFactory: factory,
            policy: VideoDecoder.Policy(errorLimit: 3, errorWindow: .seconds(2), silenceLimit: .seconds(2)),
            makeStream: { quality, onConfig, onSample in
                let stream = FakeStream(quality: quality, onConfig: onConfig, onSample: onSample)
                self.streams.append(stream)
                return stream
            },
            onToast: { self.toasts.append($0) }
        )
        pipeline.start()
        return pipeline
    }

    private var running: [FakeStream] { streams.filter(\.isRunning) }
    private var starts: Int { streams.map(\.starts).reduce(0, +) }

    func testStartsOneStreamAndWaits() {
        let pipeline = pipeline()
        XCTAssertEqual(running.map(\.quality), [.sd])
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(pipeline.status, .wait)
        XCTAssertEqual(pipeline.veil?.message, "Connecting…")
        XCTAssertEqual(pipeline.badge, "SD")
        XCTAssertNil(pipeline.loadingText)
        pipeline.stop()
        XCTAssertEqual(running.count, 0)
    }

    func testAPictureMakesTheTileLive() async throws {
        let pipeline = pipeline()
        await streams[0].deliverConfig()
        await streams[0].deliverSample(0, keyframe: true)
        try await until { pipeline.tick(); return pipeline.status == .live }
        XCTAssertNil(pipeline.veil)
        XCTAssertEqual(pipeline.statistics.decoded, 1)
        pipeline.stop()
        XCTAssertTrue(factory.sessions.allSatisfy(\.invalidated))
    }

    func testViewersSeeOnlyTheBucketAndAdminsARedactedError() {
        for role in ["viewer", "operator", "admin"] {
            streams = []
            let pipeline = pipeline(role: role)
            streams[0].lastError = "dial tcp rtsp://admin:hunter2@192.168.1.10:554/x: i/o timeout"
            pipeline.tick()
            let veil = pipeline.veil
            XCTAssertEqual(veil?.message, "Can't reach the camera — retrying")
            let shown = [veil?.message, veil?.tooltip, veil?.accessibilityValue, veil?.diagnostic]
                .compactMap { $0 }.joined(separator: " | ")
            XCTAssertFalse(shown.contains("hunter2"), role)
            XCTAssertFalse(shown.contains("192.168"), role)
            XCTAssertEqual(shown.contains("dial tcp"), role == "admin", "\(role): \(shown)")
            pipeline.stop()
        }
    }

    func testReconnectsAfterTwelveSecondsWithoutAFrame() {
        let pipeline = pipeline()
        clock.advance(.milliseconds(11_999))
        pipeline.tick()
        XCTAssertEqual(starts, 1)
        clock.advance(.milliseconds(2))
        pipeline.tick()
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(running.count, 1)
        XCTAssertEqual(pipeline.status, .off)
        XCTAssertEqual(pipeline.veil?.message, "No signal — retrying")
        clock.advance(.seconds(11))
        pipeline.tick()
        XCTAssertEqual(starts, 2)
        clock.advance(.milliseconds(1_001))
        pipeline.tick()
        XCTAssertEqual(starts, 3)
        pipeline.stop()
    }

    func testDoesNotRestartATerminalStream() {
        let pipeline = pipeline()
        streams[0].isTerminal = true
        for _ in 0..<60 {
            clock.advance(.seconds(1))
            pipeline.tick()
        }
        XCTAssertEqual(starts, 1)
        pipeline.stop()
    }

    func testDoesNotRestartAStreamThatIsAlreadyReconnecting() {
        let pipeline = pipeline()
        streams[0].isReconnecting = true
        clock.advance(.milliseconds(12_001))
        pipeline.tick()
        XCTAssertEqual(starts, 1)
        pipeline.stop()
    }

    func testAStreamThatJustReconnectedIsNotRestartedAgain() async throws {
        let pipeline = pipeline()
        clock.advance(.milliseconds(11_900))
        await streams[0].deliverConfig()  // the stream restarted itself: init segment at once, no picture yet
        try await Task.sleep(for: .milliseconds(200))  // let the main actor take it in
        clock.advance(.milliseconds(101))  // 12.001 s without a picture
        pipeline.tick()
        XCTAssertEqual(starts, 1)
        clock.advance(.milliseconds(11_898))  // 23.899 s
        pipeline.tick()
        XCTAssertEqual(starts, 1)
        clock.advance(.milliseconds(2))  // more than 12 s after that reconnect
        pipeline.tick()
        XCTAssertEqual(starts, 2)
        pipeline.stop()
    }

    func testWakeReconnectsAtOnce() {
        let pipeline = pipeline()
        clock.advance(.seconds(1))
        pipeline.resume()
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(running.count, 1)
        pipeline.stop()
    }

    func testWakeRestartsALiveTileToo() async throws {
        let pipeline = pipeline()
        await streams[0].deliverConfig()
        await streams[0].deliverSample(0, keyframe: true)
        try await until { pipeline.tick(); return pipeline.status == .live }
        clock.advance(.seconds(1))
        pipeline.resume()
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(running.count, 1)
        pipeline.stop()
    }

    func testALiveTileSurvivesActivation() async throws {
        let pipeline = pipeline()
        await streams[0].deliverConfig()
        await streams[0].deliverSample(0, keyframe: true)
        try await until { pipeline.tick(); return pipeline.status == .live }
        clock.advance(.seconds(1))
        pipeline.appActivated()
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(streams.map(\.stops), [0], "a live stream must be left alone")
        XCTAssertEqual(pipeline.status, .live)
        XCTAssertNil(pipeline.veil)
        XCTAssertEqual(factory.sessions.map(\.invalidated), [false])
        await streams[0].deliverSample(1, keyframe: false)
        try await until { pipeline.statistics.decoded == 2 }
        pipeline.stop()
    }

    func testActivationRestartsATileThatIsNotLive() {
        let pipeline = pipeline()
        clock.advance(.seconds(1))
        pipeline.appActivated()
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(running.count, 1)
        pipeline.stop()
    }

    func testActivationRestartsATileThatStalledSinceItsLastTick() async throws {
        let pipeline = pipeline()
        await streams[0].deliverConfig()
        await streams[0].deliverSample(0, keyframe: true)
        try await until { pipeline.tick(); return pipeline.status == .live }
        clock.advance(.milliseconds(6_001))  // no tick: `status` still says live
        pipeline.appActivated()
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(running.count, 1)
        pipeline.stop()
    }

    func testHDSwitchKeepsTheSDStreamUntilTheHDPicture() async throws {
        let pipeline = pipeline()
        await streams[0].deliverConfig()
        await streams[0].deliverSample(0, keyframe: true)
        try await until { pipeline.tick(); return pipeline.status == .live }

        pipeline.requestQuality(.hd)
        XCTAssertEqual(running.map(\.quality), [.sd, .hd])
        XCTAssertEqual(pipeline.badge, "SD")
        XCTAssertEqual(pipeline.loadingText, "Loading HD…")

        let hd = try XCTUnwrap(running.last)
        await hd.deliverConfig()
        await hd.deliverSample(0, keyframe: true)
        try await until { pipeline.tick(); return pipeline.badge == "HD" }
        XCTAssertNil(pipeline.loadingText)
        XCTAssertEqual(running.map(\.quality), [.hd])
        XCTAssertEqual(pipeline.status, .live)
        XCTAssertEqual(toasts, [])
        pipeline.stop()
    }

    func testAnHDStreamWithoutAPictureIsDroppedAfterThirtySeconds() async throws {
        let pipeline = pipeline()
        let sd = streams[0]
        await sd.deliverConfig()
        await sd.deliverSample(0, keyframe: true)
        try await until { pipeline.tick(); return pipeline.status == .live }
        pipeline.requestQuality(.hd)

        for second in 1...31 {  // the SD stream keeps playing meanwhile
            clock.advance(.seconds(1))
            await sd.deliverSample(second, keyframe: false)
            try await until { pipeline.statistics.decoded == second + 1 }
            pipeline.tick()
            if second == 29 {
                XCTAssertEqual(pipeline.loadingText, "Loading HD…")
            }
        }
        XCTAssertEqual(toasts, ["Front: the HD stream could not be started. Keeping the current stream."])
        XCTAssertNil(pipeline.loadingText)
        XCTAssertEqual(pipeline.badge, "SD")
        XCTAssertEqual(running.map(\.quality), [.sd])
        XCTAssertEqual([sd.starts, sd.stops], [1, 0], "the current stream must be left alone")
        pipeline.stop()
    }

    func testADecoderFallbackShowsWaitUntilSoftwareDeliversAndPersistsNothing() async throws {
        let hevcKeys = { UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.lowercased().contains("hevc") } }
        let before = Set(hevcKeys())
        let pipeline = pipeline()
        let sd = streams[0]
        await sd.deliverConfig()
        await sd.deliverSample(0, keyframe: true)
        try await until { pipeline.tick(); return pipeline.status == .live }

        factory.set(hardware: .silent, software: .silent)
        for index in 1...60 {  // 2.4 s of input, no output: well inside the 6 s "live" window
            clock.advance(.milliseconds(40))
            await sd.deliverSample(index, keyframe: index % 25 == 0)
            pipeline.tick()
        }
        try await until { pipeline.tick(); return pipeline.status == .wait }
        XCTAssertEqual(factory.requestedHardware, [true, false])
        XCTAssertNotNil(pipeline.veil)

        factory.set(software: .picture)
        await sd.deliverSample(75, keyframe: true)
        try await until { pipeline.tick(); return pipeline.status == .live }
        XCTAssertEqual(Set(hevcKeys()), before)
        pipeline.stop()
    }

    func testTheViewTakesAPipeline() {
        let pipeline = pipeline()
        _ = TileView(pipeline: pipeline)
        pipeline.stop()
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("condition not met within 3 s", file: file, line: line)
        throw CancellationError()
    }
}

// MARK: - Fakes

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value { lock.withLock { stored } }

    func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

private final class VirtualClock: @unchecked Sendable {
    private let elapsed = Box(0)

    var milliseconds: Int { elapsed.value }
    var now: Duration { .seconds(500) + .milliseconds(elapsed.value) }

    func advance(_ step: Duration) {
        let parts = step.components
        elapsed.update { $0 += Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000) }
    }
}

private enum Behaviour: Sendable { case picture, silent, fail, drop, pictureFromAnotherThread }

private struct CreationFailed: Error {}

private final class FakeFactory: VideoDecodeSessionFactory, @unchecked Sendable {
    private struct State {
        var hardware = Behaviour.picture
        var software = Behaviour.picture
        var failing: Set<Bool> = []
        var sessions: [FakeSession] = []
        var requested: [Bool] = []
    }

    private let state = Box(State())

    var sessions: [FakeSession] { state.value.sessions }
    var requestedHardware: [Bool] { state.value.requested }

    func set(hardware: Behaviour? = nil, software: Behaviour? = nil) {
        state.update {
            $0.hardware = hardware ?? $0.hardware
            $0.software = software ?? $0.software
        }
    }

    func failCreation(hardware: Bool) { state.update { _ = $0.failing.insert(hardware) } }

    func behaviour(hardware: Bool) -> Behaviour { hardware ? state.value.hardware : state.value.software }

    func makeSession(config: FMP4Config, hardware: Bool) throws -> any VideoDecodeSession {
        if state.value.failing.contains(hardware) { throw CreationFailed() }
        let session = FakeSession(factory: self, usesHardware: hardware)
        state.update {
            $0.sessions.append(session)
            $0.requested.append(hardware)
        }
        return session
    }
}

private final class FakeSession: VideoDecodeSession, @unchecked Sendable {
    let usesHardware: Bool
    private unowned let factory: FakeFactory
    private let log = Box((samples: [FMP4Sample](), completions: [@Sendable (DecodeOutput) -> Void](), dead: false))

    init(factory: FakeFactory, usesHardware: Bool) {
        self.factory = factory
        self.usesHardware = usesHardware
    }

    private let completingOnInvalidate = Box(false)
    private let blocked = Box(0)

    var blockedCompletions: Int { blocked.value }
    var samples: [FMP4Sample] { log.value.samples }
    var invalidated: Bool { log.value.dead }

    func decode(_ sample: FMP4Sample, completion: @escaping @Sendable (DecodeOutput) -> Void) {
        log.update {
            $0.samples.append(sample)
            $0.completions.append(completion)
        }
        switch factory.behaviour(hardware: usesHardware) {
        case .picture: completion(.picture(Media.picture(sample.pts)))
        case .fail: completion(.failed(-12909))
        case .drop: completion(.dropped)
        case .silent: break
        case .pictureFromAnotherThread: deliverElsewhere(.picture(Media.picture(sample.pts)), to: completion)
        }
    }

    func invalidate() {
        log.update { $0.dead = true }
        if completingOnInvalidate.value, let completion = log.value.completions.last {
            deliverElsewhere(.picture(Media.picture(0)), to: completion)
        }
    }

    func completesDuringInvalidate() { completingOnInvalidate.update { $0 = true } }

    /// Like VideoToolbox: the callback runs on another thread and this call waits for it to return.
    private func deliverElsewhere(_ output: DecodeOutput, to completion: @escaping @Sendable (DecodeOutput) -> Void) {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            completion(output)
            done.signal()
        }
        if done.wait(timeout: .now() + 2) == .timedOut { blocked.update { $0 += 1 } }
    }

    /// Calls the newest completion this session was handed, as a late VideoToolbox callback would.
    func complete(_ output: DecodeOutput) { log.value.completions.last?(output) }
}

private final class Rig {
    let factory: FakeFactory
    let clock = VirtualClock()
    let decoder: VideoDecoder
    private let delivered = Box<[Int64]>([])
    private let restarted = Box<[Int]>([])
    private var index = 0

    var pictures: [Int64] { delivered.value }
    var restarts: [Int] { restarted.value }

    init(factory: FakeFactory, policy: VideoDecoder.Policy, allowHardwareHEVC: Bool) {
        self.factory = factory
        let clock = clock, delivered = delivered, restarted = restarted
        decoder = VideoDecoder(
            allowHardwareHEVC: allowHardwareHEVC,
            policy: policy,
            factory: factory,
            now: { clock.now },
            onPicture: { picture in delivered.update { $0.append(picture.pts) } },
            onRestart: { restarted.update { $0.append(clock.milliseconds) } }
        )
    }

    /// One sample at the current time, a watchdog tick, then 40 ms pass (25 fps).
    func step(keyframe: Bool = false) {
        decoder.decode(Media.sample(index, keyframe: keyframe))
        decoder.tick()
        clock.advance(.milliseconds(40))
        index += 1
    }

    func feed(milliseconds: Int, keyEvery: Int = 1000) {
        for _ in 0..<(milliseconds / 40) { step(keyframe: index % keyEvery == 0) }
    }
}

@MainActor
private final class FakeStream: TileStream {
    let quality: TileQuality
    private let onConfig: @Sendable (FMP4Config) -> Void
    private let onSample: @Sendable (FMP4Sample) -> Void
    var lastError: String?
    var isTerminal = false
    var isReconnecting = false
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var isRunning = false

    init(quality: TileQuality, onConfig: @escaping @Sendable (FMP4Config) -> Void,
         onSample: @escaping @Sendable (FMP4Sample) -> Void) {
        self.quality = quality
        self.onConfig = onConfig
        self.onSample = onSample
    }

    func start() {
        starts += 1
        isRunning = true
    }

    func stop() {
        stops += 1
        isRunning = false
    }

    // LiveStream calls these off the main actor, one at a time.
    func deliverConfig() async {
        let onConfig = onConfig
        await Task.detached { onConfig(Media.config(.h264)) }.value
    }

    func deliverSample(_ index: Int, keyframe: Bool) async {
        let onSample = onSample
        await Task.detached { onSample(Media.sample(index, keyframe: keyframe)) }.value
    }
}

private final class Outputs: @unchecked Sendable {
    private let state = Box((total: 0, sizes: [[Int]](), failures: [OSStatus]()))

    var total: Int { state.value.total }
    var sizes: [[Int]] { state.value.sizes }
    var failures: [OSStatus] { state.value.failures }

    func add(_ output: DecodeOutput) {
        state.update {
            $0.total += 1
            switch output {
            case let .picture(picture):
                $0.sizes.append([CVPixelBufferGetWidth(picture.pixelBuffer), CVPixelBufferGetHeight(picture.pixelBuffer)])
            case let .failed(status): $0.failures.append(status)
            case .dropped: break
            }
        }
    }
}

// MARK: - Synthetic media

private enum Media {
    static func config(_ codec: VideoCodec) -> FMP4Config {
        FMP4Config(
            codec: codec, sampleEntryType: codec == .h264 ? "avc1" : "hvc1", configRecord: Data([1, 2, 3]),
            nalLengthSize: 4, timescale: 90_000, width: 64, height: 64, preferSoftwareDecode: codec == .h265,
            defaultSampleDuration: 3600, defaultSampleSize: 0, defaultSampleFlags: 0
        )
    }

    static func sample(_ index: Int, keyframe: Bool) -> FMP4Sample {
        let time = Int64(index) * 3600
        return FMP4Sample(
            data: Data([0, 0, 0, 2, 0x65, 0xFF]), pts: time, dts: time, duration: 3600,
            flags: keyframe ? 0x0200_0000 : 0x0101_0000, isKeyframe: keyframe, timescale: 90_000
        )
    }

    static func picture(_ pts: Int64) -> DecodedPicture {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &buffer)
        return DecodedPicture(pixelBuffer: buffer!, pts: pts, timescale: 90_000)
    }

    static func demux(_ clip: String) throws -> (FMP4Config, [FMP4Sample]) {
        let data = try XCTUnwrap(Data(base64Encoded: clip, options: .ignoreUnknownCharacters))
        var demuxer = FMP4Demuxer()
        var config: FMP4Config?
        var samples: [FMP4Sample] = []
        for event in try demuxer.push(data) {
            switch event {
            case let .config(value): config = value
            case let .sample(value): samples.append(value)
            }
        }
        return (try XCTUnwrap(config), samples)
    }

    // Both clips: `ffmpeg -f lavfi -i testsrc=size=64x64:rate=25 -frames:v 5 -c:v libx264|libx265 -preset ultrafast
    // -bf 0 -g 5 -pix_fmt yuv420p -movflags +frag_every_frame+empty_moov+default_base_moof -f mp4` (encoder SEI
    // stripped with `-bsf:v filter_units`), base64.
    static let h264Clip = """
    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
    """

    static let h265Clip = """
    AAAAHGZ0eXBpc281AAACAGlzbzVpc282bXA0MQAAAxJtb292AAAAbG12aGQAAAAAAAAAAAAAAAAAAAPoAAAAAAABAAABAAAAAAAA
    AAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAACOXRy
    YWsAAABcdGtoZAAAAAMAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAA
    AAAAAAAAAEAAAAAAQAAAAEAAAAAAAdVtZGlhAAAAIG1kaGQAAAAAAAAAAAAAAAAAADIAAAAAAFXEAAAAAAAtaGRscgAAAAAAAAAA
    dmlkZQAAAAAAAAAAAAAAAFZpZGVvSGFuZGxlcgAAAAGAbWluZgAAABR2bWhkAAAAAQAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAA
    AAAAAAABAAAADHVybCAAAAABAAABQHN0YmwAAAD0c3RzZAAAAAAAAAABAAAA5GhldjEAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAA
    QABAAEgAAABIAAAAAAAAAAEMTGF2YyBsaWJ4MjY1AAAAAAAAAAAAAAAAAAAAAAAAAAAY//8AAAB0aHZjQwEBYAAAAJAAAAAAAB7w
    APz9+PgAAA8DIAABABhAAQwB//8BYAAAAwCQAAADAAADAB66AkAhAAEAKEIBAQFgAAADAJAAAAMAAAMAHqAggQWW6SkwvAWgIAAA
    AwAgAAADAyEiAAEABkQBwHPAiQAAAApmaWVsAQAAAAAQcGFzcAAAAAEAAAABAAAAEHN0dHMAAAAAAAAAAAAAABBzdHNjAAAAAAAA
    AAAAAAAUc3RzegAAAAAAAAAAAAAAAAAAABBzdGNvAAAAAAAAAAAAAAAobXZleAAAACB0cmV4AAAAAAAAAAEAAAABAAAAAAAAAAAA
    AAAAAAAAPXVkdGEAAAA1bWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAAAIaWxzdAAAAGhtb29mAAAA
    EG1maGQAAAAAAAAAAQAAAFB0cmFmAAAAHHRmaGQAAgA4AAAAAQAAAgAAAATHAQEAAAAAABR0ZmR0AQAAAAAAAAAAAAAAAAAAGHRy
    dW4AAAAFAAAAAQAAAHACAAAAAAAEz21kYXQAAAAYQAEMAf//AWAAAAMAkAAAAwAAAwAeugJAAAAAKEIBAQFgAAADAJAAAAMAAAMA
    HqAggQWW6SkwvAWgIAAAAwAgAAADAyEAAAAGRAHAc8CJAAAEcSgBrHag9cAQrq/QCQaVuCbuGqUzBVKW8LeoNV7Ssp4yLMrDECyS
    NWe+hriEKP0T6Q7BQtlWxT0yWITXIb1j+uiliSPaMUJMtOrzMYmmGa0aFEigSQsHxHs0MdjYGBl26j5+KMrP/2q8jVTZJuQ4n539
    tSINjFu3j99QcBMWyjx96fmvsfYXp5H8+Lt9dxSxM1HnUHAJfB0d4hpeoI4gRGSAryESVchDc06CpLcMVmu6FRgPlksCgoqf1EMs
    wchbjb4WpZ1ZObWMw1vLQTsblX+VuwiDoCUisJj9ZwQvRcyJfLBqXybZk8GEcL8u+6pcyrYHdHS9Sbt2+dIU/ia09zhCMvQF2b1a
    HeIjA1HckwTM50liBFsLe5MARYjiBC+3A+uTj2lwY74e/PcF0VOgDB46fbd/clTNAFLaZIKxThie97vvIj/Ydcoc0fbRZVbIobyr
    fdznBVzlKUxd1ahgm6UxbWCKi+YCFh6NlGzeeR8PAkzTosqN366rJeHG1//+8TcBzNmiJe2WV0Git7N7BjgZQdNy99r7sdIl/292
    fsa+Q7waHFEcUub026yfEemiPG7p/SDiekBLfLTMUbQ9bgUHdbutrLHBo4CvBtYAwOcmA1l690vw4tp+husJuOgkaVw2lJuyfsoq
    GxoT8wwxEO1kBmakK+jniBXXTQiNhv4ORGxcG4noY3DfAA8fTffzQMWAB7TSDNjWN2no1OrnyLZ2KWzsyxctqY/z39QOc8O0ajYn
    VCDp7jEVxDaL5XoBXpW2COzMsl5VQ9BD0RdSkLv6Vtr2jBhfu0NJ0iOWXV0JCK+Ae4NA7LU2dqeW7XD/8BDacESJPYwn5omxMgqQ
    MtjgYcLXKbuwGzN1/4Jw4lAp0oYJ0xQG37VPiGcgfaAykvjjLGMnkSNAZMzeMtSPvUhV+QXmCo0uZ76pnsi/nudchlNgvbJ132+N
    OuNdoqpfniTybjlMe7sR+awCcRJUIg+MWq3+Q+7BxZKm+1DEjPxQ1Ot+BZcg+Fn4JHXj4DQL2eX+vXjas4cPPpqjRoC7DArC9IU8
    SjaNi9YO43Wc3xcMiKXGUXXrkNCSzcrj6zlJ8RmuOsdXQIfIlsM2uH16cFQP8nk+L6V0KRcx32I6GXxDH53DzeRYGZ+gSnTJyPX4
    lV2nybxw9g2zBjIEYgal3YiqmQwTFhdeR7FgO2/YSkI/ZT8r97tlayOl+wrf3LzVUDKlPgVd0uBvJDDKTKmRTqGYmb7DYS0TYyPU
    +7Gp2x6V+2g4ytGtqODYINQ/dDtcubnLcJhIrF1mD5sIXqFnQImUNvxihutYyTHiJe/uo3eVmhV2cwGMwUNSpu1aK2ILWATI305A
    SDYtvuVmYNOXttd7c1zHRl7R2/+hXk7JUkQHCGejmpogEyqZLAQYwVH679HD8fEKF3D0baw4ACUy7QCJI1xPNb/lf7uvw15fOs22
    7TmNYE1nxxdpkIjH4fxBxsNOm/4zlHbd7jWsMTyXci1xYe0g6yHHk6cs5aPqcRpIgAAAAGRtb29mAAAAEG1maGQAAAAAAAAAAgAA
    AEx0cmFmAAAAHHRmaGQAAgA4AAAAAQAAAgAAAAANAQEAAAAAABR0ZmR0AQAAAAAAAAAAAAIAAAAAFHRydW4AAAABAAAAAQAAAGwA
    AAAVbWRhdAAAAAkCAdAJeIOwoJgAAABkbW9vZgAAABBtZmhkAAAAAAAAAAMAAABMdHJhZgAAABx0ZmhkAAIAOAAAAAEAAAIAAAAA
    IwEBAAAAAAAUdGZkdAEAAAAAAAAAAAAEAAAAABR0cnVuAAAAAQAAAAEAAABsAAAAK21kYXQAAAAfAgHQEf4g5K/mimFTpP4r6tG6
    GBhvonF4PmOJkGz89AAAAGRtb29mAAAAEG1maGQAAAAAAAAABAAAAEx0cmFmAAAAHHRmaGQAAgA4AAAAAQAAAgAAAAAaAQEAAAAA
    ABR0ZmR0AQAAAAAAAAAAAAYAAAAAFHRydW4AAAABAAAAAQAAAGwAAAAibWRhdAAAABYCAdAZ/iDkr+axomc5LbxV+l0OG7P4AAAA
    ZG1vb2YAAAAQbWZoZAAAAAAAAAAFAAAATHRyYWYAAAAcdGZoZAACADgAAAABAAACAAAAABUBAQAAAAAAFHRmZHQBAAAAAAAAAAAA
    CAAAAAAUdHJ1bgAAAAEAAAABAAAAbAAAAB1tZGF0AAAAEQIB0CH+IOyv6NwC77vWTsOIAAAAj21mcmEAAAB3dGZyYQEAAAAAAAAB
    AAAAAAAAAAUAAAAAAAAAAAAAAAAAAAMuAQEBAAAAAAAAAgAAAAAAAAAIZQEBAQAAAAAAAAQAAAAAAAAACN4BAQEAAAAAAAAGAAAA
    AAAAAAltAQEBAAAAAAAACAAAAAAAAAAJ8wEBAQAAABBtZnJvAAAAAAAAAI8=
    """
}
