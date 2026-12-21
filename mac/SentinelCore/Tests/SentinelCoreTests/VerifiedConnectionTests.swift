// U-92 / SEC-a2 / AC-020 / AC-025 / AC-026 / AC-028 / AC-029 / AC-030(a) (M100):
// Tests for ListenerOwnership, VerifiedConnection, LoopbackHTTP, and LoopbackWebSocket.
//
// Exact public Swift API contract expected in SentinelCore:
//
//   // mac/SentinelCore/Sources/SentinelCore/Security/ListenerOwnership.swift
//   public struct ProcessIdentity: Equatable, Sendable {
//       public let pid: Int32
//       public let startTime: Date
//       public init(pid: Int32, startTime: Date)
//   }
//
//   public enum ListenerOwnerRecord: Equatable, Sendable {
//       case owned(ProcessIdentity)
//       case unreadable
//   }
//
//   public enum ListenerOwnershipError: Error, Equatable, Sendable {
//       case notOwned(port: UInt16, reason: String)
//   }
//
//   public protocol ProcessTableProviding: Sendable {
//       func tcpListeners(onPort port: UInt16) throws -> [ListenerOwnerRecord]
//   }
//
//   public struct ListenerOwnership: Sendable {
//       public let provider: any ProcessTableProviding
//       public init(provider: any ProcessTableProviding = LibprocProcessTable())
//       public func verify(port: UInt16, expected: ProcessIdentity) throws
//   }
//
//   // mac/SentinelCore/Sources/SentinelCore/API/VerifiedConnection.swift
//   public enum LoopbackTransportState: Equatable, Sendable {
//       case setup
//       case waiting
//       case ready
//       case failed(String)
//       case cancelled
//   }
//
//   public struct LoopbackTransportOptions: Equatable, Sendable {
//       public let preferNoProxies: Bool
//       public let useTLS: Bool
//       public init(preferNoProxies: Bool = true, useTLS: Bool = false)
//   }
//
//   public protocol LoopbackTransport: AnyObject, Sendable {
//       var options: LoopbackTransportOptions { get }
//       var state: LoopbackTransportState { get }
//       var remoteEndpoint: HelloProof.Endpoint? { get }
//       var localEndpoint: HelloProof.Endpoint? { get }
//       func start() async throws
//       func send(_ data: Data) async throws
//       func receive(maximumLength: Int) async throws -> Data
//       func close() async
//   }
//
//   public typealias LoopbackTransportFactory = @Sendable (
//       _ host: String,
//       _ port: UInt16,
//       _ options: LoopbackTransportOptions
//   ) -> any LoopbackTransport
//
//   public enum VerifiedConnectionError: Error, Equatable, Sendable, CustomStringConvertible {
//       case unverified(port: UInt16, reason: String)
//       case connectionClosed
//       case invalidRequest(String)
//       case timeout
//       // description for .unverified(port, _) MUST be:
//       //   "This isn't the Sentinel Eye video engine on port \(port)"
//   }
//
//   public final class VerifiedConnection: Sendable {
//       public let port: UInt16
//       public let secret: AppSecret
//       public let host: String
//       public let helloTimeout: Duration
//       public let expectedOwner: ProcessIdentity?
//       public let ownership: ListenerOwnership?
//
//       public init(
//           host: String = "127.0.0.1",
//           port: UInt16,
//           secret: AppSecret,
//           helloTimeout: Duration = .seconds(1),
//           expectedOwner: ProcessIdentity? = nil,
//           ownership: ListenerOwnership? = nil,
//           transportFactory: @escaping LoopbackTransportFactory = VerifiedConnection.defaultTransportFactory
//       )
//
//       public static func defaultTransportFactory(
//           host: String,
//           port: UInt16,
//           options: LoopbackTransportOptions
//       ) -> any LoopbackTransport
//
//       public func verifyForRequest(purpose: HelloProof.Purpose = .http) async throws -> any LoopbackTransport
//       public func close() async
//   }
//
//   // mac/SentinelCore/Sources/SentinelCore/API/LoopbackHTTP.swift
//   public struct LoopbackHTTPRequest: Equatable, Sendable {
//       public let method: String
//       public let path: String
//       public let headers: [String: String]
//       public let body: Data?
//       public init(
//           method: String = "GET",
//           path: String,
//           headers: [String: String] = [:],
//           body: Data? = nil
//       )
//   }
//
//   public struct LoopbackHTTPResponse: Equatable, Sendable {
//       public let status: Int
//       public let headers: [String: String]
//       public let body: Data
//       public init(status: Int, headers: [String: String] = [:], body: Data = Data())
//   }
//
//   public final class LoopbackHTTP: Sendable {
//       public let connection: VerifiedConnection
//       public init(connection: VerifiedConnection)
//       public func send(
//           _ request: LoopbackHTTPRequest,
//           appSecretHeader: Bool = true,
//           cookie: String? = nil
//       ) async throws -> LoopbackHTTPResponse
//   }
//
//   // mac/SentinelCore/Sources/SentinelCore/API/LoopbackWebSocket.swift
//   public final class LoopbackWebSocket: Sendable {
//       public let connection: VerifiedConnection
//       public init(connection: VerifiedConnection)
//       public func connect(
//           path: String,
//           headers: [String: String] = [:],
//           cookie: String? = nil
//       ) async throws -> LoopbackHTTPResponse
//   }

