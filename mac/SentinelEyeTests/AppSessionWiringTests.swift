// U-INT: what the shared context and the session store do with the backend's answers. The transport is scripted, so
// each test sees exactly which requests were sent and with which cookie.

import SentinelCore
@testable import SentinelEye
import XCTest

@MainActor
final class AppSessionWiringTests: XCTestCase {
    private let anon = #"{"auth_enabled":true,"via":"anon","limited":false}"#
    private let admin = #"{"auth_enabled":true,"via":"session","role":"admin","limited":false}"#
    private let bypass = #"{"auth_enabled":true,"via":"bypass","role":"viewer","limited":false}"#

    private func makeContext(_ backend: ScriptedBackend) -> (AppContext, () -> [LaunchOutcome]) {
        let sockets = SocketRegistry()
        let session = SessionStore(
            apiClient: backend.client(),
            keychain: MemoryKeychain(),
            closeAllSockets: { await sockets.closeAll() }
        )
        let recorder = OutcomeRecorder()
        session.onLaunchOutcome = { recorder.outcomes.append($0) }
        return (AppContext(session: session, router: Router(), sockets: sockets), { recorder.outcomes })
    }

    private func signIn(_ context: AppContext, _ backend: ScriptedBackend, token: String = "tok1") async {
        backend.on("POST /api/auth/login", body: admin, headers: ["Set-Cookie: se_session=\(token); Path=/"])
        backend.on("GET /api/auth/me", body: admin)
        await context.session.submitCredentials(username: "admin", password: "correct-horse-battery")
    }

