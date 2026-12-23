// U-31 review round 1: callbacks never overlap or outlive stop() (H1), a slow onSample holds back the socket
// (C1), and bad media reconnects (M1). Fake opener, synthetic byte-built fMP4.

import SentinelCore
import XCTest

@testable import SentinelEye

@MainActor
final class LiveStreamRegressionTests: XCTestCase {
    func testARestartNeitherOverlapsNorDeliversAfterStop() async throws {
        let cameras = Cameras([
            [Media.initSegment(), Media.fragment(0xA1) + Media.fragment(0xA2) + Media.fragment(0xA3)],
            [Media.initSegment(), Media.fragment(0xB1)],
        ])
        let log = Journal()
        let gate = DispatchSemaphore(value: 0)
        let live = try stream(cameras) { tag in
            log.add("begin \(tag)")
            if tag == 0xA1 { gate.wait() }
            log.add("end \(tag)")
        }

        live.start()
        try await wait { log.entries == ["begin 161"] }
        live.stop()
        live.start()
        live.stop()
        live.start()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(log.entries, ["begin 161"], "the new run must wait for the old callback")

        gate.signal()
        try await wait { log.entries.count == 4 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(log.entries, ["begin 161", "end 161", "begin 177", "end 177"])
        XCTAssertEqual(cameras.count, 2, "a run stopped before it began must not connect")
        live.stop()
    }

    func testABlockedOnSampleStopsTheSocketReads() async throws {
        let cameras = Cameras([[Media.initSegment()]], repeating: Media.fragment(1))
        let gate = DispatchSemaphore(value: 0)
        let live = try stream(cameras) { _ in gate.wait() }

        live.start()
        try await wait { cameras.reads >= 2 }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(cameras.reads, 2, "the init segment and the one fragment being handled")
        live.stop()
        gate.signal()
    }

    func testAnEmptySampleReconnects() async throws {
        let cameras = Cameras([[Media.initSegment(), Media.fragment(1, size: 0)]])
        let live = try stream(cameras) { _ in }

        live.start()
        try await wait { cameras.count == 2 }
        if case .failed = live.state { XCTFail("an empty sample is not terminal") }
        live.stop()
    }

    func testAnUnsupportedCodecIsTerminal() async throws {
        let cameras = Cameras([[Media.initSegment(entry: "mp4v")]])
        let live = try stream(cameras) { _ in }

        live.start()
        try await wait { if case .failed = live.state { true } else { false } }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(cameras.count, 1)
    }

    private func stream(_ cameras: Cameras, onSample: @escaping @Sendable (UInt8) -> Void) throws -> LiveStream {
        let secret = try AppSecret("u31-regression-secret-0123456789abcdef")
        return LiveStream(
            connection: VerifiedConnection(port: 18994, secret: secret),
            config: MSEClientConfig(streamName: "t1_sub", stallTimeout: .seconds(30)),
            opener: { _, _, _ in cameras.open() },
            onConfig: { _ in },
            onSample: { onSample($0.data[$0.data.startIndex]) }
        )
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<6000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("condition not met within 30 s", file: file, line: line)
        throw CancellationError()
    }
}

/// One scripted socket per connection; `repeating` follows each script without end.
private final class Cameras: @unchecked Sendable {
    private let lock = NSLock()
    private var scripts: [[Data]]
    private let repeating: Data?
    private var opened = 0
    private var received = 0

    init(_ scripts: [[Data]], repeating: Data? = nil) {
        self.scripts = scripts
        self.repeating = repeating
    }

    var count: Int { lock.withLock { opened } }
    var reads: Int { lock.withLock { received } }

    func open() -> Camera {
        lock.withLock {
            opened += 1
            return Camera(self, scripts.isEmpty ? [] : scripts.removeFirst(), repeating)
        }
    }

    func didRead() { lock.withLock { received += 1 } }
}

private actor Camera: MSEWebSocketSession {
    private let cameras: Cameras
    private var script: [Data]
    private let repeating: Data?

    init(_ cameras: Cameras, _ script: [Data], _ repeating: Data?) {
        self.cameras = cameras
        self.script = script
        self.repeating = repeating
    }

    func sendText(_ text: String) async throws {}

    func receive() async throws -> MSEWireMessage {
        if let next = script.isEmpty ? repeating : script.removeFirst() {
            cameras.didRead()
            return .binary(next)
        }
        try await Task.sleep(for: .seconds(60))
        return .closed(code: 1000, reason: "")
    }

    func close() async {}
}

private final class Journal: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var entries: [String] { lock.withLock { lines } }

    func add(_ line: String) { lock.withLock { lines.append(line) } }
}

private enum Media {
    static func be32(_ v: UInt32) -> Data {
        Data([UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    static func box(_ type: String, _ payload: Data) -> Data {
        be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }

    static func initSegment(entry type: String = "avc1") -> Data {
        var entry = Data(count: 78)
        entry[25] = 64
        entry[27] = 48
        entry.append(box("avcC", Data([1, 0x64, 0, 0x29, 0xFF, 0xE0, 0])))
        let table = box("stsd", be32(0) + be32(1) + box(type, entry))
        let header = box("mdhd", be32(0) + be32(0) + be32(0) + be32(90_000) + be32(0) + be32(0))
        return box("moov", box("trak", box("mdia", header + box("minf", box("stbl", table)))))
    }

    /// A keyframe whose one byte of data is `tag`.
    static func fragment(_ tag: UInt8, size: UInt32 = 1) -> Data {
        let header = box("tfhd", be32(0x02_0030) + be32(1) + be32(size) + be32(0))
        let run = box("trun", be32(0) + be32(1))
        return box("moof", box("traf", header + run)) + box("mdat", Data([tag]))
    }
}