import CryptoKit
import Foundation
import Testing

@testable import SentinelCore

// MARK: - Helpers

private func repoRootURL() -> URL {
    // mac/SentinelCore/Tests/SentinelCoreTests/VerifiedConnectionTests.swift -> repo root (5 levels up)
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // SentinelCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // SentinelCore
        .deletingLastPathComponent() // mac
        .deletingLastPathComponent() // repo root
}

private func isCanonicalBase64URL32Bytes(_ nonce: String) -> Bool {
    guard nonce.count == 43 else { return false }
    guard nonce.utf8.allSatisfy({ b in
        (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A)
            || (b >= 0x30 && b <= 0x39)
            || b == 0x2D
            || b == 0x5F
    }) else { return false }
    let padded = nonce
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/") + "="
    guard let decoded = Data(base64Encoded: padded), decoded.count == 32 else {
        return false
    }
    let reencoded = decoded.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return reencoded == nonce
}

private func computeV1Proof(secret: AppSecret, nonce: String, purpose: HelloProof.Purpose) -> String {
    let padded = nonce
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/") + "="
    let nonceBytes = Data(base64Encoded: padded) ?? Data()
    let key = SymmetricKey(data: Data(secret.rawValue.utf8))
    var msg = Data("sentinel-eye/app-hello/v1".utf8)
    msg.append(0)
    msg.append(nonceBytes)
    msg.append(0)
    msg.append(contentsOf: purpose.rawValue.utf8)
    let mac = HMAC<SHA256>.authenticationCode(for: msg, using: key)
    return String(
        Data(mac).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
            .prefix(43)
    )
}

private func parseHelloQuery(from rawRequest: String) -> (nonce: String, purpose: String)? {
    guard let firstLine = rawRequest.split(separator: "\r\n").first else { return nil }
    let parts = firstLine.split(separator: " ")
    guard parts.count >= 2, parts[0] == "GET" else { return nil }
    let target = String(parts[1])
    guard let comps = URLComponents(string: "http://127.0.0.1" + target),
          comps.path == "/api/app/hello"
    else { return nil }
    let items = comps.queryItems ?? []
    guard let n = items.first(where: { $0.name == "n" })?.value,
          let p = items.first(where: { $0.name == "p" })?.value
    else { return nil }
    return (n, p)
}

private func rawContainsCredential(_ raw: String, secret: AppSecret, cookie: String? = nil) -> Bool {
    let lower = raw.lowercased()
    if lower.contains("x-sentinel-app:") { return true }
    if lower.contains("cookie:") { return true }
    if lower.contains("authorization:") { return true }
    if raw.contains(secret.rawValue) { return true }
    if let cookie, !cookie.isEmpty, raw.contains(cookie) { return true }
    return false
}

