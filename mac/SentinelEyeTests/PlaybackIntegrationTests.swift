// U-40 "Done when" / AC-401 (with secret), AC-405: PlaybackController over PlaybackSocket over VerifiedConnection
// against the real /api/playback/ws handler (tools/mac_playback_fixture.py --secret). No recorder, scratch data only.
//
// Landing oracle (independent of the controller): the fixture stamps frames at k/15 epoch seconds (its GOP starts on
// even seconds at 15 fps), so the frame for T is floor((T + 0.002) * 15) / 15, within 1 ms (checked over a raw socket).
import Foundation
import SentinelCore
import XCTest

@testable import SentinelEye

/// The fixture or the stub as a child process; both print `READY <port>`.
private final class Server: @unchecked Sendable {
    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private let process = Process()
    private let lock = NSLock()
    private var buffer = Data()
    private var _port = 0
    private let ready = DispatchSemaphore(value: 0)
    private let exited = DispatchSemaphore(value: 0)
    var port: Int { lock.withLock { _port } }

    init(_ script: String, _ arguments: [String]) throws {
        let venv = Self.repoRoot.appendingPathComponent(".venv/bin/python3").path
        process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SENTINEL_PYTHON"] ?? venv)
        process.arguments = [Self.repoRoot.appendingPathComponent(script).path] + arguments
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
        process.terminationHandler = { [exited] _ in exited.signal() }
        try process.run()
        if ready.wait(timeout: .now() + 60) == .timedOut || port == 0 {
            stop()
            throw NSError(domain: "u40", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(script) did not print READY"])
        }
    }

    private func consume(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...nl)
            if line.hasPrefix("READY "), let p = Int(line.dropFirst(6)), _port == 0 { _port = p; ready.signal() }
        }
    }

    func stop() {
        guard process.processIdentifier != 0, process.isRunning else { return }
        process.terminate()
        if exited.wait(timeout: .now() + 5) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 5)
        }
    }
}

final class PlaybackIntegrationTests: XCTestCase {
    private let secret = AppSecret.generate()

    @MainActor
    private func controller(port: Int, channels: [String], cookie: String?, operatorRole: Bool,
                            retries: Int = 30) -> PlaybackController {
        let socket = PlaybackSocket(
            connection: VerifiedConnection(port: UInt16(port), secret: secret), sessionCookie: cookie,
            configuration: PlaybackSocketConfiguration(retryInterval: .milliseconds(50), maxRetries: retries,
                                                       maximumMessageSize: 64 * 1024 * 1024))
        let log = DecoderLog()
        let clock = TestClock()
        return PlaybackController(
            channels: channels,
            connector: { channel, start, speed in socket.connect(channel: channel, start: start, speed: speed) },
            makeDecoder: { _ in FakePaneDecoder(log: log) }, canChangeFeedSpeed: operatorRole, utcOffsetMinutes: 330,
            now: { clock.now() })
    }

    private func oracle(_ t: Double) -> Double { ((t + 0.002) * 15).rounded(.down) / 15 }

