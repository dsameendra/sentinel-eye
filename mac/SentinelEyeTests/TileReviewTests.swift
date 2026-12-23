// U-32 review: terminal streams must leave an error the veil shows without a spinner, a slow draw must not hold up the
// main actor or let a retired stream draw late, and the view must pass activation and wake on to its pipeline.
// Synthetic bytes and fakes only.

import AppKit
import CoreVideo
import SentinelCore
import SwiftUI
import XCTest

@testable import SentinelEye

@MainActor
final class TileReviewTests: XCTestCase {
    private let elapsed = Box(Duration.seconds(100))

    // MARK: terminal streams

    func testAnUnsupportedCodecLeavesAnErrorTheVeilRecognises() async throws {
        let live = try liveStream { OneMessage(.binary(Media.unsupportedInitSegment)) }
        live.start()
        try await until { if case .failed = live.state { true } else { false } }
        XCTAssertTrue(live.isTerminal)
        XCTAssertEqual(ErrorBucket(live.lastError), .format, live.lastError ?? "nil")
        live.stop()
    }

    func testEveryTerminalStateLeavesAnError() async throws {
        let closes: [UInt16] = [4401, 4403]
        var streams = try closes.map { code in try liveStream { OneMessage(.closed(code: code, reason: "")) } }
        streams.append(try liveStream { throw VerifiedConnectionError.unverified(port: 18995, reason: "synthetic") })
        for live in streams {
            live.start()
            try await until { live.isTerminal }
            let error = try XCTUnwrap(live.lastError, "\(live.state)")
            // None of these is the recorder refusing its login, and none may claim to be.
            XCTAssertEqual(ErrorBucket(error), .connecting, error)
            live.stop()
        }
    }

    func testATerminalTileShowsAnErrorInsteadOfProgress() {
        for (error, message) in [
            ("Unsupported video format (codecs not matched): synthetic", ErrorBucket.format.message),
            ("This account may not watch this camera", "No signal"),
            (nil, "No signal"),
        ] as [(String?, String)] {
            let stream = FakeStream()
            let pipeline = pipeline(role: "viewer") { _, _, _ in stream }
            XCTAssertEqual(pipeline.veil?.showsProgress, true, "a connecting tile spins")
            stream.isTerminal = true
            stream.lastError = error
            for wait in [1, 30] {
                advance(.seconds(wait))
                pipeline.tick()
                XCTAssertEqual(pipeline.veil?.message, message, "after \(wait) s, \(error ?? "nil")")
                XCTAssertEqual(pipeline.veil?.accessibilityValue, message)
                XCTAssertEqual(pipeline.veil?.showsProgress, false)
                XCTAssertNil(pipeline.veil?.tooltip, "a viewer sees no raw error, and nothing is retrying")
            }
            pipeline.stop()
        }
    }

    // MARK: drawing

    func testAStalledDrawDoesNotHoldUpTheMainActorAndARetiredStreamCannotDrawLate() throws {
        let sink = BlockingSink()
        let inbox = TileInbox(now: { .zero }, screen: sink, wake: {})
        inbox.setOnScreen(true)
        let picture = try Media.picture()
        DispatchQueue.global().async { inbox.picture(picture) }
        XCTAssertEqual(sink.entered.wait(timeout: .now() + 5), .success)

        let taken = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = inbox.take()
            taken.signal()
        }
        XCTAssertEqual(taken.wait(timeout: .now() + 2), .success, "taking the news waited for the draw")