// MARK: - Fake Process Table

private final class FakeProcessTable: ProcessTableProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [ListenerOwnerRecord]
    private var errorToThrow: Error?
    private var _callCount = 0
    private var _queriedPorts: [UInt16] = []

    init(records: [ListenerOwnerRecord] = [], error: Error? = nil) {
        self.records = records
        self.errorToThrow = error
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _callCount
    }

    var queriedPorts: [UInt16] {
        lock.lock()
        defer { lock.unlock() }
        return _queriedPorts
    }

    func tcpListeners(onPort port: UInt16) throws -> [ListenerOwnerRecord] {
        lock.lock()
        _callCount += 1
        _queriedPorts.append(port)
        let err = errorToThrow
        let snap = records
        lock.unlock()
        if let err { throw err }
        return snap
    }
}

// MARK: - Fake Loopback Transport

private final class FakeLoopbackTransport: LoopbackTransport, @unchecked Sendable {
    typealias Responder = @Sendable (_ rawRequest: String, _ requestIndex: Int, _ transport: FakeLoopbackTransport) async throws -> Data

    private let lock = NSLock()
    let options: LoopbackTransportOptions
    private var _state: LoopbackTransportState = .setup
    private let _remoteEndpoint: HelloProof.Endpoint?
    private let _localEndpoint: HelloProof.Endpoint?
    private var _sentBeforeReady: [Data] = []
    private var _sentRequests: [Data] = []
    private var _responseQueue: [Data] = []
    private var _closed = false
    private let responder: Responder

    init(
        options: LoopbackTransportOptions,
        remoteEndpoint: HelloProof.Endpoint?,
        localEndpoint: HelloProof.Endpoint?,
        responder: @escaping Responder
    ) {
        self.options = options
        self._remoteEndpoint = remoteEndpoint
        self._localEndpoint = localEndpoint
        self.responder = responder
    }

    var state: LoopbackTransportState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    var remoteEndpoint: HelloProof.Endpoint? { _remoteEndpoint }
    var localEndpoint: HelloProof.Endpoint? { _localEndpoint }

    var sentBeforeReady: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return _sentBeforeReady
    }

    var sentRequests: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return _sentRequests
    }

    var sentStrings: [String] {
        sentRequests.map { String(decoding: $0, as: UTF8.self) }
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _closed
    }

    func start() async throws {
        lock.withLock {
            _state = .ready
        }
    }

    func send(_ data: Data) async throws {
        let (index, isReady) = lock.withLock { () -> (Int, Bool) in
            let ready = (_state == .ready)
            if !ready {
                _sentBeforeReady.append(data)
            }
            let idx = _sentRequests.count
            _sentRequests.append(data)
            return (idx, ready)
        }

        if !isReady {
            throw VerifiedConnectionError.invalidRequest("write before .ready")
        }

        let raw = String(decoding: data, as: UTF8.self)
        let response = try await responder(raw, index, self)
        lock.withLock {
            _responseQueue.append(response)
        }
    }

    func receive(maximumLength: Int) async throws -> Data {
        if let next = lock.withLock({ _responseQueue.isEmpty ? nil : _responseQueue.removeFirst() }) {
            return next
        }
        // If nothing queued (e.g. stalled server), wait until cancelled.
        try await Task.sleep(for: .seconds(5))
        return Data()
    }

    func close() async {
        lock.withLock {
            _closed = true
            _state = .cancelled
        }
    }
}

private final class TransportRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _transports: [FakeLoopbackTransport] = []

    var transports: [FakeLoopbackTransport] {
        lock.lock()
        defer { lock.unlock() }
        return _transports
    }

    func add(_ t: FakeLoopbackTransport) {
        lock.lock()
        _transports.append(t)
        lock.unlock()
    }

    var allSentStrings: [String] {
        transports.flatMap(\.sentStrings)
    }
}

