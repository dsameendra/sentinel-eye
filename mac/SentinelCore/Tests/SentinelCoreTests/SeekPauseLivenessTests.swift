// U-40 / AC-431, AC-434: the follow-up from U-03's review. A consumer that pauses for more than 30 s while the server
// is busy stops receive() (backpressure, AC-431), so the pong waits behind the unread frames. That must not be read as
// a dead connection. Uses the plain transport (existing API); SeekVerifiedSocketTests repeats it over the verified one.
import Foundation
import Testing

@testable import SentinelCore

/// tools/mac_playback_verified_stub.py as a child process.
final class SeekStubProcess: @unchecked Sendable {
    let process = Process()
    private(set) var port = 0
    private let lock = NSLock()
    private var buffer = Data()
    private let ready = DispatchSemaphore(value: 0)
    private var signalled = false
    private let exited = DispatchSemaphore(value: 0)
    let captureFile = NSTemporaryDirectory() + "se-u40-stub-\(UUID().uuidString).jsonl"

    init(mode: String, secret: String? = nil, extra: [String] = []) throws {
        process.executableURL = URL(fileURLWithPath: FixtureProcess.pythonPath)
        var args = [FixtureProcess.repoRoot.appendingPathComponent("tools/mac_playback_verified_stub.py").path,
                    "--mode", mode, "--capture-file", captureFile]
        if let secret { args.append("--secret=\(secret)") }
        process.arguments = args + extra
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
            throw FixtureError(description: "U-40 stub (\(mode)) did not print READY <port>")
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

    struct Entry { let conn: Int; let kind: String; let data: String }

    var captured: [Entry] {
        guard let s = try? String(contentsOfFile: captureFile, encoding: .utf8) else { return [] }
        return s.split(separator: "\n").compactMap {
            guard let o = try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any],
                  let c = o["conn"] as? Int, let k = o["kind"] as? String else { return nil }
            return Entry(conn: c, kind: k, data: o["data"] as? String ?? "")
        }
    }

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

/// Takes one event, sleeps `stall` while the server keeps sending, then reads for `after`. Reports what it saw.
func stallThenRead(_ stream: AsyncStream<PlaybackEvent>, stall: Duration, after: Duration)
    async throws -> (times: [Double], finish: (PlaybackCloseDisposition, Int?)?) {
    let box = Flag()
    let times = TimesBox()
    let reader = Task {
        var it = stream.makeAsyncIterator()
        func take(_ e: PlaybackEvent) {
            if case .frame(let f) = e { times.append(f.time) }
            if case .finished(let d, let c) = e { box.set((d, c)) }
        }
        // one frame first, so the session is established before the pause
        while times.count == 0, let e = await it.next() { take(e) }
        do { try await Task.sleep(for: stall) } catch { return }
        while !Task.isCancelled, let e = await it.next() { take(e) }
    }
    try await Task.sleep(for: stall + after)
    let result = (times.values, box.value)
    reader.cancel()
    return result
}

final class TimesBox: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [Double] = []
    func append(_ t: Double) { lock.lock(); v.append(t); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return v.count }
    var values: [Double] { lock.lock(); defer { lock.unlock() }; return v }
}

func firstBreak(_ times: [Double]) -> (Double, Double)? {
    zip(times, times.dropFirst()).first { abs(($1 - $0) - 1.0 / 15) > 1e-6 }
}

@Suite("Seek socket: a pause while the stream is busy")
struct SeekPauseLivenessTests {
    @Test("42 s without reading, server busy and answering pings: still connected, no frame lost")
    func pauseWhileBusyKeepsTheSession() async throws {
        let srv = try SeekStubProcess(mode: "busy")
        defer { srv.stop() }
        let stream = PlaybackSocket(baseURL: srv.baseURL, sessionCookie: nil, configuration: .default)
            .open(channel: "ch1", start: "2026-01-01T00:00:00Z", speed: "1")
        let r = try await stallThenRead(stream, stall: .seconds(42), after: .seconds(14))
        #expect(srv.blocked, "the server's send never blocked, so the pause did not exercise backpressure")
        #expect(r.finish == nil, "the pause dropped the connection: \(String(describing: r.finish))")
        #expect(r.times.count > 100, "only \(r.times.count) frames after resuming")
        #expect(firstBreak(r.times) == nil, "frames lost or reordered: \(String(describing: firstBreak(r.times)))")
    }

    @Test("after such a pause a server that stops answering is still detected (liveness is not switched off)")
    func deadAfterPauseIsStillDetected() async throws {
        let srv = try SeekStubProcess(mode: "busy-mute", extra: ["--mute-after", "46"])
        defer { srv.stop() }
        let stream = PlaybackSocket(baseURL: srv.baseURL, sessionCookie: nil, configuration: .default)
            .open(channel: "ch1", start: "2026-01-01T00:00:00Z", speed: "1")
        // resumes at 40 s, the server goes silent at 46 s; ping 10 s + pong 20 s + one ping period of slack
        let r = try await stallThenRead(stream, stall: .seconds(40), after: .seconds(48))
        #expect(r.finish?.0 == .failed, "a silent server after a pause was never given up on: \(String(describing: r.finish))")
        #expect(r.times.count > 100, "only \(r.times.count) frames: the session did not resume after the pause")
    }
}
