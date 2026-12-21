// U-03 / AC-401 / W-001, W-008, F-088, D-03: the native playback socket against the REAL /api/playback/ws handler,
// started by tools/mac_playback_fixture.py as a child process (contract in tools/test_mac_playback_fixture.py).
// The transport here is a plain URLSession (test only); U-92 replaces it, and the secret / hello cases below are
// pending until then and re-run in U-40.
//
// Environment: SENTINEL_PYTHON (default <repo>/.venv/bin/python3, else /usr/bin/python3) and
// SENTINEL_PLAYBACK_FIXTURE (default <repo>/tools/mac_playback_fixture.py, found relative to this file).
//
// Interface assumed (SentinelCore, Playback/PlaybackSocket.swift):
//   public struct PlaybackSocketConfiguration: Sendable {
//       var retryInterval: Duration; var maxRetries: Int; var maximumMessageSize: Int
//       init(retryInterval: Duration, maxRetries: Int, maximumMessageSize: Int)
//       static let `default`   // 2 s, 30, 64 MiB }
//   public struct PlaybackSocket: Sendable {
//       init(baseURL: URL /* http://127.0.0.1:<port> */, sessionCookie: String? /* se_session value */,
//            configuration: PlaybackSocketConfiguration = .default)
//       func open(channel: String, start: String /* ISO 8601 */, speed: String) -> AsyncStream<PlaybackEvent> }
//   public enum PlaybackEvent: Equatable, Sendable {
//       case attempt(Int)                  // 1-based, emitted before each connection attempt
//       case note(PlaybackNote)            // JSON text
//       case frame(PlaybackFrame)          // binary
//       case finished(PlaybackCloseDisposition, closeCode: Int?) }   // last event; the stream then ends
// Retry rule (W-008): no close code and no segment yet => retry after retryInterval, at most maxRetries retries, so
// 1 + 30 = 31 attempts, then .finished(.cannotOpen, closeCode: nil). The socket sends `Cookie: se_session=<value>` on the
// upgrade and no Origin.
import CryptoKit
import Foundation
import Testing

@testable import SentinelCore

// MARK: - the fixture as a child process

struct FixtureError: Error, CustomStringConvertible { let description: String }

final class FixtureProcess: @unchecked Sendable {
    let process = Process()
    private(set) var port = 0
    private(set) var lines: [String] = []
    private let lock = NSLock()
    private var buffer = Data()
    private let ready = DispatchSemaphore(value: 0)
    private var signalled = false
    private let exited = DispatchSemaphore(value: 0)

    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    static var fixturePath: String {
        ProcessInfo.processInfo.environment["SENTINEL_PLAYBACK_FIXTURE"]
            ?? repoRoot.appendingPathComponent("tools/mac_playback_fixture.py").path
    }

    static var pythonPath: String {
        if let p = ProcessInfo.processInfo.environment["SENTINEL_PYTHON"] { return p }
        let venv = repoRoot.appendingPathComponent(".venv/bin/python3").path
        return FileManager.default.isExecutableFile(atPath: venv) ? venv : "/usr/bin/python3"
    }

    init(mode: String, extra: [String] = [], timeout: TimeInterval = 60) throws {
        guard FileManager.default.fileExists(atPath: Self.fixturePath) else {
            throw FixtureError(description: "No such file: \(Self.fixturePath)")
        }
        process.executableURL = URL(fileURLWithPath: Self.pythonPath)
        process.arguments = [Self.fixturePath, "--mode", mode] + extra
        process.currentDirectoryURL = Self.repoRoot
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self else { h.readabilityHandler = nil; return }
            if d.isEmpty { h.readabilityHandler = nil; self.ready.signal(); return }
            self.consume(d)
        }
        // Logged change: exit is observed through terminationHandler (set before run) so stop() never
        // blocks in waitUntilExit, which could miss the child's exit and spin its run loop forever.
        process.terminationHandler = { [exited] _ in exited.signal() }
        try process.run()
        if ready.wait(timeout: .now() + timeout) == .timedOut || port == 0 {
            stop()
            throw FixtureError(description: "fixture (\(mode)) did not print READY <port>; stdout: \(lines)")
        }
    }

    private func consume(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...nl)
            lines.append(line)
            if line.hasPrefix("READY "), let p = Int(line.dropFirst(6)), !signalled {
                port = p
                signalled = true
                ready.signal()
            }
        }
    }

    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    /// `KEYFRAME ch2 <size> <sha256>` printed before READY.
    var keyframe: (size: Int, sha256: String)? {
        lock.lock(); defer { lock.unlock() }
        for l in lines where l.hasPrefix("KEYFRAME ch2 ") {
            let f = l.split(separator: " ")
            if f.count == 4, let n = Int(f[2]) { return (n, String(f[3])) }
        }
        return nil
    }

    /// Bounded: SIGTERM, then SIGKILL after 5 s, then give up after 5 s more. Never blocks forever.
    func stop() {
        guard process.processIdentifier != 0, process.isRunning else { return }
        process.terminate()
        if exited.wait(timeout: .now() + 5) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 5)
        }
    }

    deinit { if process.isRunning { process.terminate() } }
}