private func httpResponseData(status: Int, reason: String = "OK", headers: [String: String] = [:], body: String = "") -> Data {
    var hdrs = headers
    if hdrs["Content-Length"] == nil {
        hdrs["Content-Length"] = String(body.utf8.count)
    }
    var raw = "HTTP/1.1 \(status) \(reason)\r\n"
    for (k, v) in hdrs {
        raw += "\(k): \(v)\r\n"
    }
    raw += "\r\n" + body
    return Data(raw.utf8)
}

private func validHelloResponse(
    secret: AppSecret,
    nonce: String,
    purpose: HelloProof.Purpose,
    server: HelloProof.Endpoint,
    client: HelloProof.Endpoint
) -> Data {
    let proof = (try? HelloProof.compute(
        secret: secret,
        nonce: nonce,
        purpose: purpose,
        server: server,
        client: client
    )) ?? ""
    let body = "{\"proof\":\"\(proof)\",\"purpose\":\"\(purpose.rawValue)\"}"
    return httpResponseData(
        status: 200,
        headers: ["Content-Type": "application/json", "Cache-Control": "no-store"],
        body: body
    )
}

// MARK: - 1. ListenerOwnership (AC-028)

@Suite("VerifiedConnection: ListenerOwnership (AC-028)")
struct ListenerOwnershipTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    @Test("matching (pid, startTime) passes")
    func matchingOwnerPasses() throws {
        let me = ProcessIdentity(pid: 4242, startTime: t0)
        let table = FakeProcessTable(records: [.owned(me)])
        let checker = ListenerOwnership(provider: table)
        try checker.verify(port: 18007, expected: me)
        #expect(table.callCount == 1)
        #expect(table.queriedPorts == [18007])
    }

    @Test("foreign pid refuses")
    func foreignPidRefuses() {
        let me = ProcessIdentity(pid: 4242, startTime: t0)
        let other = ProcessIdentity(pid: 9999, startTime: t0)
        let table = FakeProcessTable(records: [.owned(other)])
        let checker = ListenerOwnership(provider: table)
        #expect(throws: ListenerOwnershipError.self) {
            try checker.verify(port: 18007, expected: me)
        }
    }

    @Test("reused pid with different startTime refuses")
    func pidReuseRefuses() {
        let me = ProcessIdentity(pid: 4242, startTime: t0)
        let reused = ProcessIdentity(pid: 4242, startTime: t0.addingTimeInterval(5))
        let table = FakeProcessTable(records: [.owned(reused)])
        let checker = ListenerOwnership(provider: table)
        #expect(throws: ListenerOwnershipError.self) {
            try checker.verify(port: 18007, expected: me)
        }
    }

    @Test("missing listener refuses")
    func missingListenerRefuses() {
        let me = ProcessIdentity(pid: 4242, startTime: t0)
        let table = FakeProcessTable(records: [])
        let checker = ListenerOwnership(provider: table)
        #expect(throws: ListenerOwnershipError.self) {
            try checker.verify(port: 18007, expected: me)
        }
    }

    @Test("unreadable / EPERM / root-owned listener refuses as unknown owner")
    func unreadableListenerRefuses() {
        let me = ProcessIdentity(pid: 4242, startTime: t0)
        let table = FakeProcessTable(records: [.unreadable])
        let checker = ListenerOwnership(provider: table)
        #expect(throws: ListenerOwnershipError.self) {
            try checker.verify(port: 18007, expected: me)
        }

        let epermTable = FakeProcessTable(error: POSIXError(.EPERM))
        let epermChecker = ListenerOwnership(provider: epermTable)
        #expect(throws: ListenerOwnershipError.self) {
            try epermChecker.verify(port: 18007, expected: me)
        }
    }

    @Test("mixed listeners (backend + foreign pid on same port) refuses")
    func mixedListenersRefuse() {
        let me = ProcessIdentity(pid: 4242, startTime: t0)
        let foreign = ProcessIdentity(pid: 7777, startTime: t0)
        let table = FakeProcessTable(records: [.owned(me), .owned(foreign)])
        let checker = ListenerOwnership(provider: table)
        #expect(throws: ListenerOwnershipError.self) {
            try checker.verify(port: 18007, expected: me)
        }
    }

    @Test("3 consecutive reconnects count 3 ownership checks")
    func threeReconnectsCountThreeChecks() async throws {
        let secret = AppSecret.generate()
        let me = ProcessIdentity(pid: 4242, startTime: t0)
        let table = FakeProcessTable(records: [.owned(me)])
        let checker = ListenerOwnership(provider: table)
        let server = HelloProof.Endpoint(host: "127.0.0.1", port: 18007)
        let client = HelloProof.Endpoint(host: "127.0.0.1", port: 54321)

        let conn = VerifiedConnection(
            port: 18007,
            secret: secret,
            expectedOwner: me,
            ownership: checker
        ) { _, _, opts in
            FakeLoopbackTransport(options: opts, remoteEndpoint: server, localEndpoint: client) { raw, _, _ in
                if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                    return validHelloResponse(secret: secret, nonce: n, purpose: purpose, server: server, client: client)
                }
                return httpResponseData(status: 200, body: "{}")
            }
        }

        for _ in 0..<3 {
            _ = try await conn.verifyForRequest(purpose: .http)
            await conn.close()
        }
        #expect(table.callCount == 3)
    }
}