    private func accounts() throws -> (Server, viewer: String, operator: String) {
        let path = NSTemporaryDirectory() + "se-u40-it-\(UUID().uuidString).json"
        let server = try Server("tools/mac_playback_fixture.py",
                                ["--mode", "accounts", "--secret=\(secret.rawValue)", "--cookies-out", path])
        defer { try? FileManager.default.removeItem(atPath: path) }
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
                              as? [String: String])
        return (server, try XCTUnwrap(o["viewer"]), try XCTUnwrap(o["operator"]))
    }

    @MainActor
    func testWithoutCredentials4401And4403AndAdmittedWithThem() async throws {
        let (server, viewer, op) = try accounts()
        defer { server.stop() }
        let old = Date().timeIntervalSince1970 - 3600

        let anonymous = controller(port: server.port, channels: ["ch1"], cookie: nil, operatorRole: false)
        anonymous.seek(to: old)
        let refused = await tickUntil(anonymous, 20) { anonymous.paneFinish(pane: 0) == .notSignedIn }
        XCTAssertTrue(refused, "got \(String(describing: anonymous.paneFinish(pane: 0)))")
        XCTAssertNil(anonymous.shownTime(pane: 0))
        anonymous.close()

        let low = controller(port: server.port, channels: ["ch1"], cookie: viewer, operatorRole: false)
        low.seek(to: old)
        let forbidden = await tickUntil(low, 20) { low.paneFinish(pane: 0) == .forbidden }
        XCTAssertTrue(forbidden, "got \(String(describing: low.paneFinish(pane: 0)))")
        low.close()

        let full = controller(port: server.port, channels: ["ch1"], cookie: op, operatorRole: true)
        full.seek(to: old)
        let shown = await tickUntil(full, 20) { full.shownTime(pane: 0).map { abs($0 - self.oracle(old)) < 0.001 } == true }
        XCTAssertTrue(shown, "shown \(String(describing: full.shownTime(pane: 0))) for \(old)")
        XCTAssertNil(full.paneFinish(pane: 0))
        full.close()
    }

    @MainActor
    func testASquatterOnThePortNeverSeesTheCookie() async throws {
        let capture = NSTemporaryDirectory() + "se-u40-squat-\(UUID().uuidString).jsonl"
        defer { try? FileManager.default.removeItem(atPath: capture) }
        let server = try Server("tools/mac_playback_verified_stub.py",
                                ["--mode", "squatter", "--secret=\(secret.rawValue)", "--capture-file", capture])
        defer { server.stop() }
        let c = controller(port: server.port, channels: ["ch1"], cookie: "u40-squatter-cookie", operatorRole: true,
                           retries: 2)
        defer { c.close() }
        c.seek(to: Date().timeIntervalSince1970 - 3600)
        let ended = await tickUntil(c, 20) { c.paneFinish(pane: 0) != nil }
        XCTAssertTrue(ended, "a squatter must end the pane, not look like a working session")
        XCTAssertNil(c.shownTime(pane: 0))
        let raw = ((try? String(contentsOfFile: capture, encoding: .utf8)) ?? "").lowercased()
        XCTAssertTrue(raw.contains("/api/app/hello"), "nothing reached the squatter: vacuous")
        for bytes in ["u40-squatter-cookie", secret.rawValue.lowercased(), "cookie:", "x-sentinel-app:", "/api/playback/ws"] {
            XCTAssertFalse(raw.contains(bytes), "squatter saw \(bytes)")
        }
    }

    @MainActor
    func testPausedSeekLandsOnTheExactFrameTenOutOfTen() async throws {
        let (server, _, op) = try accounts()
        defer { server.stop() }
        let c = controller(port: server.port, channels: ["ch1", "ch2"], cookie: op, operatorRole: true)
        defer { c.close() }
        let base = Date().timeIntervalSince1970 - 1800
        var landed = 0
        for i in 0..<10 {
            let target = base - Double(i) * 97.37
            let want = oracle(target)
            c.seek(to: target)
            let ok = await tickUntil(c, 20) {
                (0..<2).allSatisfy { p in c.shownTime(pane: p).map { abs($0 - want) < 0.001 } == true }
            }
            // and it stays there: later frames (pane feeds run on past T) never replace it
            await tickFor(c, 0.3)
            let still = (0..<2).allSatisfy { p in c.shownTime(pane: p).map { abs($0 - want) < 0.001 } == true }
            if ok && still { landed += 1 } else {
                XCTFail("seek \(i): shown \(String(describing: c.shownTime(pane: 0))) / "
                        + "\(String(describing: c.shownTime(pane: 1))), want \(want)")
                break
            }
            XCTAssertEqual(c.masterTime, target, accuracy: 0.002)
            XCTAssertFalse(c.isPlaying)
        }
        XCTAssertEqual(landed, 10)
    }
}
