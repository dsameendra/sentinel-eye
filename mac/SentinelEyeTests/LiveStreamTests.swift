// U-31: LiveStream's lifecycle with a fake opener and synthetic byte-built fMP4 (no backend, no footage).

import SentinelCore
import XCTest

@testable import SentinelEye

@MainActor
final class LiveStreamTests: XCTestCase {
    func testDeliversConfigThenSampleAndRestartsAfterStop() async throws {
        let sockets = Sockets([[.binary(Media.initSegment + Media.fragment)], [.binary(Media.initSegment + Media.fragment)]])
        let log = Log()
        let live = try stream(sockets, log)

        for run in 1...2 {
            live.start()
            try await wait { log.entries.count == 2 * run }
            try await wait { live.currentConfig != nil }
            XCTAssertEqual(live.currentConfig?.width, 64)
            live.stop()
            XCTAssertEqual(live.state, .stopped)
            try await wait { sockets.sessions.count == run && sockets.sessions[run - 1].isClosed }
        }
        XCTAssertEqual(log.entries, ["config", "sample", "config", "sample"])
    }

    func testAuthRequiredIsTerminal() async throws {
        let sockets = Sockets([[.closed(code: 4401, reason: "")]])
        let live = try stream(sockets, Log())

        live.start()
        try await wait { live.state == .authRequired }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(sockets.sessions.count, 1)
        XCTAssertEqual(live.state, .authRequired)
        live.stop()
    }

    func testForbiddenIsTerminal() async throws {
        let sockets = Sockets([[.closed(code: 4403, reason: "")]])
        let live = try stream(sockets, Log())

        live.start()
        try await wait { live.state == .forbidden }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(sockets.sessions.count, 1)
        XCTAssertEqual(live.state, .forbidden)
        live.stop()
    }

    func testMalformedFragmentReconnects() async throws {
        let sockets = Sockets([[.binary(Data(count: 8))]])
        let live = try stream(sockets, Log())

        live.start()
        try await wait { sockets.sessions.count == 2 }
        XCTAssertTrue(sockets.sessions[0].isClosed)
        if case .failed = live.state { XCTFail("a malformed fragment is not terminal") }
        live.stop()
    }

    private func stream(_ sockets: Sockets, _ log: Log) throws -> LiveStream {
        let secret = try AppSecret("u31-livestream-secret-0123456789abcdef")
        return LiveStream(
            connection: VerifiedConnection(port: 18995, secret: secret),
            config: MSEClientConfig(streamName: "t1_sub", stallTimeout: .seconds(30)),
            opener: { _, _, _ in sockets.open() },
            onConfig: { _ in log.add("config") },
            onSample: { _ in log.add("sample") }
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

/// Hands out one scripted session per connection; further connections stay open and silent.
private final class Sockets: @unchecked Sendable {
    private let lock = NSLock()
    private var scripts: [[MSEWireMessage]]
    private var opened: [Session] = []

    init(_ scripts: [[MSEWireMessage]]) { self.scripts = scripts }

    var sessions: [Session] { lock.withLock { opened } }

    func open() -> Session {
        lock.withLock {
            let session = Session(scripts.isEmpty ? [] : scripts.removeFirst())
            opened.append(session)
            return session
        }
    }
}

private final class Session: MSEWebSocketSession, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [MSEWireMessage]
    private var closed = false

    init(_ script: [MSEWireMessage]) { self.script = script }

    var isClosed: Bool { lock.withLock { closed } }

    func sendText(_ text: String) async throws {}

    func receive() async throws -> MSEWireMessage {
        if let next = lock.withLock({ script.isEmpty ? nil : script.removeFirst() }) {
            return next
        }
        try await Task.sleep(for: .seconds(60))
        return .closed(code: 1000, reason: "")
    }

    func close() async { lock.withLock { closed = true } }
}

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var entries: [String] { lock.withLock { lines } }

    func add(_ line: String) { lock.withLock { lines.append(line) } }
}

/// The smallest init segment and fragment the demuxer accepts.
private enum Media {
    static func be32(_ v: UInt32) -> Data {
        Data([UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    static func box(_ type: String, _ payload: Data) -> Data {
        be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }

    static var initSegment: Data {
        var entry = Data(count: 78)
        entry[25] = 64
        entry[27] = 48
        entry.append(box("avcC", Data([1, 0x64, 0, 0x29, 0xFF, 0xE0, 0])))
        let table = box("stsd", be32(0) + be32(1) + box("avc1", entry))
        let header = box("mdhd", be32(0) + be32(0) + be32(0) + be32(90_000) + be32(0) + be32(0))
        return box("moov", box("trak", box("mdia", header + box("minf", box("stbl", table)))))
    }

    static var fragment: Data {
        // tfhd: default size 2, default flags 0 (a keyframe); one sample, no data_offset.
        let header = box("tfhd", be32(0x02_0030) + be32(1) + be32(2) + be32(0))
        let run = box("trun", be32(0) + be32(1))
        return box("moof", box("traf", header + run)) + box("mdat", Data([1, 2]))
    }
}