// MARK: - 2. VerifiedConnection + LoopbackHTTP + LoopbackWebSocket (AC-020, AC-026, AC-029, AC-030a)

@Suite("VerifiedConnection: Handshake & Transport (AC-020, AC-026, AC-029, AC-030a)")
struct VerifiedConnectionTests {
    private let port: UInt16 = 18007
    private var expectedErrorText: String {
        "This isn't the Sentinel Eye video engine on port \(port)"
    }
    private let serverEndpoint = HelloProof.Endpoint(host: "127.0.0.1", port: 18007)
    private let clientEndpoint = HelloProof.Endpoint(host: "127.0.0.1", port: 51234)
    private let secretCookie = "se_session=super-secret-cookie-value-99"

    private func makeConnection(
        secret: AppSecret,
        remote: HelloProof.Endpoint? = nil,
        local: HelloProof.Endpoint? = nil,
        useNilLocal: Bool = false,
        helloTimeout: Duration = .seconds(1),
        recorder: TransportRecorder = TransportRecorder(),
        responder: @escaping FakeLoopbackTransport.Responder
    ) -> VerifiedConnection {
        let remoteEp = remote ?? serverEndpoint
        let localEp: HelloProof.Endpoint? = useNilLocal ? nil : (local ?? clientEndpoint)
        return VerifiedConnection(
            port: port,
            secret: secret,
            helloTimeout: helloTimeout,
            transportFactory: { _, _, opts in
                let t = FakeLoopbackTransport(
                    options: opts,
                    remoteEndpoint: remoteEp,
                    localEndpoint: localEp,
                    responder: responder
                )
                recorder.add(t)
                return t
            }
        )
    }

    @Test("nothing written before .ready, preferNoProxies is true, TLS is false")
    func transportOptionsAndReadyOrdering() async throws {
        let secret = AppSecret.generate()
        let recorder = TransportRecorder()
        let conn = makeConnection(secret: secret, recorder: recorder) { raw, _, _ in
            if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                return validHelloResponse(
                    secret: secret,
                    nonce: n,
                    purpose: purpose,
                    server: self.serverEndpoint,
                    client: self.clientEndpoint
                )
            }
            return httpResponseData(status: 200, body: "{\"ok\":true}")
        }

        let http = LoopbackHTTP(connection: conn)
        let resp = try await http.send(LoopbackHTTPRequest(path: "/api/status"), cookie: secretCookie)
        #expect(resp.status == 200)
        #expect(recorder.transports.count == 1)

