// Behaviour that only exists in the app's wiring: which failures restart the engine, what a changed recorder offset
// redoes, and where an admin finds the signing key (AC-512).

import AppKit
import SentinelCore
@testable import SentinelEye
import SwiftUI
import XCTest

private final class Engine: @unchecked Sendable {
    enum Hello { case prompt, late, wrong }

    let secret = AppSecret.generate()
    private let lock = NSLock()
    private var _hello = Hello.prompt
    private var bodies: [String: String] = [:]
    private var lines: [String] = []

    var hello: Hello {
        get { lock.withLock { _hello } }
        set { lock.withLock { _hello = newValue } }
    }

    var requests: [String] { lock.withLock { lines } }

    func on(_ path: String, _ body: String) { lock.withLock { bodies[path] = body } }

    @MainActor
    func context(role: UserRole) async -> AppContext {
        let connection = VerifiedConnection(
            port: 5, secret: secret, helloTimeout: .milliseconds(150),
            transportFactory: { _, _, options in EngineTransport(options: options, engine: self) }
        )
        let sockets = SocketRegistry()
        let session = SessionStore(
            apiClient: APIClient(connection: connection), keychain: MemoryKeychain(),
            closeAllSockets: { await sockets.closeAll() }
        )
        let context = AppContext(session: session, router: Router(), sockets: sockets)
        context.router.updatePrincipal(AppPrincipal(role: role, sessionKind: .person))
        context.isShellOpen = true
        return context
    }

