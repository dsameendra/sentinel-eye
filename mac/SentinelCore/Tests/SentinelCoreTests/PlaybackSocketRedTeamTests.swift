// U-03 red-team findings AC-430..AC-434 (orchestrator decisions on the red-team report). These tests are written to FAIL
// against the implementation that existed when they were written; each names the reason.
//   AC-430  JSON numbers vs booleans: bound_s may be null; 0/1/1.0 are numbers; only true/false are booleans
//   AC-431  backpressure: at most 8 unconsumed messages buffered; no receive() until the consumer takes one
//   AC-432  redirects are never followed (the cookie must not travel to another origin)
//   AC-434  handshake gives up in about 10 s; liveness: ping every 10 s, no pong within 20 s -> .failed
// (AC-433, the fixture data-dir marker, is tools/test_mac_playback_fixture_guard.py.)
import Foundation
import Testing

@testable import SentinelCore

final class HostileProcess: @unchecked Sendable {
    let process = Process()
    private(set) var port = 0
    private let lock = NSLock()
    private var buffer = Data()
    private let ready = DispatchSemaphore(value: 0)
    private var signalled = false
    private let exited = DispatchSemaphore(value: 0)
    let captureFile = NSTemporaryDirectory() + "se-hostile-\(UUID().uuidString).jsonl"

    init(mode: String, extra: [String] = []) throws {
        process.executableURL = URL(fileURLWithPath: FixtureProcess.pythonPath)
        process.arguments = [FixtureProcess.repoRoot.appendingPathComponent("tools/mac_playback_ws_hostile.py").path,
                             "--mode", mode, "--capture-file", captureFile] + extra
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
            throw FixtureError(description: "hostile server (\(mode)) did not print READY <port>")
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
    var blocked: Bool { FileManager.default.fileExists(atPath: captureFile + ".blocked") }

    func stop() {
        defer {
            try? FileManager.default.removeItem(atPath: captureFile)
            try? FileManager.default.removeItem(atPath: captureFile + ".blocked")
        }
        guard process.processIdentifier != 0, process.isRunning else { return }
        process.terminate()
        if exited.wait(timeout: .now() + 5) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 5)
        }
    }

    deinit { if process.isRunning { process.terminate() } }
}