        let t = recorder.transports[0]
        #expect(t.options.preferNoProxies == true)
        #expect(t.options.useTLS == false)
        #expect(t.sentBeforeReady.isEmpty)
    }

    @Test("hello sent first with NO Cookie, NO X-Sentinel-App, NO Authorization")
    func helloCarriesNoCredentials() async throws {
        let secret = AppSecret.generate()
        let recorder = TransportRecorder()
        let conn = makeConnection(secret: secret, recorder: recorder) { raw, _, _ in
            if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                return validHelloResponse(
                    secret: secret,
                    nonce: n,
                    purpose: purpose,
                    server: self.serverEndpoint,
                    client: self.clientEndpoint
                )
            }
            return httpResponseData(status: 200, body: "{\"ok\":true}")
        }

        let http = LoopbackHTTP(connection: conn)
        _ = try await http.send(
            LoopbackHTTPRequest(
                path: "/api/auth/me",
                headers: ["Authorization": "Bearer should-not-be-on-hello"]
            ),
            appSecretHeader: true,
            cookie: secretCookie
        )

        let sent = recorder.transports[0].sentStrings
        #expect(sent.count == 2)
        let helloReq = sent[0]
        #expect(helloReq.hasPrefix("GET /api/app/hello?"))
        #expect(!rawContainsCredential(helloReq, secret: secret, cookie: secretCookie))

        let apiReq = sent[1]
        #expect(apiReq.contains("X-Sentinel-App: \(secret.rawValue)"))
        #expect(apiReq.contains(secretCookie))
    }

    @Test("1 s timeout fails closed with zero credential bytes")
    func helloTimeoutFailsClosed() async {
        let secret = AppSecret.generate()
        let recorder = TransportRecorder()
        let conn = makeConnection(secret: secret, helloTimeout: .seconds(1), recorder: recorder) { _, _, _ in
            // Never queue a response; simulate a stalled squatter.
            try await Task.sleep(for: .seconds(5))
            return Data()
        }

        let http = LoopbackHTTP(connection: conn)
        do {
            _ = try await http.send(LoopbackHTTPRequest(path: "/api/auth/me"), cookie: secretCookie)
            Issue.record("expected timeout failure")
        } catch {
            #expect(recorder.allSentStrings.allSatisfy { !rawContainsCredential($0, secret: secret, cookie: secretCookie) })
        }
    }

    @Test("all bad hello outcomes fail closed with zero credential bytes and AC-020 error text")
    func badHelloOutcomesFailClosed() async {
        let secret = AppSecret.generate()
        let cases: [(String, Bool, HelloProof.Endpoint?, @Sendable (String) -> Data)] = [
            ("non-200 500", false, nil, { _ in httpResponseData(status: 500, reason: "Err", body: "boom") }),
            ("404", false, nil, { _ in httpResponseData(status: 404, reason: "Not Found", body: "nope") }),
            ("302 redirect", false, nil, { _ in httpResponseData(status: 302, reason: "Found", headers: ["Location": "http://127.0.0.1:18007/api/auth/me"]) }),
            ("malformed JSON", false, nil, { _ in httpResponseData(status: 200, body: "{not-json") }),
            ("wrong purpose", false, nil, { raw in
                guard let (n, _) = parseHelloQuery(from: raw) else { return Data() }
                let proof = (try? HelloProof.compute(
                    secret: secret, nonce: n, purpose: .ws,
                    server: self.serverEndpoint, client: self.clientEndpoint
                )) ?? ""
                return httpResponseData(status: 200, body: "{\"proof\":\"\(proof)\",\"purpose\":\"ws\"}")
            }),
            ("v1-label proof", false, nil, { raw in
                guard let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) else { return Data() }
                let v1 = computeV1Proof(secret: secret, nonce: n, purpose: purpose)
                return httpResponseData(status: 200, body: "{\"proof\":\"\(v1)\",\"purpose\":\"\(p)\"}")
            }),
            ("wrong proof", false, nil, { raw in
                guard let (_, p) = parseHelloQuery(from: raw) else { return Data() }
                return httpResponseData(status: 200, body: "{\"proof\":\"\(String(repeating: "A", count: 43))\",\"purpose\":\"\(p)\"}")
            }),
            ("nil local endpoint", true, nil, { raw in
                guard let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) else { return Data() }
                return validHelloResponse(
                    secret: secret, nonce: n, purpose: purpose,
                    server: self.serverEndpoint, client: self.clientEndpoint
                )
            }),
            ("mismatched endpoint (relay)", false, HelloProof.Endpoint(host: "127.0.0.1", port: 59999), { raw in
                guard let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) else { return Data() }
                // Server saw client port 51234, but client's local endpoint is 59999 (relay in the middle).
                return validHelloResponse(
                    secret: secret, nonce: n, purpose: purpose,
                    server: self.serverEndpoint, client: self.clientEndpoint
                )
            }),
        ]

        for (label, useNilLocal, localOverride, makeResp) in cases {
            let recorder = TransportRecorder()
            let conn = makeConnection(
                secret: secret,
                local: localOverride,
                useNilLocal: useNilLocal,
                recorder: recorder
            ) { raw, _, _ in
                makeResp(raw)
            }
            let http = LoopbackHTTP(connection: conn)
            do {
                _ = try await http.send(LoopbackHTTPRequest(path: "/api/auth/me"), cookie: secretCookie)
                Issue.record("case '\(label)' unexpectedly succeeded")
            } catch let err as VerifiedConnectionError {
                #expect(err.description == expectedErrorText, "case '\(label)' error text mismatch: \(err.description)")
                #expect(
                    recorder.allSentStrings.allSatisfy { !rawContainsCredential($0, secret: secret, cookie: secretCookie) },
                    "case '\(label)' leaked credentials!"
                )
            } catch {
                Issue.record("case '\(label)' threw unexpected error type: \(error)")
            }
        }
    }

    @Test("valid v2 proof allows credentialed HTTP request on that SAME connection")
    func validV2ProofReusesSameConnection() async throws {
        let secret = AppSecret.generate()
        let recorder = TransportRecorder()
        let conn = makeConnection(secret: secret, recorder: recorder) { raw, _, _ in
            if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                return validHelloResponse(
                    secret: secret, nonce: n, purpose: purpose,
                    server: self.serverEndpoint, client: self.clientEndpoint
                )
            }
            return httpResponseData(status: 200, body: "{\"ok\":true}")
        }

        let http = LoopbackHTTP(connection: conn)
        let r1 = try await http.send(LoopbackHTTPRequest(path: "/api/auth/me"), cookie: secretCookie)
        let r2 = try await http.send(LoopbackHTTPRequest(path: "/api/status"), cookie: secretCookie)
        #expect(r1.status == 200)
        #expect(r2.status == 200)
        #expect(recorder.transports.count == 1)
    }

    @Test("closed connection forces new connection, fresh nonce, and new hello before next credentialed request")
    func closedConnectionForcesNewHello() async throws {
        let secret = AppSecret.generate()
        let recorder = TransportRecorder()
        let conn = makeConnection(secret: secret, recorder: recorder) { raw, _, _ in
            if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                return validHelloResponse(
                    secret: secret, nonce: n, purpose: purpose,
                    server: self.serverEndpoint, client: self.clientEndpoint
                )
            }
            return httpResponseData(status: 200, body: "{\"ok\":true}")
        }

        let http = LoopbackHTTP(connection: conn)
        _ = try await http.send(LoopbackHTTPRequest(path: "/api/auth/me"), cookie: secretCookie)
        await conn.close()
        _ = try await http.send(LoopbackHTTPRequest(path: "/api/auth/me"), cookie: secretCookie)

        #expect(recorder.transports.count == 2)
        let n1 = parseHelloQuery(from: recorder.transports[0].sentStrings[0])?.nonce
        let n2 = parseHelloQuery(from: recorder.transports[1].sentStrings[0])?.nonce
        #expect(n1 != nil && n2 != nil && n1 != n2)
        #expect(!rawContainsCredential(recorder.transports[1].sentStrings[0], secret: secret, cookie: secretCookie))
    }

    @Test("WebSocket upgrade runs p=ws hello on the SAME connection first")
    func webSocketUpgradeRunsWsHelloFirst() async throws {
        let secret = AppSecret.generate()
        let recorder = TransportRecorder()
        let conn = makeConnection(secret: secret, recorder: recorder) { raw, _, _ in
            if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                return validHelloResponse(
                    secret: secret, nonce: n, purpose: purpose,
                    server: self.serverEndpoint, client: self.clientEndpoint
                )
            }
            let wsKey = raw.split(separator: "\r\n").dropFirst().compactMap { line -> String? in
                guard let colon = line.firstIndex(of: ":") else { return nil }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                guard name == "sec-websocket-key" else { return nil }
                return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }.first ?? ""
            let acceptDigest = Insecure.SHA1.hash(
                data: Data((wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
            )
            let acceptValue = Data(acceptDigest).base64EncodedString()
            return httpResponseData(
                status: 101,
                reason: "Switching Protocols",
                headers: [
                    "Upgrade": "websocket",
                    "Connection": "Upgrade",
                    "Sec-WebSocket-Accept": acceptValue,
                ]
            )
        }

        let ws = LoopbackWebSocket(connection: conn)
        let resp = try await ws.connect(path: "/ws?src=ch1_sub", cookie: secretCookie)
        #expect(resp.status == 101)
        #expect(recorder.transports.count == 1)

        let sent = recorder.transports[0].sentStrings
        #expect(sent.count == 2)
        let hello = parseHelloQuery(from: sent[0])
        #expect(hello?.purpose == "ws")
        #expect(!rawContainsCredential(sent[0], secret: secret, cookie: secretCookie))
        #expect(sent[1].contains("Upgrade: websocket"))
        #expect(sent[1].contains("X-Sentinel-App: \(secret.rawValue)"))
        #expect(sent[1].contains(secretCookie))
    }

    @Test("100 consecutive nonces are distinct and canonical unpadded base64url")
    func hundredNoncesDistinctAndCanonical() async throws {
        let secret = AppSecret.generate()
        let recorder = TransportRecorder()
        let conn = makeConnection(secret: secret, recorder: recorder) { raw, _, _ in
            if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                return validHelloResponse(
                    secret: secret, nonce: n, purpose: purpose,
                    server: self.serverEndpoint, client: self.clientEndpoint
                )
            }
            return httpResponseData(status: 200, body: "{}")
        }

        var seen = Set<String>()
        for _ in 0..<100 {
            _ = try await conn.verifyForRequest(purpose: .http)
            await conn.close()
        }
        for t in recorder.transports {
            guard let first = t.sentStrings.first,
                  let (nonce, _) = parseHelloQuery(from: first)
            else {
                Issue.record("missing hello request")
                return
            }
            #expect(isCanonicalBase64URL32Bytes(nonce), "non-canonical nonce: \(nonce)")
            seen.insert(nonce)
        }
        #expect(seen.count == 100)
    }
}