    func answer(to request: Data, delay: inout Duration) -> Data {
        let line = String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n")[0]
        let target = String(line.split(separator: " ")[1])
        let path = String(target.split(separator: "?")[0])
        if path == "/api/app/hello" {
            let nonce = URLComponents(string: target)?.queryItems?.first { $0.name == "n" }?.value ?? ""
            if hello == .late { delay = .seconds(5) }
            let proof = (try? HelloProof.compute(
                secret: hello == .wrong ? AppSecret.generate() : secret, nonce: nonce, purpose: .http,
                server: .init(host: "127.0.0.1", port: 5), client: .init(host: "127.0.0.1", port: 50_000)
            )) ?? ""
            return Self.http(200, #"{"proof":"\#(proof)","purpose":"http"}"#)
        }
        let later = target.contains("before=") ? path + "?before" : path
        return lock.withLock {
            lines.append(line)
            guard let body = bodies[later] else { return Self.http(404, #"{"detail":"Not Found"}"#) }
            return Self.http(200, body)
        }
    }

    private static func http(_ status: Int, _ body: String) -> Data {
        Data("HTTP/1.1 \(status) X\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
    }
}

private final class EngineTransport: LoopbackTransport, @unchecked Sendable {
    let options: LoopbackTransportOptions
    let localEndpoint: HelloProof.Endpoint? = .init(host: "127.0.0.1", port: 50_000)
    let remoteEndpoint: HelloProof.Endpoint? = .init(host: "127.0.0.1", port: 5)
    private let engine: Engine
    private let lock = NSLock()
    private var ready = false
    private var pending = Data()
    private var delay = Duration.zero

    init(options: LoopbackTransportOptions, engine: Engine) {
        self.options = options
        self.engine = engine
    }

    var state: LoopbackTransportState { lock.withLock { ready ? .ready : .cancelled } }
    func start() async throws { lock.withLock { ready = true } }
    func close() async { lock.withLock { ready = false } }

    func send(_ data: Data) async throws {
        var wait = Duration.zero
        let answer = engine.answer(to: data, delay: &wait)
        lock.withLock {
            pending = answer
            delay = wait
        }
    }

    func receive(maximumLength: Int) async throws -> Data {
        try await Task.sleep(for: lock.withLock { delay })
        return lock.withLock {
            let chunk = Data(pending.prefix(maximumLength))
            pending.removeFirst(chunk.count)
            return chunk
        }
    }
}

@MainActor
final class ReviewFixTests: XCTestCase {
    private var reports = 0

    private func failure(of work: () async throws -> Void) async -> VerifiedConnectionError? {
        do {
            try await work()
            return nil
        } catch {
            return error as? VerifiedConnectionError
        }
    }

    // MARK: - A late hello must not restart the engine

    func testAThumbnailOrDownloadWhoseHelloIsLateDoesNotReportTheEngine() async throws {
        let engine = Engine()
        let context = await engine.context(role: .admin)
        context.session.onUnverifiedBackend = { [weak self] in self?.reports += 1 }
        engine.hello = .late

        let thumbnail = await failure {
            _ = try await context.send(.timelineEventThumbnail, pathParameters: ["event_id": "1"], ownConnection: true)
        }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("late-\(UUID().uuidString)")
        let download = await failure { _ = try await context.downloadExport(jobID: "j", to: destination) }

        guard case .unanswered = thumbnail, case .unanswered = download else {
            return XCTFail("\(String(describing: thumbnail)), \(String(describing: download))")
        }
        XCTAssertEqual(reports, 0)

        // The shared connection is what judges silence.
        _ = await failure { try await context.send(.timelineEvents) }
        XCTAssertEqual(reports, 1)
    }

    func testAWrongProofOnAnExtraConnectionStillReportsTheEngine() async {
        let engine = Engine()
        let context = await engine.context(role: .admin)
        context.session.onUnverifiedBackend = { [weak self] in self?.reports += 1 }
        engine.hello = .wrong

        _ = await failure {
            _ = try await context.send(.timelineEventThumbnail, pathParameters: ["event_id": "1"], ownConnection: true)
        }

        XCTAssertEqual(reports, 1)
    }

    // MARK: - A changed offset moves "Today"

    func testTodayIsSearchedAgainWhenTheRecordersOffsetChanges() async throws {
        let saved = AppPreferences.shared.recorderUtcOffsetCache
        defer { AppPreferences.shared.recorderUtcOffsetCache = saved }
        AppPreferences.shared.recorderUtcOffsetCache = nil

        let engine = Engine()
        engine.on("/api/settings", #"{"channels":[{"id":"c1","channel":1,"name":"Gate","enabled":true,"sub_fps":"auto","main_fps":"auto","sub_path":"","main_path":"","aspect":"auto","playback_path":""}],"display":{"order":[]}}"#)
        engine.on("/api/timeline/tz", #"{"offset_minutes":330,"ready":true}"#)
        engine.on("/api/timeline/events", "[]")
        let context = await engine.context(role: .admin)
        context.features.clockRefreshInterval = .milliseconds(100)
        context.features.open(MeDTO(
            authEnabled: true, via: "session", role: "admin", limited: false,
            user: MeUserDTO(id: 1, username: "a", kind: "person", role: "admin")
        ))
        defer { context.features.close() }
        let events = try XCTUnwrap(context.features.events)
        await events.appear()
        events.apply { $0.setPreset(.today) }

        func searched(midnightAt offset: Int) throws -> Bool {
            let midnight = try XCTUnwrap(TimeFormat.startOfRecorderDay(for: Date(), recorderOffsetMinutes: offset))
            let value = midnight.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            return engine.requests.contains { ($0.removingPercentEncoding ?? $0).contains("start_utc=\(value)") }
        }
        try await eventually { try searched(midnightAt: 330) }

        engine.on("/api/timeline/tz", #"{"offset_minutes":-480,"ready":true}"#)

        try await eventually { try searched(midnightAt: -480) }
        XCTAssertEqual(context.features.recorderOffsetMinutes, -480)
    }

    /// The first page can look the same while the range behind it has changed.
    func testALongTodayListStartsAgainWhenTheOffsetChanges() async throws {
        let saved = AppPreferences.shared.recorderUtcOffsetCache
        defer { AppPreferences.shared.recorderUtcOffsetCache = saved }
        AppPreferences.shared.recorderUtcOffsetCache = nil

        func page(_ ids: [Int]) -> String {
            let rows = ids.map {
                #"{"id":\#($0),"channel":1,"kind":"motion","start_utc":"2026-12-17T03:00:00+00:00","end_utc":"2026-12-17T03:00:05+00:00","attrs_json":null}"#
            }
            return "[\(rows.joined(separator: ","))]"
        }
        let engine = Engine()
        engine.on("/api/settings", #"{"channels":[{"id":"c1","channel":1,"name":"Gate","enabled":true,"sub_fps":"auto","main_fps":"auto","sub_path":"","main_path":"","aspect":"auto","playback_path":""}],"display":{"order":[]}}"#)
        engine.on("/api/timeline/tz", #"{"offset_minutes":330,"ready":true}"#)
        engine.on("/api/timeline/events", page(Array((11 ... 210).reversed())))
        engine.on("/api/timeline/events?before", page(Array((1 ... 10).reversed())))
        let context = await engine.context(role: .admin)
        context.features.clockRefreshInterval = .milliseconds(100)
        context.features.open(MeDTO(
            authEnabled: true, via: "session", role: "admin", limited: false,
            user: MeUserDTO(id: 1, username: "a", kind: "person", role: "admin")
        ))
        defer { context.features.close() }
        let events = try XCTUnwrap(context.features.events)
        await events.appear()
        events.apply { $0.setPreset(.today) }
        try await eventually { events.items.count == 200 && events.hasMore }
        events.loadMore()
        try await eventually { events.items.count == 210 && !events.hasMore }

        engine.on("/api/timeline/tz", #"{"offset_minutes":-480,"ready":true}"#)

        try await eventually { events.items.count == 200 && events.hasMore }
    }

    func testAnUnansweredDownloadIsNotBlamedOnAStranger() {
        let late = ExportsCenter.saveFailureReason(VerifiedConnectionError.unanswered(port: 5, reason: "timed out"))
        XCTAssertEqual(late, "The video engine didn't answer. Try again.")
        let wrong = VerifiedConnectionError.unverified(port: 5, reason: "invalid hello proof")
        XCTAssertEqual(ExportsCenter.saveFailureReason(wrong), wrong.description)
    }

    private func eventually(_ condition: () throws -> Bool) async throws {
        for _ in 0 ..< 200 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("never happened")
    }

    // MARK: - AC-512

    /// The route Settings opens on, not the tab the key will move to.
    private func signingKeyRequests(role: UserRole) async throws -> Int {
        let engine = Engine()
        engine.on("/api/export/signing-key", #"{"public_key_hex":"00","fingerprint":"AAAA BBBB"}"#)
        let context = await engine.context(role: role)
        context.router.navigate(to: .settings(tab: .recorder))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.titled], backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsScreen(context: context))
        window.orderFront(nil)
        defer { window.close() }
        for _ in 0 ..< 40 where engine.requests.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        return engine.requests.filter { $0.contains("/api/export/signing-key") }.count
    }

    func testTheSigningKeyIsOnTheSettingsScreenAnAdminAndAnOperatorReach() async throws {
        let admin = try await signingKeyRequests(role: .admin)
        let operatorRequests = try await signingKeyRequests(role: .operatorRole)
        let viewer = try await signingKeyRequests(role: .viewer)
        XCTAssertEqual(admin, 1)
        XCTAssertEqual(operatorRequests, 1)
        XCTAssertEqual(viewer, 0)
    }
}
