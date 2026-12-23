// U-40 / AC-401 (full, with secret), AC-402, AC-431, AC-434, W-001..W-004, W-008: the playback socket over
// VerifiedConnection (U-92), against the real handler (tools/mac_playback_fixture.py) and, for what it cannot script,
// tools/mac_playback_verified_stub.py. Replaces the three `.disabled` cases of the frozen PlaybackSocketTests.
//
// Interface required (SentinelCore, Playback/):
//   extension PlaybackSocket {
//       init(connection: VerifiedConnection, sessionCookie: String?, configuration: PlaybackSocketConfiguration = .default)
//       func connect(channel: String, start: String, speed: String) -> PlaybackConnection }
//   open(channel:start:speed:) keeps working, with the same events, for a socket built either way.
//   public struct PlaybackConnection: Sendable {
//       let events: AsyncStream<PlaybackEvent>
//       let send: @Sendable (PlaybackCommand) -> Void     // non-blocking, order kept
//       let close: @Sendable () -> Void
//       init(events:send:close:) }
//   public typealias PlaybackConnector = @Sendable (_ channel: String, _ start: String, _ speed: String) -> PlaybackConnection
import CryptoKit
import Foundation
import Testing

@testable import SentinelCore

private let t0 = "2026-01-01T00:00:00Z"

private func verified(_ port: Int, _ secret: AppSecret, cookie: String? = nil,
                      _ configuration: PlaybackSocketConfiguration = fast) -> PlaybackSocket {
    PlaybackSocket(connection: VerifiedConnection(port: UInt16(port), secret: secret), sessionCookie: cookie,
                   configuration: configuration)
}

private func retries(_ n: Int) -> PlaybackSocketConfiguration {
    PlaybackSocketConfiguration(retryInterval: .milliseconds(10), maxRetries: n, maximumMessageSize: 64 * 1024 * 1024)
}

private func eventually(_ seconds: Double = 5, _ condition: () -> Bool) async throws -> Bool {
    let end = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < end {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

/// A loopback port with no listener: bound to get a free number, then closed.
private func closedPort() throws -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let ok = withUnsafeMutablePointer(to: &address) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
        }
    }
    guard ok else { throw FixtureError(description: "could not reserve a port") }
    return Int(UInt16(bigEndian: address.sin_port))
}