// MARK: - helpers

func isoString(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: date)
}

/// Drains a stream, failing (not hanging) if it does not finish within `seconds`.
func collect(_ stream: AsyncStream<PlaybackEvent>, seconds: Double = 40) async throws -> [PlaybackEvent] {
    try await withThrowingTaskGroup(of: [PlaybackEvent].self) { group in
        group.addTask {
            var out: [PlaybackEvent] = []
            for await e in stream { out.append(e) }
            return out
        }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw FixtureError(description: "playback stream did not finish within \(seconds) s")
        }
        let first = try await group.next()!
        group.cancelAll()
        return first
    }
}

extension Array where Element == PlaybackEvent {
    var frames: [PlaybackFrame] { compactMap { if case .frame(let f) = $0 { f } else { nil } } }
    var notes: [PlaybackNote] { compactMap { if case .note(let n) = $0 { n } else { nil } } }
    var attempts: [Int] { compactMap { if case .attempt(let n) = $0 { n } else { nil } } }
    var finish: (PlaybackCloseDisposition, Int?)? {
        for e in reversed() { if case .finished(let d, let c) = e { return (d, c) } }
        return nil
    }
    var types: [String] {
        notes.map {
            switch $0 {
            case .playing: "playing"
            case .segment: "segment"
            case .feed: "feed"
            case .queued: "queued"
            case .error: "error"
            }
        }
    }
}

/// Fast retries for the tests: the real default is 2 s x 30.
let fast = PlaybackSocketConfiguration(retryInterval: .milliseconds(10), maxRetries: 30, maximumMessageSize: 64 * 1024 * 1024)

func cookies(_ path: String) throws -> (viewer: String, operator: String) {
    let o = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: String])
    return (try #require(o["viewer"]), try #require(o["operator"]))
}

// MARK: - tests

@Suite("Playback socket against the real handler", .serialized)
struct PlaybackSocketTests {
    let old = isoString(Date().addingTimeInterval(-3600))
    var recent: String { isoString(Date().addingTimeInterval(-15)) }

    @Test("defaults: 2 s retry interval, 30 retries, maximumMessageSize >= 64 MiB")
    func defaults() {
        let c = PlaybackSocketConfiguration.default
        #expect(c.retryInterval == .seconds(2))
        #expect(c.maxRetries == 30)
        #expect(c.maximumMessageSize >= 64 * 1024 * 1024)
    }

    @Test("normal end: playing, frames, then close 1000 treated as the feed ending")
    func normalEnd() async throws {
        let fx = try FixtureProcess(mode: "no-accounts")
        defer { fx.stop() }
        let ev = try await collect(PlaybackSocket(baseURL: fx.baseURL, sessionCookie: nil, configuration: fast)
            .open(channel: "ch1", start: old, speed: "1"))
        #expect(ev.attempts == [1])
        #expect(ev.types.first == "playing")
        #expect(ev.frames.count >= 3)
        #expect(ev.frames.first?.isKeyframe == true)
        let f = try #require(ev.finish)
        #expect(f.0 == .feedEnded)
        #expect(f.1 == 1000)
    }

    @Test("a 250 KB keyframe arrives intact (size and SHA-256 as the fixture advertises)")
    func bigKeyframe() async throws {
        let fx = try FixtureProcess(mode: "no-accounts")
        defer { fx.stop() }
        let expected = try #require(fx.keyframe)
        #expect(expected.size >= 250_000)
        let ev = try await collect(PlaybackSocket(baseURL: fx.baseURL, sessionCookie: nil, configuration: fast)
            .open(channel: "ch2", start: old, speed: "1"))
        let first = try #require(ev.frames.first)
        #expect(first.isKeyframe)
        #expect(first.accessUnit.count == expected.size)
        let digest = SHA256.hash(data: first.accessUnit).map { String(format: "%02x", $0) }.joined()
        #expect(digest == expected.sha256)
    }

    @Test("bad start and bad speed close with 1008 and are not retried")
    func invalidRequest() async throws {
        let fx = try FixtureProcess(mode: "no-accounts")
        defer { fx.stop() }
        let s = PlaybackSocket(baseURL: fx.baseURL, sessionCookie: nil, configuration: fast)
        let badStart = try await collect(s.open(channel: "ch1", start: "not-a-time", speed: "1"))
        #expect(badStart.finish?.0 == .invalidRequest)
        #expect(badStart.finish?.1 == 1008)
        #expect(badStart.attempts == [1])
        #expect(badStart.frames.isEmpty)
        let badSpeed = try await collect(s.open(channel: "ch1", start: old, speed: "3"))
        #expect(badSpeed.finish?.0 == .invalidRequest)
        #expect(badSpeed.finish?.1 == 1008)
        #expect(badSpeed.attempts == [1])
    }