// MARK: - 3. Static source checks (AC-020, AC-030)

@Suite("VerifiedConnection: Static source checks")
struct VerifiedConnectionStaticChecksTests {
    @Test("API/*.swift and Security/*.swift contain zero URLSession, URLRequest, web view, and zero memcmp outside ConstantTime.swift")
    func staticForbiddenAPIScan() throws {
        let root = repoRootURL()
        let fm = FileManager.default
        let dirs = [
            root.appendingPathComponent("mac/SentinelCore/Sources/SentinelCore/API"),
            root.appendingPathComponent("mac/SentinelCore/Sources/SentinelCore/Security"),
        ]
        let forbidden = ["URLSession", "URLRequest", "WK" + "WebView"]
        var scannedFiles = 0

        for dir in dirs {
            guard fm.fileExists(atPath: dir.path) else { continue }
            let items = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "swift" }
            for url in items {
                scannedFiles += 1
                let content = try String(contentsOf: url, encoding: .utf8)
                for token in forbidden {
                    #expect(!content.contains(token), "forbidden \(token) found in \(url.lastPathComponent)")
                }
                if url.lastPathComponent != "ConstantTime.swift" {
                    #expect(!content.contains("memcmp("), "forbidden memcmp( found in \(url.lastPathComponent)")
                }
            }
        }
        #expect(scannedFiles > 0)
    }
}