/// Request head of an HTTP request the stub recorded, as (request line, lower-cased header names to values).
private func parse(_ head: String) -> (line: String, headers: [String: String]) {
    let lines = head.components(separatedBy: "\r\n")
    var h: [String: String] = [:]
    for l in lines.dropFirst() {
        if let i = l.firstIndex(of: ":") {
            h[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
    }
    return (lines.first ?? "", h)
}

@Suite("Seek socket over VerifiedConnection: real handler with the secret on", .serialized)
struct SeekVerifiedSocketTests {
    let old = isoString(Date().addingTimeInterval(-3600))
    var recent: String { isoString(Date().addingTimeInterval(-15)) }

    private func fixture(_ mode: String, _ extra: [String] = []) throws -> (FixtureProcess, AppSecret) {
        let secret = AppSecret.generate()
        return (try FixtureProcess(mode: mode, extra: ["--secret=\(secret.rawValue)"] + extra), secret)
    }

    @Test("normal end: playing, frames, close 1000; the 250 KB keyframe arrives intact")
    func normalEnd() async throws {
        let (fx, secret) = try fixture("no-accounts")
        defer { fx.stop() }
        let ev = try await collect(verified(fx.port, secret).open(channel: "ch2", start: old, speed: "1"))
        #expect(ev.attempts == [1])
        #expect(ev.types.first == "playing")
        #expect(ev.frames.count >= 3)
        #expect(ev.finish?.0 == .feedEnded)
        #expect(ev.finish?.1 == 1000)
        let expected = try #require(fx.keyframe)
        let first = try #require(ev.frames.first)
        #expect(first.accessUnit.count == expected.size)
        #expect(SHA256.hash(data: first.accessUnit).map { String(format: "%02x", $0) }.joined() == expected.sha256)
    }

    @Test("accounts: 4401 without a cookie, 4403 for a viewer on old footage, admitted with the right cookie")
    func accounts() async throws {
        let path = NSTemporaryDirectory() + "se-u40-cookies-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let (fx, secret) = try fixture("accounts", ["--cookies-out", path])
        defer { fx.stop() }
        let ck = try cookies(path)
        let anon = try await collect(verified(fx.port, secret).open(channel: "ch1", start: old, speed: "1"))
        #expect(anon.finish?.0 == .notSignedIn)
        #expect(anon.finish?.1 == 4401)
        #expect(anon.attempts == [1])
        #expect(anon.frames.isEmpty)
        let low = try await collect(verified(fx.port, secret, cookie: ck.viewer).open(channel: "ch1", start: old, speed: "1"))
        #expect(low.finish?.0 == .forbidden)
        #expect(low.finish?.1 == 4403)
        #expect(low.frames.isEmpty)
        let replay = try await collect(verified(fx.port, secret, cookie: ck.viewer).open(channel: "ch1", start: recent, speed: "1"))
        #expect(replay.types.first == "playing")
        #expect(replay.finish?.0 == .feedEnded)
        let ok = try await collect(verified(fx.port, secret, cookie: ck.operator).open(channel: "ch1", start: old, speed: "1"))
        #expect(!ok.frames.isEmpty)
        #expect(ok.finish?.1 == 1000)
    }

    @Test("1008 for a bad start and a bad speed, not retried")
    func invalid() async throws {
        let (fx, secret) = try fixture("no-accounts")
        defer { fx.stop() }
        for (start, speed) in [("not-a-time", "1"), (old, "3")] {
            let ev = try await collect(verified(fx.port, secret).open(channel: "ch1", start: start, speed: speed))
            #expect(ev.finish?.0 == .invalidRequest)
            #expect(ev.finish?.1 == 1008)
            #expect(ev.attempts == [1])
        }
    }

    @Test("recorder blocked: the error note, no frames, no retry")
    func blocked() async throws {
        let (fx, secret) = try fixture("blocked")
        defer { fx.stop() }
        let ev = try await collect(verified(fx.port, secret).open(channel: "ch1", start: old, speed: "1"))
        #expect(ev.types == ["error"])
        #expect(ev.frames.isEmpty)
        #expect(ev.attempts == [1])
        #expect(ev.finish != nil && ev.finish?.0 != .retry && ev.finish?.0 != .cannotOpen)
    }

    @Test("uncalibrated (HTTP 403 before accept): 31 attempts then cannot open")
    func refused() async throws {
        let (fx, secret) = try fixture("uncalibrated")
        defer { fx.stop() }
        let ev = try await collect(verified(fx.port, secret).open(channel: "ch1", start: old, speed: "1"))
        #expect(ev.attempts == Array(1...31))
        #expect(ev.finish?.0 == .cannotOpen)
        #expect(ev.finish?.1 == nil)
    }
}

@Suite("Seek socket over VerifiedConnection: wire behaviour", .serialized)
struct SeekVerifiedWireTests {
    let secret = AppSecret.generate()

    private func stub(_ mode: String, _ extra: [String] = []) throws -> SeekStubProcess {
        try SeekStubProcess(mode: mode, secret: secret.rawValue, extra: extra)
    }

    @Test("a p=ws hello precedes each upgrade on the same connection; secret and cookie only on the upgrade; no Origin")
    func helloThenUpgrade() async throws {
        let srv = try stub("ok")
        defer { srv.stop() }
        let socket = verified(srv.port, secret, cookie: "u40-cookie-value")
        for _ in 0..<2 {
            let ev = try await collect(socket.open(channel: "ch1", start: t0, speed: "4"))
            #expect(ev.frames.count == 3)
            #expect(ev.finish?.0 == .feedEnded)
        }
        let requests = srv.captured.filter { $0.kind == "request" }
        // A slow runner can time a hello out and retry, which leaves a connection that saw only that hello.
        // Such a connection must carry nothing secret; every session still needs its own hello-then-upgrade pair.
        let all = Set(requests.map(\.conn)).sorted()
        let conns = all.filter { c in requests.filter { $0.conn == c }.count > 1 }
        for c in all where !conns.contains(c) {
            let only = parse(requests.first { $0.conn == c }!.data)
            #expect(only.line.hasPrefix("GET /api/app/hello?n="))
            for credential in ["cookie", "x-sentinel-app", "authorization"] { #expect(only.headers[credential] == nil) }
        }
        #expect(conns.count == 2, "one new connection per session")
        var nonces: [String] = []
        for c in conns {
            let on = requests.filter { $0.conn == c }.map { parse($0.data) }
            try #require(on.count == 2, "connection \(c): expected hello then upgrade, got \(on.map(\.line))")
            #expect(on[0].line.hasPrefix("GET /api/app/hello?n=") && on[0].line.contains("&p=ws "))
            nonces.append(on[0].line)
            for credential in ["cookie", "x-sentinel-app", "authorization"] { #expect(on[0].headers[credential] == nil) }
            #expect(on[1].line.hasPrefix("GET /api/playback/ws?channel=ch1&start=2026-01-01T00%3A00%3A00Z&speed=4 "))
            #expect(on[1].headers["x-sentinel-app"] == secret.rawValue)
            #expect(on[1].headers["cookie"] == "se_session=u40-cookie-value")
            #expect(on[1].headers["origin"] == nil)
        }
        #expect(Set(nonces).count == 2, "a nonce was reused")
    }

    @Test("every retry of a refused upgrade does a fresh hello first")
    func retryHello() async throws {
        let srv = try stub("refuse")
        defer { srv.stop() }
        let ev = try await collect(verified(srv.port, secret, retries(2)).open(channel: "ch1", start: t0, speed: "1"))
        #expect(ev.attempts == [1, 2, 3])
        #expect(ev.finish?.0 == .cannotOpen)
        let requests = srv.captured.filter { $0.kind == "request" }
        let conns = Set(requests.map(\.conn))
        #expect(conns.count == 3)
        for c in conns {
            let lines = requests.filter { $0.conn == c }.map { parse($0.data).line }
            #expect(lines.count == 2 && lines.first?.hasPrefix("GET /api/app/hello?") == true)
        }
    }

    @Test("a squatter with a wrong proof never receives the cookie, the secret or any credential header")
    func squatter() async throws {
        let srv = try stub("squatter")
        defer { srv.stop() }
        let ev = try await collect(verified(srv.port, secret, cookie: "u40-cookie-value", retries(2))
            .open(channel: "ch1", start: t0, speed: "1"))
        #expect(ev.frames.isEmpty)
        #expect(ev.notes.isEmpty)
        #expect(ev.finish?.0 == .failed || ev.finish?.0 == .cannotOpen)
        let raw = srv.captured.filter { $0.kind == "raw" }.map(\.data).joined()
        #expect(raw.contains("/api/app/hello"), "nothing reached the squatter: the test would be vacuous")
        for secretBytes in ["u40-cookie-value", secret.rawValue, "x-sentinel-app:", "cookie:", "authorization:",
                            "/api/playback/ws"] {
            #expect(!raw.lowercased().contains(secretBytes.lowercased()), "squatter saw \(secretBytes)")
        }
    }

    @Test("client messages are masked and serialise exactly as PlaybackCommand; a refused speed comes back")
    func send() async throws {
        let srv = try stub("echo")
        defer { srv.stop() }
        let c = verified(srv.port, secret).connect(channel: "ch1", start: t0, speed: "1")
        defer { c.close() }
        var it = c.events.makeAsyncIterator()
        var types: [String] = []
        while let e = await it.next() {
            if case .note(let n) = e, case .playing = n { break }
            if case .finished = e { Issue.record("ended before playing"); return }
        }
        let commands: [PlaybackCommand] = [.hold, .speed("2"), .resume, .seek(t: "2026-01-01T00:00:05.000Z", scale: "4")]
        for command in commands { c.send(command) }
        while let e = await it.next() {
            if case .note(let n) = e, case .feed(let scale, let hold, let refused) = n {
                types.append("feed \(scale ?? "-") \(hold) \(refused ?? "-")")
                break
            }
            if case .finished = e { break }
        }
        #expect(types == ["feed 1 false 2"])
        #expect(try await eventually { srv.captured.filter { $0.kind == "text" }.count >= 4 })
        #expect(srv.captured.filter { $0.kind == "text" }.map(\.data) == commands.map(\.jsonString))
        #expect(!srv.captured.contains { $0.kind == "unmasked" }, "client frames must be masked (RFC 6455)")
    }

    @Test("close() closes the TCP connection, so the recorder session is released")
    func closeReleases() async throws {
        let srv = try stub("echo")
        defer { srv.stop() }
        let c = verified(srv.port, secret).connect(channel: "ch1", start: t0, speed: "1")
        var it = c.events.makeAsyncIterator()
        while let e = await it.next() { if case .note = e { break }; if case .finished = e { break } }
        #expect(!srv.captured.contains { $0.kind == "closed" })
        c.close()
        #expect(try await eventually { srv.captured.contains { $0.kind == "closed" } })
    }

    @Test("messages over 1 MiB arrive intact (maximumMessageSize is honoured)", arguments: [2 << 20, 20 << 20])
    func bigMessage(size: Int) async throws {
        let srv = try stub("big", ["--size", "\(size)"])
        defer { srv.stop() }
        let ev = try await collect(verified(srv.port, secret).open(channel: "ch1", start: t0, speed: "1"))
        #expect(ev.frames.map(\.accessUnit.count) == [size])
        #expect(ev.finish?.1 == 1000)
    }

    @Test("a message over the configured maximumMessageSize is not delivered")
    func overTheLimit() async throws {
        let srv = try stub("big", ["--size", "200000"])
        defer { srv.stop() }
        let small = PlaybackSocketConfiguration(retryInterval: .milliseconds(10), maxRetries: 0, maximumMessageSize: 65_536)
        let ev = try await collect(verified(srv.port, secret, small).open(channel: "ch1", start: t0, speed: "1"))
        #expect(ev.frames.isEmpty)
        #expect(ev.finish != nil)
    }

    @Test("an upgrade that is never answered is given up on after about 10 s (AC-434)")
    func handshakeTimeout() async throws {
        let srv = try stub("noupgrade")
        defer { srv.stop() }
        let started = ContinuousClock.now
        let ev = try await collect(verified(srv.port, secret, retries(0)).open(channel: "ch1", start: t0, speed: "1"))
        let elapsed = ContinuousClock.now - started
        #expect(ev.attempts == [1])
        #expect(ev.finish?.0 == .cannotOpen)
        #expect(elapsed >= .seconds(9), "gave up after \(elapsed)")
        #expect(elapsed <= .seconds(13), "took \(elapsed)")
    }

    @Test("nothing listening (the backend restarting) is retried like any failed handshake (W-008)")
    func nothingListening() async throws {
        let port = try closedPort()
        let ev = try await collect(verified(port, secret, retries(2)).open(channel: "ch1", start: t0, speed: "1"))
        #expect(ev.attempts == [1, 2, 3])
        #expect(ev.finish?.0 == .cannotOpen)
    }

    @Test("a fragmented message with a ping between its fragments is reassembled")
    func fragmented() async throws {
        let srv = try stub("fragmented")
        defer { srv.stop() }
        let ev = try await collect(verified(srv.port, secret).open(channel: "ch1", start: t0, speed: "1"))
        #expect(ev.frames.map(\.accessUnit.count) == [3000])
        #expect(ev.finish?.0 == .feedEnded)
    }

    @Test("a server ping is answered with a masked pong (uvicorn closes clients that do not)")
    func pong() async throws {
        let srv = try stub("ping")
        defer { srv.stop() }
        let ev = try await collect(verified(srv.port, secret).open(channel: "ch1", start: t0, speed: "1"))
        #expect(ev.types == ["playing", "queued"], "no pong reached the server")
        #expect(ev.finish?.1 == 1000)
    }

    @Test("a dropped connection after playing is a finished feed, not a retry")
    func abort() async throws {
        let srv = try stub("abort")
        defer { srv.stop() }
        let ev = try await collect(verified(srv.port, secret).open(channel: "ch1", start: t0, speed: "1"))
        #expect(ev.attempts == [1])
        #expect(ev.finish?.0 == .feedEnded)
    }
}

@Suite("Seek socket over VerifiedConnection: liveness and backpressure")
struct SeekVerifiedLivenessTests {
    let secret = AppSecret.generate()

    @Test("a server that ignores pings is given up on within about 32 s")
    func mute() async throws {
        let srv = try SeekStubProcess(mode: "mute", secret: secret.rawValue)
        defer { srv.stop() }
        let started = ContinuousClock.now
        let ev = try await collect(verified(srv.port, secret, .default).open(channel: "ch1", start: t0, speed: "1"), seconds: 60)
        let elapsed = ContinuousClock.now - started
        #expect(ev.types == ["playing"])
        #expect(ev.finish?.0 == .failed)
        #expect(elapsed >= .seconds(20))
        #expect(elapsed <= .seconds(36), "took \(elapsed)")
    }

    @Test("42 s without reading while the server is busy: sends block, memory bounded, still connected, nothing lost")
    func pauseWhileBusy() async throws {
        let srv = try SeekStubProcess(mode: "busy", secret: secret.rawValue)
        defer { srv.stop() }
        let before = residentMiB()
        let stream = verified(srv.port, secret, .default).open(channel: "ch1", start: t0, speed: "1")
        async let result = stallThenRead(stream, stall: .seconds(42), after: .seconds(14))
        try await Task.sleep(for: .seconds(30))
        #expect(srv.blocked, "the server's send never blocked: the client reads while nobody consumes (AC-431)")
        let growth = residentMiB() - before
        #expect(growth < 300, "RSS grew \(Int(growth)) MiB during the pause")   // other suites share this process
        let r = try await result
        #expect(r.finish == nil, "the pause dropped the connection: \(String(describing: r.finish))")
        #expect(r.times.count > 100, "only \(r.times.count) frames after resuming")
        #expect(firstBreak(r.times) == nil, "frames lost or reordered")
    }
}