        let retired = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            inbox.setOnScreen(false)
            retired.signal()
        }
        XCTAssertEqual(retired.wait(timeout: .now() + 0.2), .timedOut, "retired while a draw was still in progress")

        sink.release.signal()
        XCTAssertEqual(retired.wait(timeout: .now() + 5), .success)
        inbox.picture(picture)
        XCTAssertEqual(sink.count, 1, "a retired stream drew")
    }

    // MARK: wiring

    func testTheViewWiresActivationAndWake() async throws {
        let stream = FakeStream()
        var config: (@Sendable (FMP4Config) -> Void)?
        var sample: (@Sendable (FMP4Sample) -> Void)?
        let pipeline = pipeline(role: "viewer") { _, onConfig, onSample in
            config = onConfig
            sample = onSample
            return stream
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 90), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TileView(pipeline: pipeline))
        window.orderFrontRegardless()
        defer {
            pipeline.stop()
            window.close()
        }
        let (onConfig, onSample) = (try XCTUnwrap(config), try XCTUnwrap(sample))
        onConfig(Media.config)
        onSample(Media.sample)
        try await until { pipeline.status == .live }
        try await Task.sleep(for: .milliseconds(200))

        let started = stream.starts
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(stream.starts, started, "activation restarted a live tile")

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        try await until { stream.starts == started + 1 }

        advance(.milliseconds(6_100))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await until { stream.starts > started + 1 }
    }

    // MARK: helpers

    private func advance(_ step: Duration) { elapsed.update { $0 += step } }

    private func pipeline(role: String, makeStream: @escaping TileStreamMaker) -> TilePipeline {
        let elapsed = elapsed
        let pipeline = TilePipeline(cameraName: "Front", quality: .sd, role: role, recorderHost: nil,
                                    now: { elapsed.value }, decoderFactory: InstantFactory(),
                                    makeStream: makeStream, onToast: { _ in })
        pipeline.start()
        return pipeline
    }

    private func liveStream(_ open: @escaping @Sendable () throws -> OneMessage) throws -> LiveStream {
        LiveStream(
            connection: VerifiedConnection(port: 18995, secret: try AppSecret("u32-review-secret-0123456789abcdef00")),
            config: MSEClientConfig(streamName: "t1_sub", stallTimeout: .seconds(30)),
            opener: { _, _, _ in try open() },
            onConfig: { _ in },
            onSample: { _ in })
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<2000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("condition not met within 10 s", file: file, line: line)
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

@MainActor
private final class FakeStream: TileStream {
    var lastError: String?
    var isTerminal = false
    var isReconnecting = false
    private(set) var starts = 0
    func start() { starts += 1 }
    func stop() {}
}

/// Delivers one message, then stays open and silent.
private final class OneMessage: MSEWebSocketSession, @unchecked Sendable {
    private let lock = NSLock()
    private var message: MSEWireMessage?
    init(_ message: MSEWireMessage) { self.message = message }
    func sendText(_ text: String) async throws {}
    func receive() async throws -> MSEWireMessage {
        if let next = lock.withLock({ defer { message = nil }; return message }) { return next }
        try await Task.sleep(for: .seconds(60))
        return .closed(code: 1000, reason: "")
    }
    func close() async {}
}

private final class BlockingSink: TileSink, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var shown = 0
    var count: Int { lock.withLock { shown } }
    func show(_ picture: DecodedPicture) {
        lock.withLock { shown += 1 }
        entered.signal()
        _ = release.wait(timeout: .now() + 10)
    }
}

private struct InstantFactory: VideoDecodeSessionFactory {
    func makeSession(config: FMP4Config, hardware: Bool) throws -> any VideoDecodeSession { InstantSession() }
}

private final class InstantSession: VideoDecodeSession {
    var usesHardware: Bool { false }
    func decode(_ sample: FMP4Sample, completion: @escaping @Sendable (DecodeOutput) -> Void) {
        guard let picture = try? Media.picture() else { return completion(.dropped) }
        completion(.picture(picture))
    }
    func invalidate() {}
}

private enum Media {
    static let config = FMP4Config(
        codec: .h264, sampleEntryType: "avc1", configRecord: Data([1, 2, 3]), nalLengthSize: 4, timescale: 90_000,
        width: 16, height: 16, preferSoftwareDecode: false, defaultSampleDuration: 3600, defaultSampleSize: 0,
        defaultSampleFlags: 0)
    static let sample = FMP4Sample(
        data: Data([0, 0, 0, 1, 0x65]), pts: 0, dts: 0, duration: 3600, flags: 0x0200_0000, isKeyframe: true,
        timescale: 90_000)

    static func picture() throws -> DecodedPicture {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &buffer)
        return DecodedPicture(pixelBuffer: try XCTUnwrap(buffer), pts: 0, timescale: 90_000)
    }

    private static func be32(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    private static func box(_ type: String, _ payload: Data) -> Data {
        be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }

    /// An init segment whose video sample entry is one the demuxer does not decode.
    static var unsupportedInitSegment: Data {
        let table = box("stsd", be32(0) + be32(1) + box("vp09", Data(count: 78)))
        let header = box("mdhd", be32(0) + be32(0) + be32(0) + be32(90_000) + be32(0) + be32(0))
        return box("moov", box("trak", box("mdia", header + box("minf", box("stbl", table)))))
    }
}