    func testUnauthorizedEndsTheSessionClosesSocketsAndKeepsTheRoute() async throws {
        let backend = ScriptedBackend()
        let (context, outcomes) = makeContext(backend)
        await signIn(context, backend)
        context.router.updatePrincipal(AppPrincipal(role: .admin, sessionKind: .person))
        context.router.navigate(to: .events)
        let closed = expectation(description: "socket closed")
        _ = await context.registerSocket { closed.fulfill() }

        backend.on("GET /api/status", status: 401, body: #"{"detail":"Sign in","code":"auth_required"}"#)
        do {
            try await context.send(.status)
            XCTFail("a 401 must reach the caller too")
        } catch {}

        await fulfillment(of: [closed], timeout: 2)
        XCTAssertEqual(outcomes().last, .signIn(clearStoredSession: false, message: nil))
        let cookie = await context.session.currentCookieHeader()
        XCTAssertNil(cookie)
        let route = await context.session.consumePendingRoute()
        XCTAssertEqual(route, "#/events")
    }

    func testUnauthorizedWithoutACookieAsksAgainWhoWeAre() async {
        let backend = ScriptedBackend()
        let (context, outcomes) = makeContext(backend)
        backend.on("GET /api/auth/me", body: bypass)
        await context.session.bootstrap()

        // Sign-in was made mandatory for this network meanwhile.
        backend.on("GET /api/status", status: 401, body: #"{"detail":"Sign in","code":"auth_required"}"#)
        backend.on("GET /api/auth/me", body: anon)
        _ = try? await context.send(.status)
        guard case .signIn = outcomes().last else { return XCTFail("expected sign-in, got \(outcomes())") }
    }

    func testAnswerToAnOldSessionDoesNotEndTheNewOne() async {
        let backend = ScriptedBackend()
        let (context, _) = makeContext(backend)
        await signIn(context, backend, token: "new")
        let handled = await context.session.handleHTTPFailure(
            .unauthorized(code: "auth_required", detail: "Sign in"),
            sentCookie: "se_session=old"
        )
        XCTAssertFalse(handled)
        let cookie = await context.session.currentCookieHeader()
        XCTAssertEqual(cookie, "se_session=new")
    }

    func testLimitedAnswerOpensTwoFactorSetup() async {
        let backend = ScriptedBackend()
        let (context, outcomes) = makeContext(backend)
        await signIn(context, backend)
        backend.on("GET /api/status", status: 403, body: #"{"detail":"Set up two-factor authentication first","code":"2fa_required"}"#)
        _ = try? await context.send(.status)
        guard case .forceTwoFactor = outcomes().last else { return XCTFail("expected setup, got \(outcomes())") }
    }

    func testClose4401EndsTheSessionAndOtherCodesDoNot() async {
        let backend = ScriptedBackend()
        let (context, outcomes) = makeContext(backend)
        await signIn(context, backend)
        await context.socketClosed(code: 1006, sentCookie: "se_session=tok1")
        XCTAssertEqual(outcomes().count, 1)
        await context.socketClosed(code: 4401, sentCookie: "se_session=old")
        XCTAssertEqual(outcomes().count, 1, "a socket of a replaced session must not end the new one")
        await context.socketClosed(code: 4401, sentCookie: "se_session=tok1")
        XCTAssertEqual(outcomes().last, .signIn(clearStoredSession: false, message: nil))
    }

    func testTheSecondStepSendsTheChallenge() async throws {
        let backend = ScriptedBackend()
        let (context, outcomes) = makeContext(backend)
        backend.on("POST /api/auth/login", body: #"{"totp_required":true,"challenge":"ch1"}"#)
        await context.session.submitCredentials(username: "admin", password: "correct-horse-battery")
        backend.on("POST /api/auth/login/totp", body: admin, headers: ["Set-Cookie: se_session=tok; Path=/"])
        backend.on("GET /api/auth/me", body: admin)
        await context.session.submitTwoFactor(code: "123456", useRecoveryCode: false)

        let request = try XCTUnwrap(backend.requests.first { $0.line.hasPrefix("POST /api/auth/login/totp") })
        let sent = try JSONSerialization.jsonObject(with: request.body) as? [String: String]
        XCTAssertEqual(sent, ["challenge": "ch1", "code": "123456"])
        guard case .shellAuthenticated = outcomes().last else { return XCTFail("expected the shell") }
    }

    func testRespawnKeepsTheSessionHeldInMemory() async {
        let backend = ScriptedBackend()
        let (context, outcomes) = makeContext(backend)
        backend.on("GET /api/auth/me", body: anon)
        await context.session.connect(to: backend.client())
        await signIn(context, backend)

        let respawned = ScriptedBackend()
        respawned.on("GET /api/auth/me", body: admin)
        await context.session.connect(to: respawned.client())
        XCTAssertEqual(respawned.requests.last?.cookie, "se_session=tok1")
        guard case .shellAuthenticated = outcomes().last else { return XCTFail("expected the shell") }
    }

    func testFailedHelloReportsTheBackendAndSendsNothing() async {
        let backend = ScriptedBackend()
        backend.answersHello = false
        let (context, outcomes) = makeContext(backend)
        var reported = 0
        context.session.onUnverifiedBackend = { reported += 1 }
        await context.session.refresh()
        XCTAssertEqual(reported, 1)
        XCTAssertTrue(outcomes().isEmpty)
        XCTAssertTrue(backend.requests.isEmpty)
    }
}

@MainActor
final class SilentBackendTests: XCTestCase {
    /// Refuses the connection, or accepts it and never says a word.
    private final class MuteTransport: LoopbackTransport, @unchecked Sendable {
        let options: LoopbackTransportOptions
        let refuses: Bool
        let localEndpoint: HelloProof.Endpoint? = .init(host: "127.0.0.1", port: 50_000)
        let remoteEndpoint: HelloProof.Endpoint? = .init(host: "127.0.0.1", port: 5)
        var state: LoopbackTransportState { .ready }

        init(options: LoopbackTransportOptions, refuses: Bool) {
            self.options = options
            self.refuses = refuses
        }

        func start() async throws {
            if refuses { throw VerifiedConnectionError.connectionClosed }
        }

        func send(_: Data) async throws {}
        func close() async {}
        func receive(maximumLength _: Int) async throws -> Data {
            try await Task.sleep(for: .seconds(60))
            return Data()
        }
    }

    func testABackendThatDoesNotAnswerTheHelloIsReported() async {
        for refuses in [true, false] {
            let connection = VerifiedConnection(
                port: 5, secret: .generate(), helloTimeout: .milliseconds(50),
                transportFactory: { _, _, options in MuteTransport(options: options, refuses: refuses) }
            )
            let session = SessionStore(apiClient: APIClient(connection: connection), keychain: MemoryKeychain())
            var reported = 0
            var outcomes = 0
            session.onUnverifiedBackend = { reported += 1 }
            session.onLaunchOutcome = { _ in outcomes += 1 }
            await session.refresh()
            XCTAssertEqual(reported, 1, "refuses: \(refuses)")
            XCTAssertEqual(outcomes, 0, "it must not pass for a network problem")
        }
    }
}

@MainActor
private final class OutcomeRecorder {
    var outcomes: [LaunchOutcome] = []
}

/// A backend behind a fake transport: answers the hello with a valid proof, then the scripted routes.
private final class ScriptedBackend: @unchecked Sendable {
    struct Request {
        let line: String
        let cookie: String?
        let body: Data
    }

    private struct Answer {
        let status: Int
        let body: String
        let headers: [String]
    }

    private let lock = NSLock()
    private var answers: [String: Answer] = [:]
    private var received: [Request] = []
    private let secret = AppSecret.generate()
    var answersHello = true

    var requests: [Request] { lock.withLock { received } }

    func on(_ route: String, status: Int = 200, body: String, headers: [String] = []) {
        lock.withLock { answers[route] = Answer(status: status, body: body, headers: headers) }
    }

    @MainActor
    func client() -> APIClient {
        APIClient(connection: VerifiedConnection(port: 5, secret: secret, transportFactory: { _, _, options in
            ScriptedTransport(options: options, backend: self)
        }))
    }

    func respond(to data: Data, local: HelloProof.Endpoint, remote: HelloProof.Endpoint) -> Data {
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return Data() }
        let lines = String(decoding: data[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        let route = "\(parts[0]) \(parts[1].split(separator: "?")[0])"

        if route == "GET /api/app/hello" {
            guard answersHello, let nonce = URLComponents(string: String(parts[1]))?.queryItems?.first(where: { $0.name == "n" })?.value,
                  let proof = try? HelloProof.compute(secret: secret, nonce: nonce, purpose: .http, server: remote, client: local)
            else {
                return Self.http(404, #"{"detail":"Not Found"}"#)
            }
            return Self.http(200, #"{"proof":"\#(proof)","purpose":"http"}"#)
        }

        let cookie = lines.first { $0.lowercased().hasPrefix("cookie: ") }.map { String($0.dropFirst(8)) }
        return lock.withLock {
            received.append(Request(line: lines[0], cookie: cookie, body: data[split.upperBound...]))
            guard let answer = answers[route] else { return Self.http(404, #"{"detail":"Not Found"}"#) }
            return Self.http(answer.status, answer.body, headers: answer.headers)
        }
    }

    private static func http(_ status: Int, _ body: String, headers: [String] = []) -> Data {
        let head = ["HTTP/1.1 \(status) X", "Content-Type: application/json", "Content-Length: \(body.utf8.count)"] + headers
        return Data((head.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }
}

private final class ScriptedTransport: LoopbackTransport, @unchecked Sendable {
    let options: LoopbackTransportOptions
    let localEndpoint: HelloProof.Endpoint? = .init(host: "127.0.0.1", port: 50_000)
    let remoteEndpoint: HelloProof.Endpoint? = .init(host: "127.0.0.1", port: 5)
    private let backend: ScriptedBackend
    private let lock = NSLock()
    private var ready = false
    private var pending = Data()

    init(options: LoopbackTransportOptions, backend: ScriptedBackend) {
        self.options = options
        self.backend = backend
    }

    var state: LoopbackTransportState { lock.withLock { ready ? .ready : .cancelled } }

    func start() async throws {
        lock.withLock { ready = true }
    }

    func send(_ data: Data) async throws {
        let answer = backend.respond(to: data, local: localEndpoint!, remote: remoteEndpoint!)
        lock.withLock { pending.append(answer) }
    }

    func receive(maximumLength: Int) async throws -> Data {
        lock.withLock {
            let chunk = Data(pending.prefix(maximumLength))
            pending.removeFirst(chunk.count)
            return chunk
        }
    }

    func close() async {
        lock.withLock { ready = false }
    }
}
