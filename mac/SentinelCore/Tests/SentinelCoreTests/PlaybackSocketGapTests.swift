// U-03 mutation gaps S8/S9/S12/S18/S22/S23/S24/M20 (AC-401, AC-402). Additive to the frozen suites; pins behaviour the
// first suites did not. Uses tools/mac_playback_ws_stub.py (raw WebSocket stub) where the real handler cannot script it.
//   S8/S9   maximumMessageSize is applied: a 2 MiB frame (over URLSession's 1 MiB default) arrives intact with the
//           default configuration, so "limit never applied" and "limit = 100_000" both fail (protocol doc section 1: >= 64 MiB)
//   S22     url(base:) scheme: https -> wss, http -> ws
//   S24     start is percent-encoded (+ as %2B, : as %3A)
//   S23/S18 `playing` (or `segment`) then an abnormal close (1006) is a finished feed, never a retry
//   S12     an empty cookie sends no Cookie header (and a real one sends se_session=<value>, no Origin)
//   M20     queued with boolean busy/limit is rejected (a Bool is not an Int)
import CryptoKit
import Foundation
import Testing

@testable import SentinelCore

final class StubProcess: @unchecked Sendable {
    let process = Process()
    private(set) var port = 0
    private let lock = NSLock()
    private var buffer = Data()
    private let ready = DispatchSemaphore(value: 0)
    private var signalled = false
    private let exited = DispatchSemaphore(value: 0)
    let captureFile: String

    static var script: String {
        FixtureProcess.repoRoot.appendingPathComponent("tools/mac_playback_ws_stub.py").path
    }

    init(mode: String, extra: [String] = []) throws {
        captureFile = NSTemporaryDirectory() + "se-stub-\(UUID().uuidString).jsonl"
        process.executableURL = URL(fileURLWithPath: FixtureProcess.pythonPath)
        process.arguments = [Self.script, "--mode", mode, "--capture-file", captureFile] + extra
        process.currentDirectoryURL = FixtureProcess.repoRoot
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self else { h.readabilityHandler = nil; return }
            if d.isEmpty { h.readabilityHandler = nil; self.ready.signal(); return }
            self.consume(d)
        }
        process.terminationHandler = { [exited] _ in exited.signal() }
        try process.run()
        if ready.wait(timeout: .now() + 30) == .timedOut || port == 0 {
            stop()
            throw FixtureError(description: "ws stub (\(mode)) did not print READY <port>")
        }
    }

    private func consume(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...nl)
            if line.hasPrefix("READY "), let p = Int(line.dropFirst(6)), !signalled {
                port = p; signalled = true; ready.signal()
            }
        }
    }

    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    /// Raw upgrade requests the stub recorded, one string per connection.
    var requests: [String] {
        guard let s = try? String(contentsOfFile: captureFile, encoding: .utf8) else { return [] }
        return s.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["request"] as? String
        }
    }

    func stop() {
        defer { try? FileManager.default.removeItem(atPath: captureFile) }
        guard process.processIdentifier != 0, process.isRunning else { return }
        process.terminate()
        if exited.wait(timeout: .now() + 5) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 5)
        }
    }

    deinit { if process.isRunning { process.terminate() } }
}

private let start = "2026-01-01T00:00:00Z"

@Suite("Playback socket: mutation gaps", .serialized)
struct PlaybackSocketGapTests {
    // MARK: S8 / S9

