// U-32 / AC-303, AC-304 (LO): N real TilePipelines (real LiveStream, real VideoToolbox) against the synthetic rig.
//
// Run only by tools/mac_it_tile_soak.py, which starts the rig, sets SENTINEL_SOAK_* (through xcodebuild's
// TEST_RUNNER_ prefix) and judges the JSON written to SENTINEL_SOAK_OUT. A plain test run skips it. Public API is the
// one described in DecoderTests.swift plus U-31's LiveStream and VerifiedConnection.

import SentinelCore
import XCTest

@testable import SentinelEye

@MainActor
final class TileSoakTests: XCTestCase {
    func testTileSoak() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["SENTINEL_SOAK_OUT"] else { throw XCTSkip("run by tools/mac_it_tile_soak.py") }
        let port = try XCTUnwrap(env["SENTINEL_SOAK_PORT"])
        let secret = try XCTUnwrap(env["SENTINEL_SOAK_SECRET"])
        let tiles = try XCTUnwrap(env["SENTINEL_SOAK_TILES"].flatMap { Int($0) })
        let seconds = try XCTUnwrap(env["SENTINEL_SOAK_SECONDS"].flatMap { Int($0) })
        let software = env["SENTINEL_SOAK_SOFTWARE"] == "1"

        let origin = ContinuousClock.now
        let tallies = (0..<tiles).map { _ in Tally() }
        var pipelines: [TilePipeline] = []
        var streams: [[CountingStream]] = Array(repeating: [], count: tiles)
        for (index, tally) in tallies.enumerated() {
            let connection = VerifiedConnection(port: try XCTUnwrap(.init(port)), secret: try AppSecret(secret))
            let name = "t\(index + 1)_sub"
            pipelines.append(TilePipeline(
                cameraName: name, quality: .sd, role: "admin", recorderHost: nil,
                now: { ContinuousClock.now - origin },
                decoderFactory: TallyFactory(tally: tally, software: software),
                makeStream: { _, onConfig, onSample in
                    let stream = CountingStream(LiveStream(
                        connection: connection,
                        config: MSEClientConfig(streamName: name),
                        onConfig: onConfig,
                        onSample: { sample in
                            tally.update { $0.received += 1 }
                            onSample(sample)
                        }
                    ))
                    streams[index].append(stream)
                    return stream
                },
                onToast: { _ in }
            ))
        }
        pipelines.forEach { $0.start() }
        defer { pipelines.forEach { $0.stop() } }

        func run(for duration: Duration, until done: () -> Bool = { false }) async throws {
            let end = ContinuousClock.now + duration
            while ContinuousClock.now < end, !done() {
                pipelines.forEach { $0.tick() }
                try await Task.sleep(for: .milliseconds(250))
            }
        }

        try await run(for: .seconds(60)) { pipelines.allSatisfy { $0.status == .live } }
        let becameLive = pipelines.allSatisfy { $0.status == .live }
        let before = tallies.map(\.counts)
        try Data().write(to: URL(fileURLWithPath: out + ".ready"))
        try await run(for: .seconds(seconds))
        let after = tallies.map(\.counts)

        let report = Report(
            becameLive: becameLive,
            tiles: tallies.indices.map { index in
                let first = before[index], last = after[index]
                return Report.Tile(
                    received: last.received - first.received,
                    submitted: last.submitted - first.submitted,
                    pictures: last.pictures - first.pictures,
                    dropped: last.dropped - first.dropped,
                    errors: last.errors,
                    hardware: last.hardware,
                    pictureTimes: last.pictureTimes,
                    status: pipelines[index].status.rawValue,
                    starts: streams[index].map(\.starts).reduce(0, +),
                    streamState: streams[index].last.map { String(describing: $0.live.state) } ?? "",
                    streamError: streams[index].last?.lastError ?? ""
                )
            }
        )
        try JSONEncoder().encode(report).write(to: URL(fileURLWithPath: out))
    }
}

private struct Report: Encodable {
    struct Tile: Encodable {
        var received: Int
        var submitted: Int
        var pictures: Int
        var dropped: Int
        var errors: [Int32]        // every decode error since the start
        var hardware: [Bool]       // per session, what VideoToolbox really used
        var pictureTimes: [Double] // Unix time, to find the gap around a go2rtc kill
        var status: String
        var starts: Int            // stream start() calls: 1 plus the tile's own restarts
        var streamState: String    // of the newest stream, to explain a tile that did not come back
        var streamError: String    // synthetic rig only, so there is nothing to redact
    }

    var becameLive: Bool
    var tiles: [Tile]
}

/// LiveStream with its restarts counted.
@MainActor
private final class CountingStream: TileStream {
    let live: LiveStream
    private(set) var starts = 0

    init(_ live: LiveStream) { self.live = live }

    var lastError: String? { live.lastError }
    var isTerminal: Bool { live.isTerminal }
    var isReconnecting: Bool { live.isReconnecting }

    func start() {
        starts += 1
        live.start()
    }

    func stop() { live.stop() }
}

private struct Counts {
    var received = 0
    var submitted = 0
    var pictures = 0
    var dropped = 0
    var errors: [Int32] = []
    var hardware: [Bool] = []
    var pictureTimes: [Double] = []
}

private final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = Counts()

    var counts: Counts { lock.withLock { stored } }

    func update(_ change: (inout Counts) -> Void) { lock.withLock { change(&stored) } }
}

/// The real VideoToolbox factory, with every outcome counted. `software` forces software decode (CI).
private struct TallyFactory: VideoDecodeSessionFactory {
    let tally: Tally
    let software: Bool

    func makeSession(config: FMP4Config, hardware: Bool) throws -> any VideoDecodeSession {
        let inner = try VideoToolboxSessionFactory().makeSession(config: config, hardware: hardware && !software)
        tally.update { $0.hardware.append(inner.usesHardware) }
        return TallySession(inner: inner, tally: tally)
    }
}

private final class TallySession: VideoDecodeSession {
    let inner: any VideoDecodeSession
    let tally: Tally

    init(inner: any VideoDecodeSession, tally: Tally) {
        self.inner = inner
        self.tally = tally
    }

    var usesHardware: Bool { inner.usesHardware }

    func decode(_ sample: FMP4Sample, completion: @escaping @Sendable (DecodeOutput) -> Void) {
        let tally = tally
        tally.update { $0.submitted += 1 }
        inner.decode(sample) { output in
            tally.update {
                switch output {
                case .picture:
                    $0.pictures += 1
                    $0.pictureTimes.append(Date().timeIntervalSince1970)
                case let .failed(status): $0.errors.append(status)
                case .dropped: $0.dropped += 1
                }
            }
            completion(output)
        }
    }

    func invalidate() { inner.invalidate() }
}