    @Test("accounts: anonymous gets 4401; a viewer asking for old footage gets 4403; the cookie is sent on the upgrade")
    func accountsRoles() async throws {
        let path = NSTemporaryDirectory() + "se-cookies-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let fx = try FixtureProcess(mode: "accounts", extra: ["--cookies-out", path])
        defer { fx.stop() }
        let ck = try cookies(path)

        let anon = try await collect(PlaybackSocket(baseURL: fx.baseURL, sessionCookie: nil, configuration: fast)
            .open(channel: "ch1", start: old, speed: "1"))
        #expect(anon.finish?.0 == .notSignedIn)
        #expect(anon.finish?.1 == 4401)
        #expect(anon.attempts == [1])
        #expect(anon.frames.isEmpty)

        let viewer = PlaybackSocket(baseURL: fx.baseURL, sessionCookie: ck.viewer, configuration: fast)
        let tooLow = try await collect(viewer.open(channel: "ch1", start: old, speed: "1"))
        #expect(tooLow.finish?.0 == .forbidden)
        #expect(tooLow.finish?.1 == 4403)
        #expect(tooLow.frames.isEmpty)

        // The same viewer cookie inside the replay window is admitted: proof that the cookie reached the server.
        let replay = try await collect(viewer.open(channel: "ch1", start: recent, speed: "1"))
        #expect(replay.types.first == "playing")
        #expect(!replay.frames.isEmpty)
        #expect(replay.finish?.0 == .feedEnded)

        let operatorSocket = PlaybackSocket(baseURL: fx.baseURL, sessionCookie: ck.operator, configuration: fast)
        let ok = try await collect(operatorSocket.open(channel: "ch1", start: old, speed: "1"))
        #expect(ok.types.first == "playing")
        #expect(ok.finish?.1 == 1000)
    }

    @Test("recorder blocked: an error note with a message, no frames, no retry")
    func recorderBlocked() async throws {
        let fx = try FixtureProcess(mode: "blocked")
        defer { fx.stop() }
        let ev = try await collect(PlaybackSocket(baseURL: fx.baseURL, sessionCookie: nil, configuration: fast)
            .open(channel: "ch1", start: old, speed: "1"))
        guard case .error(let message)? = ev.notes.first else { Issue.record("expected an error note first, got \(ev.notes)"); return }
        #expect(!message.isEmpty)
        #expect(ev.frames.isEmpty)
        #expect(ev.attempts == [1])
        #expect(ev.finish != nil)
        #expect(ev.finish?.0 != .retry)
        #expect(ev.finish?.0 != .cannotOpen)
    }

    @Test("handshake refused (uncalibrated): retried 30 times at the configured interval, then cannot open")
    func refusedHandshakeRetries() async throws {
        let fx = try FixtureProcess(mode: "uncalibrated")
        defer { fx.stop() }
        let started = ContinuousClock.now
        let ev = try await collect(PlaybackSocket(baseURL: fx.baseURL, sessionCookie: nil, configuration: fast)
            .open(channel: "ch1", start: old, speed: "1"))
        let elapsed = ContinuousClock.now - started
        #expect(ev.attempts == Array(1...31))   // 1 initial attempt + 30 retries, as wcplayer.js (_notReady <= 30)
        #expect(ev.finish?.0 == .cannotOpen)
        #expect(ev.finish?.1 == nil)
        #expect(ev.frames.isEmpty)
        #expect(ev.notes.isEmpty)
        #expect(elapsed >= .milliseconds(300))   // 30 waits of 10 ms: the interval is honoured, not skipped
    }

    @Test("an unknown channel is refused the same way, and maxRetries is configurable")
    func unknownChannel() async throws {
        let fx = try FixtureProcess(mode: "no-accounts")
        defer { fx.stop() }
        let cfg = PlaybackSocketConfiguration(retryInterval: .milliseconds(10), maxRetries: 3, maximumMessageSize: 64 * 1024 * 1024)
        let ev = try await collect(PlaybackSocket(baseURL: fx.baseURL, sessionCookie: nil, configuration: cfg)
            .open(channel: "ch99", start: old, speed: "1"))
        #expect(ev.attempts == [1, 2, 3, 4])
        #expect(ev.finish?.0 == .cannotOpen)
    }

    @Test("closing a stream early tears the socket down (the fixture sees the next session open fine)")
    func cancelEarly() async throws {
        let fx = try FixtureProcess(mode: "no-accounts")
        defer { fx.stop() }
        let s = PlaybackSocket(baseURL: fx.baseURL, sessionCookie: nil, configuration: fast)
        for await e in s.open(channel: "ch1", start: old, speed: "1") {
            if case .frame = e { break }   // abandon the stream after the first frame
        }
        let again = try await collect(s.open(channel: "ch1", start: old, speed: "1"))
        #expect(again.frames.count >= 3)
    }

    // MARK: pending until U-92 (transport) and U-91 (hello); re-run in U-40

    @Test("secret on: an upgrade without the app-secret header is closed 4401", .disabled("pending U-92; re-run in U-40"))
    func secretRequired() async throws {}

    @Test("a hello (p=ws) precedes each upgrade on the same connection", .disabled("pending U-92/U-91; re-run in U-40"))
    func helloBeforeUpgrade() async throws {}

    @Test("the upgrade carries the secret header and the cookie, and no Origin", .disabled("pending U-92; re-run in U-40"))
    func upgradeHeaders() async throws {}
}