    @Test("a 2 MiB frame arrives intact with the default configuration (limit applied, and not 100_000)")
    func bigFrameDefault() async throws {
        let stub = try StubProcess(mode: "big", extra: ["--size", "\(2 * 1024 * 1024)"])
        defer { stub.stop() }
        let ev = try await collect(PlaybackSocket(baseURL: stub.baseURL, sessionCookie: nil, configuration: .default)
            .open(channel: "ch1", start: start, speed: "1"))
        let f = try #require(ev.frames.first)
        #expect(f.isKeyframe)
        #expect(f.accessUnit.count == 2 * 1024 * 1024)
        #expect(f.accessUnit.prefix(4) == Data([0, 0, 0, 1]))
        let expected = Data([0, 0, 0, 1]) + Data((0..<(2 * 1024 * 1024 - 4)).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) })
        #expect(SHA256.hash(data: f.accessUnit).elementsEqual(SHA256.hash(data: expected)))
        #expect(ev.finish?.0 == .feedEnded)
    }

    @Test("the configured maximumMessageSize is what is applied (a 2 MiB frame fits a 4 MiB limit)")
    func bigFrameConfigured() async throws {
        let stub = try StubProcess(mode: "big")
        defer { stub.stop() }
        let cfg = PlaybackSocketConfiguration(retryInterval: .milliseconds(10), maxRetries: 3, maximumMessageSize: 4 * 1024 * 1024)
        let ev = try await collect(PlaybackSocket(baseURL: stub.baseURL, sessionCookie: nil, configuration: cfg)
            .open(channel: "ch1", start: start, speed: "1"))
        #expect(ev.frames.first?.accessUnit.count == 2 * 1024 * 1024)
    }

    // MARK: S22 / S24

    @Test("url(base:): https -> wss, http -> ws, path /api/playback/ws, host and port kept")
    func urlScheme() throws {
        let s = try #require(PlaybackSocket.url(base: URL(string: "https://h:1")!, channel: "ch1", start: start, speed: "1"))
        #expect(s.scheme == "wss")
        #expect(s.host == "h")
        #expect(s.port == 1)
        #expect(s.path == "/api/playback/ws")
        let p = try #require(PlaybackSocket.url(base: URL(string: "http://h:1")!, channel: "ch1", start: start, speed: "1"))
        #expect(p.scheme == "ws")
        #expect(p.port == 1)
    }

    @Test("url(base:): start 2026-01-01T00:00:00+05:30 is percent-encoded with %2B and %3A")
    func urlEscaping() throws {
        let u = try #require(PlaybackSocket.url(base: URL(string: "http://h:1")!, channel: "ch1",
                                                start: "2026-01-01T00:00:00+05:30", speed: "0.5"))
        let q = try #require(u.query(percentEncoded: true))
        #expect(q.contains("start=2026-01-01T00%3A00%3A00%2B05%3A30"))
        #expect(!q.contains("+"))
        #expect(q.contains("channel=ch1"))
        #expect(q.contains("speed=0.5"))
    }

    // MARK: S23 / S18

    @Test("playing then an abnormal close (1006) is a finished feed with no retry")
    func abortAfterPlaying() async throws {
        let stub = try StubProcess(mode: "abort-playing")
        defer { stub.stop() }
        let ev = try await collect(PlaybackSocket(baseURL: stub.baseURL, sessionCookie: nil, configuration: fast)
            .open(channel: "ch1", start: start, speed: "1"))
        #expect(ev.types == ["playing"])
        #expect(ev.attempts == [1])
        #expect(ev.finish?.0 == .feedEnded)
        #expect(stub.requests.count == 1)
    }

    @Test("segment then an abnormal close (1006) is a finished feed with no retry")
    func abortAfterSegment() async throws {
        let stub = try StubProcess(mode: "abort-segment")
        defer { stub.stop() }
        let ev = try await collect(PlaybackSocket(baseURL: stub.baseURL, sessionCookie: nil, configuration: fast)
            .open(channel: "ch1", start: start, speed: "1"))
        #expect(ev.types == ["segment"])
        #expect(ev.attempts == [1])
        #expect(ev.finish?.0 == .feedEnded)
        #expect(stub.requests.count == 1)
    }

    // MARK: S12

    @Test("an empty session cookie sends no Cookie header; a real one sends se_session=<value>; never an Origin")
    func cookieHeader() async throws {
        let empty = try StubProcess(mode: "capture")
        defer { empty.stop() }
        _ = try await collect(PlaybackSocket(baseURL: empty.baseURL, sessionCookie: "", configuration: fast)
            .open(channel: "ch1", start: start, speed: "1"))
        let r0 = try #require(empty.requests.first).lowercased()
        #expect(r0.hasPrefix("get /api/playback/ws?"))   // the capture works: this is the upgrade request
        #expect(r0.contains("upgrade: websocket"))
        #expect(!r0.contains("\r\ncookie:"))
        #expect(!r0.contains("\r\norigin:"))

        let real = try StubProcess(mode: "capture")
        defer { real.stop() }
        _ = try await collect(PlaybackSocket(baseURL: real.baseURL, sessionCookie: "tok123", configuration: fast)
            .open(channel: "ch1", start: start, speed: "1"))
        let r1 = try #require(real.requests.first).lowercased()
        #expect(r1.contains("\r\ncookie: se_session=tok123"))
        #expect(!r1.contains("\r\norigin:"))
    }

    // MARK: M20

    @Test("queued with boolean busy or limit is not a note (a Bool is not an Int)")
    func queuedBools() {
        #expect(PlaybackNote.parse("{\"type\":\"queued\",\"busy\":true,\"limit\":2}") == nil)
        #expect(PlaybackNote.parse("{\"type\":\"queued\",\"busy\":1,\"limit\":false}") == nil)
        #expect(PlaybackNote.parse("{\"type\":\"queued\",\"busy\":false,\"limit\":true}") == nil)
        // control: real ints still parse
        if case .queued(let b, let l)? = PlaybackNote.parse("{\"type\":\"queued\",\"busy\":4,\"limit\":4}") {
            #expect(b == 4 && l == 4)
        } else {
            Issue.record("queued with integers should parse")
        }
    }
}