/// Resident set size of this process in MiB, from `ps` (no mach headers needed).
func residentMiB() -> Double {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-o", "rss=", "-p", "\(getpid())"]
    let pipe = Pipe()
    p.standardOutput = pipe
    try? p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (Double(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) / 1024
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v: (PlaybackCloseDisposition, Int?)?
    func set(_ x: (PlaybackCloseDisposition, Int?)) { lock.lock(); v = x; lock.unlock() }
    var value: (PlaybackCloseDisposition, Int?)? { lock.lock(); defer { lock.unlock() }; return v }
}

private let t0 = "2026-01-01T00:00:00Z"

@Suite("Playback socket: red-team findings", .serialized)
struct PlaybackSocketRedTeamTests {
    // MARK: AC-430

    @Test("AC-430: playing with bound_s null parses (boundS is optional)")
    func nullBound() throws {
        let t = #"{"type":"playing","codec":"hevc","time_source":"anchor","approx":true,"display_from":1792000000.25,"first_utc":1791999970.5,"bound_s":null,"scale":"1"}"#
        let n = try #require(PlaybackNote.parse(t), "bound_s null must not make the note unparseable")
        guard case .playing(let s) = n else { Issue.record("expected .playing"); return }
        #expect(s.displayFrom == 1792000000.25)
        #expect(s.scale == "1")
    }

    @Test("AC-430: whole JSON numbers (1, 1.0, 0) are numbers, not booleans")
    func wholeNumbers() throws {
        let seg = #"{"type":"segment","codec":"h264","time_source":"calibration","approx":false,"display_from":1,"first_utc":2.0,"bound_s":1.0}"#
        let n = try #require(PlaybackNote.parse(seg), "display_from 1 / bound_s 1.0 are numbers")
        guard case .segment(let s) = n else { Issue.record("expected .segment"); return }
        #expect(s.displayFrom == 1)
        #expect(s.firstUTC == 2)
        let zero = try #require(PlaybackNote.parse(#"{"type":"segment","codec":"h264","time_source":"calibration","approx":false,"display_from":0,"first_utc":0,"bound_s":0}"#))
        guard case .segment(let z) = zero else { Issue.record("expected .segment"); return }
        #expect(z.displayFrom == 0)
        guard case .queued(let b, let l)? = PlaybackNote.parse(#"{"type":"queued","busy":1,"limit":1}"#) else {
            Issue.record("queued busy 1 limit 1 must parse"); return
        }
        #expect(b == 1 && l == 1)
    }

    @Test("AC-430: only JSON true/false are booleans (M20 stays: true is not a number)")
    func boolsStayBools() {
        #expect(PlaybackNote.parse(#"{"type":"queued","busy":true,"limit":2}"#) == nil)
        #expect(PlaybackNote.parse(#"{"type":"segment","codec":"h264","time_source":"anchor","approx":false,"display_from":true,"first_utc":1,"bound_s":1}"#) == nil)
        if case .feed(_, let hold, _)? = PlaybackNote.parse(#"{"type":"feed","scale":"1","hold":true}"#) { #expect(hold) } else { Issue.record("feed hold true must parse") }
    }

    // MARK: AC-431

    @Test("AC-431: a consumer that stops reading makes the server's sends block and memory stays bounded")
    func backpressure() async throws {
        let srv = try HostileProcess(mode: "flood")
        defer { srv.stop() }
        let before = residentMiB()
        var it = PlaybackSocket(baseURL: srv.baseURL, sessionCookie: nil, configuration: .default)
            .open(channel: "ch1", start: t0, speed: "1").makeAsyncIterator()
        var times: [Double] = []
        func take(_ e: PlaybackEvent?) { if case .frame(let f)? = e { times.append(f.time) } }
        take(await it.next())   // the consumer takes one message, then sleeps
        try await Task.sleep(for: .seconds(8))
        let growth = residentMiB() - before
        #expect(growth < 150, "RSS grew \(Int(growth)) MiB while the consumer slept: frames are buffered without bound")
        #expect(srv.blocked, "the server never saw a send block: the client kept reading while nobody consumed")
        // The consumer wakes: the client must resume and hand over the frames in order, none lost.
        let deadline = ContinuousClock.now + .seconds(20)
        while times.count < 30, ContinuousClock.now < deadline {
            guard let e = await it.next() else { break }
            take(e)
        }
        #expect(times.count >= 30, "only \(times.count) frames after the consumer resumed: the client never resumed reading")
        for (a, b) in zip(times, times.dropFirst()) {
            #expect(abs((b - a) - 1.0 / 15) < 1e-6, "frames out of order or lost: \(a) then \(b)")
        }
    }

    // MARK: AC-432

    @Test("AC-432: a 302 is not followed; the target never gets a request and the session ends cannotOpen")
    func redirectNotFollowed() async throws {
        let target = try StubProcess(mode: "capture")
        defer { target.stop() }
        let redirector = try HostileProcess(mode: "redirect", extra: ["--target-port", "\(target.port)"])
        defer { redirector.stop() }
        let cfg = PlaybackSocketConfiguration(retryInterval: .milliseconds(10), maxRetries: 2, maximumMessageSize: 64 * 1024 * 1024)
        let ev = try await collect(PlaybackSocket(baseURL: redirector.baseURL, sessionCookie: "secret-token", configuration: cfg)
            .open(channel: "ch1", start: t0, speed: "1"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(target.requests.isEmpty, "the redirect target received \(target.requests.count) request(s)")
        #expect(!target.requests.contains { $0.lowercased().contains("cookie:") })
        #expect(ev.finish?.0 == .cannotOpen)
        #expect(ev.frames.isEmpty)
    }

    // MARK: AC-434

    @Test("AC-434: a listener that accepts and never answers is given up on within about 10 s per attempt")
    func handshakeTimeout() async throws {
        let srv = try HostileProcess(mode: "silent")
        defer { srv.stop() }
        let cfg = PlaybackSocketConfiguration(retryInterval: .milliseconds(10), maxRetries: 0, maximumMessageSize: 64 * 1024 * 1024)
        let started = ContinuousClock.now
        let ev = try await collect(PlaybackSocket(baseURL: srv.baseURL, sessionCookie: nil, configuration: cfg)
            .open(channel: "ch1", start: t0, speed: "1"), seconds: 40)
        let elapsed = ContinuousClock.now - started
        #expect(ev.attempts == [1])
        #expect(ev.finish?.0 == .cannotOpen)
        #expect(elapsed >= .seconds(9), "gave up after \(elapsed): earlier than the 10 s handshake timeout")
        #expect(elapsed <= .seconds(13), "took \(elapsed): no 10 s handshake timeout")
    }

    @Test("AC-434: a server that upgrades and then ignores pings fails the session within about 32 s")
    func livenessFailure() async throws {
        let srv = try HostileProcess(mode: "mute")
        defer { srv.stop() }
        let started = ContinuousClock.now
        let ev = try await collect(PlaybackSocket(baseURL: srv.baseURL, sessionCookie: nil, configuration: .default)
            .open(channel: "ch1", start: t0, speed: "1"), seconds: 60)
        let elapsed = ContinuousClock.now - started
        #expect(ev.types == ["playing"])
        #expect(ev.finish?.0 == .failed)
        #expect(elapsed >= .seconds(20))
        #expect(elapsed <= .seconds(36), "took \(elapsed): no ping/pong liveness check")
    }

    @Test("AC-434: a held feed that answers pings stays open for at least 40 s")
    func livenessHealthy() async throws {
        let srv = try HostileProcess(mode: "pong")
        defer { srv.stop() }
        let finished = Flag()
        let stream = PlaybackSocket(baseURL: srv.baseURL, sessionCookie: nil, configuration: .default)
            .open(channel: "ch1", start: t0, speed: "1")
        let task = Task {
            for await e in stream { if case .finished(let d, let c) = e { finished.set((d, c)) } }
        }
        try await Task.sleep(for: .seconds(41))
        #expect(finished.value == nil, "the session ended at \(String(describing: finished.value)) although the server answers pings")
        task.cancel()
    }
}
