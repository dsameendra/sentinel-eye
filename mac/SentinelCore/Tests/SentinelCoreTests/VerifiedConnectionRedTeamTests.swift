// U-92 red-team regression tests (companion to frozen VerifiedConnectionTests.swift).
//
// Covers the U-92 red-team audit findings:
//   [HIGH 1] Chunked integer overflow & bounds (7fffffffffffffff, +1, non-hex, oversized Content-Length / chunked body).
//   [HIGH 2] Concurrent LoopbackHTTP.send serialization (at most 1 request in flight per transport).
//   [HIGH 3] ListenerOwnership fail-closed on .unreadable (note: LibprocProcessTable has no injectable stderr/lsof seam; reported).
//   [MEDIUM 4] CRLF / NUL header smuggling & suppressed header bypass (trailing whitespace, Transfer-Encoding).
//   [MEDIUM 6] LoopbackWebSocket.connect validates Upgrade, Connection, and Sec-WebSocket-Accept.
//   [MEDIUM 7] VerifiedConnection enforces loopback-only host and transport.options (preferNoProxies == true, useTLS == false).

import CryptoKit
import Foundation
import Testing

@testable import SentinelCore

// MARK: - Helpers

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

private func extractHeaderValue(_ name: String, from rawRequest: String) -> String? {
    let target = name.lowercased()
    for line in rawRequest.split(separator: "\r\n").dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { continue }
        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        if key == target {
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
    }
    return nil
}

private func expectedWebSocketAccept(for key: String) -> String {
    let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    let digest = Insecure.SHA1.hash(data: Data((key + guid).utf8))
    return Data(digest).base64EncodedString()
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

private func httpResponseData(
    status: Int,
    reason: String = "OK",
    headers: [String: String] = [:],
    body: String = ""
) -> Data {
    var hdrs = headers
    if hdrs["Content-Length"] == nil && hdrs["Transfer-Encoding"] == nil {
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

// MARK: - Fake Loopback Transport

private final class RedTeamFakeTransport: LoopbackTransport, @unchecked Sendable {
    typealias Responder = @Sendable (_ rawRequest: String, _ requestIndex: Int, _ transport: RedTeamFakeTransport) async throws -> [Data]

    private let lock = NSLock()
    let options: LoopbackTransportOptions
    private var _state: LoopbackTransportState = .setup
    private let _remoteEndpoint: HelloProof.Endpoint?
    private let _localEndpoint: HelloProof.Endpoint?
    private var _sentRequests: [Data] = []
    private var _responseChunks: [Data] = []
    private var _closed = false
    private var _inFlight = 0
    private var _maxInFlight = 0
    private var _totalBytesReturned = 0
    private let responder: Responder

    init(
        options: LoopbackTransportOptions,
        remoteEndpoint: HelloProof.Endpoint? = HelloProof.Endpoint(host: "127.0.0.1", port: 18007),
        localEndpoint: HelloProof.Endpoint? = HelloProof.Endpoint(host: "127.0.0.1", port: 51234),
        responder: @escaping Responder
    ) {
        self.options = options
        self._remoteEndpoint = remoteEndpoint
        self._localEndpoint = localEndpoint
        self.responder = responder
    }

    var state: LoopbackTransportState { lock.withLock { _state } }
    var remoteEndpoint: HelloProof.Endpoint? { _remoteEndpoint }
    var localEndpoint: HelloProof.Endpoint? { _localEndpoint }
    var sentRequests: [Data] { lock.withLock { _sentRequests } }
    var sentStrings: [String] { sentRequests.map { String(decoding: $0, as: UTF8.self) } }
    var isClosed: Bool { lock.withLock { _closed } }
    var maxInFlight: Int { lock.withLock { _maxInFlight } }
    var totalBytesReturned: Int { lock.withLock { _totalBytesReturned } }

    func start() async throws {
        lock.withLock { _state = .ready }
    }

    func send(_ data: Data) async throws {
        let (index, isReady) = lock.withLock { () -> (Int, Bool) in
            let ready = (_state == .ready)
            let idx = _sentRequests.count
            _sentRequests.append(data)
            _inFlight += 1
            if _inFlight > _maxInFlight {
                _maxInFlight = _inFlight
            }
            return (idx, ready)
        }
        guard isReady else {
            throw VerifiedConnectionError.invalidRequest("write before .ready")
        }

        let raw = String(decoding: data, as: UTF8.self)
        let chunks = try await responder(raw, index, self)
        lock.withLock {
            _responseChunks.append(contentsOf: chunks)
        }
    }

    func receive(maximumLength: Int) async throws -> Data {
        let next = lock.withLock { () -> Data? in
            guard !_responseChunks.isEmpty else { return nil }
            let chunk = _responseChunks.removeFirst()
            _totalBytesReturned += chunk.count
            if _responseChunks.isEmpty && _inFlight > 0 {
                _inFlight -= 1
            }
            return chunk
        }
        if let next {
            return next
        }
        throw VerifiedConnectionError.connectionClosed
    }

    func close() async {
        lock.withLock {
            _closed = true
            _state = .cancelled
        }
    }
}

private final class RedTeamTransportRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _transports: [RedTeamFakeTransport] = []

    var transports: [RedTeamFakeTransport] { lock.withLock { _transports } }
    func add(_ t: RedTeamFakeTransport) { lock.withLock { _transports.append(t) } }
    var allSentStrings: [String] { transports.flatMap(\.sentStrings) }
}

private final class StreamChunkTransport: LoopbackTransport, @unchecked Sendable {
    private let lock = NSLock()
    let options: LoopbackTransportOptions = LoopbackTransportOptions()
    private var _state: LoopbackTransportState = .ready
    private var chunks: [Data]
    private var _bytesReturned = 0
    private let hardLimitBytes: Int

    init(chunks: [Data], hardLimitBytes: Int) {
        self.chunks = chunks
        self.hardLimitBytes = hardLimitBytes
    }

    var state: LoopbackTransportState { lock.withLock { _state } }
    var remoteEndpoint: HelloProof.Endpoint? { HelloProof.Endpoint(host: "127.0.0.1", port: 18007) }
    var localEndpoint: HelloProof.Endpoint? { HelloProof.Endpoint(host: "127.0.0.1", port: 51234) }
    var bytesReturned: Int { lock.withLock { _bytesReturned } }

    func start() async throws {}
    func send(_ data: Data) async throws {}

    func receive(maximumLength: Int) async throws -> Data {
        try lock.withLock {
            guard !chunks.isEmpty else {
                throw VerifiedConnectionError.connectionClosed
            }
            let next = chunks.removeFirst()
            _bytesReturned += next.count
            if _bytesReturned > hardLimitBytes {
                throw VerifiedConnectionError.invalidRequest("test hard limit exceeded without parser cap")
            }
            return next
        }
    }

    func close() async {
        lock.withLock { _state = .cancelled }
    }
}

// MARK: - [HIGH 1] Chunked integer overflow & bounds

@Suite("VerifiedConnection Red-Team: [HIGH 1] HTTPWireParser chunked overflow & bounds")
struct HTTPWireParserRedTeamTests {
    @Test("chunk size 7fffffffffffffff throws cleanly instead of overflowing")
    func chunkSizeInt64MaxThrows() async {
        let raw = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7fffffffffffffff\r\nabc\r\n0\r\n\r\n".utf8)
        let transport = StreamChunkTransport(chunks: [raw], hardLimitBytes: 1024 * 1024)
        await #expect(throws: (any Error).self) {
            _ = try await HTTPWireParser.readResponse(from: transport, port: 18007)
        }
    }

    @Test("chunk size with leading + sign throws")
    func chunkSizeLeadingPlusThrows() async {
        let raw = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n+1\r\na\r\n0\r\n\r\n".utf8)
        let transport = StreamChunkTransport(chunks: [raw], hardLimitBytes: 1024 * 1024)
        await #expect(throws: (any Error).self) {
            _ = try await HTTPWireParser.readResponse(from: transport, port: 18007)
        }
    }

    @Test("chunk size with non-hex characters throws")
    func chunkSizeNonHexThrows() async {
        let raw = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1g\r\na\r\n0\r\n\r\n".utf8)
        let transport = StreamChunkTransport(chunks: [raw], hardLimitBytes: 1024 * 1024)
        await #expect(throws: (any Error).self) {
            _ = try await HTTPWireParser.readResponse(from: transport, port: 18007)
        }
    }

    @Test("oversized Content-Length beyond cap throws without buffering past cap")
    func oversizedContentLengthThrows() async {
        let oneMiB = Data(repeating: 0x41, count: 1024 * 1024)
        let capBytes = 64 * 1024 * 1024
        var chunks: [Data] = [Data("HTTP/1.1 200 OK\r\nContent-Length: 268435456\r\n\r\n".utf8)]
        for _ in 0..<66 {
            chunks.append(oneMiB)
        }
        let transport = StreamChunkTransport(chunks: chunks, hardLimitBytes: capBytes + 2 * 1024 * 1024)
        do {
            _ = try await HTTPWireParser.readResponse(from: transport, port: 18007)
            Issue.record("expected oversized Content-Length to throw")
        } catch let err as VerifiedConnectionError {
            #expect(err != .invalidRequest("test hard limit exceeded without parser cap"))
            #expect(transport.bytesReturned <= capBytes)
        } catch {
            #expect(transport.bytesReturned <= capBytes)
        }
    }

    @Test("oversized chunked body beyond cap throws without buffering past cap")
    func oversizedChunkedBodyThrows() async {
        let oneMiB = Data(repeating: 0x42, count: 1024 * 1024)
        let capBytes = 64 * 1024 * 1024
        var chunks: [Data] = [Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)]
        for _ in 0..<66 {
            var frame = Data("100000\r\n".utf8)
            frame.append(oneMiB)
            frame.append(contentsOf: "\r\n".utf8)
            chunks.append(frame)
        }
        chunks.append(Data("0\r\n\r\n".utf8))
        // Allow one 1 MiB chunk read-ahead plus HTTP header and chunk framing bytes,
        // while still failing strictly before the full 66 MiB stream is consumed.
        let readLimitBytes = capBytes + 2 * 1024 * 1024
        let transport = StreamChunkTransport(chunks: chunks, hardLimitBytes: readLimitBytes)
        do {
            _ = try await HTTPWireParser.readResponse(from: transport, port: 18007)
            Issue.record("expected oversized chunked body to throw")
        } catch let err as VerifiedConnectionError {
            #expect(err != .invalidRequest("test hard limit exceeded without parser cap"))
            #expect(transport.bytesReturned < readLimitBytes)
        } catch {
            #expect(transport.bytesReturned < readLimitBytes)
        }
    }
}

// MARK: - [HIGH 2] Concurrent LoopbackHTTP.send serialization

@Suite("VerifiedConnection Red-Team: [HIGH 2] Concurrent LoopbackHTTP.send serialization")
struct LoopbackHTTPConcurrencyRedTeamTests {
    private let serverEndpoint = HelloProof.Endpoint(host: "127.0.0.1", port: 18007)
    private let clientEndpoint = HelloProof.Endpoint(host: "127.0.0.1", port: 51234)

    @Test("two concurrent http.send calls never overlap on the same transport")
    func concurrentSendIsSerialized() async throws {
        let secret = AppSecret.generate()
        let recorder = RedTeamTransportRecorder()
        let conn = VerifiedConnection(port: 18007, secret: secret) { _, _, opts in
            let t = RedTeamFakeTransport(
                options: opts,
                remoteEndpoint: self.serverEndpoint,
                localEndpoint: self.clientEndpoint
            ) { raw, _, _ in
                if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                    return [validHelloResponse(
                        secret: secret,
                        nonce: n,
                        purpose: purpose,
                        server: self.serverEndpoint,
                        client: self.clientEndpoint
                    )]
                }
                // Hold the request briefly so unserialized concurrent calls overlap on the wire.
                try await Task.sleep(for: .milliseconds(80))
                let path = raw.split(separator: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                return [httpResponseData(status: 200, body: path)]
            }
            recorder.add(t)
            return t
        }

        let http = LoopbackHTTP(connection: conn)
        async let r1 = http.send(LoopbackHTTPRequest(path: "/api/one"))
        async let r2 = http.send(LoopbackHTTPRequest(path: "/api/two"))
        let (res1, res2) = try await (r1, r2)

        #expect(res1.status == 200)
        #expect(res2.status == 200)
        #expect(String(decoding: res1.body, as: UTF8.self) == "/api/one")
        #expect(String(decoding: res2.body, as: UTF8.self) == "/api/two")
        #expect(recorder.transports.count == 1)
        #expect(recorder.transports[0].maxInFlight == 1)
    }
}

// MARK: - [HIGH 3] ListenerOwnership fail-closed on .unreadable

@Suite("VerifiedConnection Red-Team: [HIGH 3] ListenerOwnership fail-closed")
struct ListenerOwnershipRedTeamTests {
    private struct StaticTable: ProcessTableProviding {
        let records: [ListenerOwnerRecord]
        func tcpListeners(onPort port: UInt16) throws -> [ListenerOwnerRecord] { records }
    }

    @Test("unreadable record alone or alongside owned record throws notOwned")
    func unreadableRecordsFailClosed() {
        let me = ProcessIdentity(pid: 4242, startTime: Date(timeIntervalSince1970: 1_700_000_000))
        let onlyUnreadable = ListenerOwnership(provider: StaticTable(records: [.unreadable]))
        #expect(throws: ListenerOwnershipError.self) {
            try onlyUnreadable.verify(port: 18007, expected: me)
        }

        let mixed = ListenerOwnership(provider: StaticTable(records: [.owned(me), .unreadable]))
        #expect(throws: ListenerOwnershipError.self) {
            try mixed.verify(port: 18007, expected: me)
        }
    }

    // GAP NOTE: LibprocProcessTable currently exposes only `public init()` and
    // `public func tcpListeners(onPort port: UInt16) throws -> [ListenerOwnerRecord]`,
    // with no injectable parser/runner seam for stderr or malformed `p` lines (and
    // setenv is disallowed in tests). Adding a seam is reported to the caller.
}

// MARK: - [MEDIUM 4] CRLF / header smuggling & suppressed bypass

@Suite("VerifiedConnection Red-Team: [MEDIUM 4] CRLF smuggling & suppressed header bypass")
struct LoopbackHTTPSmugglingRedTeamTests {
    private let serverEndpoint = HelloProof.Endpoint(host: "127.0.0.1", port: 18007)
    private let clientEndpoint = HelloProof.Endpoint(host: "127.0.0.1", port: 51234)
    private let secretCookie = "se_session=secret-cookie-value-42"

    private func makeVerifiedConnection(
        host: String = "127.0.0.1",
        secret: AppSecret,
        recorder: RedTeamTransportRecorder
    ) -> VerifiedConnection {
        VerifiedConnection(host: host, port: 18007, secret: secret) { _, _, opts in
            let t = RedTeamFakeTransport(
                options: opts,
                remoteEndpoint: self.serverEndpoint,
                localEndpoint: self.clientEndpoint
            ) { raw, _, _ in
                if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                    return [validHelloResponse(
                        secret: secret,
                        nonce: n,
                        purpose: purpose,
                        server: self.serverEndpoint,
                        client: self.clientEndpoint
                    )]
                }
                return [httpResponseData(status: 200, body: "{}")]
            }
            recorder.add(t)
            return t
        }
    }

    @Test("rejects CR, LF, and NUL in method, path, header keys/values, cookie, and host")
    func rejectsControlCharsInRequestFields() async {
        let secret = AppSecret.generate()
        let cases: [(String, String, LoopbackHTTPRequest, String?)] = [
            ("method CR", "127.0.0.1", LoopbackHTTPRequest(method: "GET\r", path: "/api/status"), nil),
            ("method LF", "127.0.0.1", LoopbackHTTPRequest(method: "GET\nX-Evil: 1", path: "/api/status"), nil),
            ("method NUL", "127.0.0.1", LoopbackHTTPRequest(method: "GET\0", path: "/api/status"), nil),
            ("path CRLF", "127.0.0.1", LoopbackHTTPRequest(path: "/api/status\r\nX-Evil: 1"), nil),
            ("path LF", "127.0.0.1", LoopbackHTTPRequest(path: "/api/status\nX-Evil: 1"), nil),
            ("path NUL", "127.0.0.1", LoopbackHTTPRequest(path: "/api/status\0"), nil),
            ("header key CRLF", "127.0.0.1", LoopbackHTTPRequest(path: "/api/status", headers: ["X-A\r\nX-B": "1"]), nil),
            ("header key NUL", "127.0.0.1", LoopbackHTTPRequest(path: "/api/status", headers: ["X-A\0": "1"]), nil),
            ("header value CRLF", "127.0.0.1", LoopbackHTTPRequest(path: "/api/status", headers: ["X-A": "1\r\nX-Evil: 2"]), nil),
            ("header value LF", "127.0.0.1", LoopbackHTTPRequest(path: "/api/status", headers: ["X-A": "1\n2"]), nil),
            ("header value NUL", "127.0.0.1", LoopbackHTTPRequest(path: "/api/status", headers: ["X-A": "1\02"]), nil),
            ("cookie CRLF", "127.0.0.1", LoopbackHTTPRequest(path: "/api/status"), "se_session=abc\r\nX-Evil: 1"),
            ("cookie LF", "127.0.0.1", LoopbackHTTPRequest(path: "/api/status"), "se_session=abc\nX-Evil: 1"),
            ("cookie NUL", "127.0.0.1", LoopbackHTTPRequest(path: "/api/status"), "se_session=abc\0"),
            ("host CRLF", "127.0.0.1\r\nX-Evil: 1", LoopbackHTTPRequest(path: "/api/status"), nil),
            ("host NUL", "127.0.0.1\0", LoopbackHTTPRequest(path: "/api/status"), nil),
        ]

        for (label, host, req, cookie) in cases {
            let recorder = RedTeamTransportRecorder()
            let conn = makeVerifiedConnection(host: host, secret: secret, recorder: recorder)
            let http = LoopbackHTTP(connection: conn)
            do {
                _ = try await http.send(req, cookie: cookie)
                Issue.record("case '\(label)' unexpectedly succeeded")
            } catch {
                // Any non-hello request should never have been sent.
                let nonHello = recorder.allSentStrings.filter { !$0.hasPrefix("GET /api/app/hello?") }
                #expect(nonHello.isEmpty, "case '\(label)' sent injected request on wire")
            }
        }
    }

    @Test("trailing-whitespace X-Sentinel-App and Transfer-Encoding cannot bypass suppressed headers")
    func suppressedHeadersCannotBeBypassed() async throws {
        let secret = AppSecret.generate()
        let recorder = RedTeamTransportRecorder()
        let conn = makeVerifiedConnection(secret: secret, recorder: recorder)
        let http = LoopbackHTTP(connection: conn)

        do {
            _ = try await http.send(
                LoopbackHTTPRequest(
                    path: "/api/status",
                    headers: [
                        "X-Sentinel-App ": "forged-secret",
                        " X-Sentinel-App": "forged-leading",
                        "Transfer-Encoding": "chunked",
                        "Cookie ": "forged=1",
                    ]
                ),
                appSecretHeader: true,
                cookie: secretCookie
            )
        } catch {
            // Rejecting the request outright is also a safe fail-closed outcome.
            return
        }

        let nonHello = recorder.allSentStrings.filter { !$0.hasPrefix("GET /api/app/hello?") }
        #expect(nonHello.count == 1)
        let wire = nonHello[0]
        #expect(!wire.contains("forged-secret"))
        #expect(!wire.contains("forged-leading"))
        #expect(!wire.contains("forged=1"))
        #expect(!wire.lowercased().contains("transfer-encoding:"))
    }
}

// MARK: - [MEDIUM 6] LoopbackWebSocket handshake header validation

@Suite("VerifiedConnection Red-Team: [MEDIUM 6] LoopbackWebSocket 101 validation")
struct LoopbackWebSocketRedTeamTests {
    private let serverEndpoint = HelloProof.Endpoint(host: "127.0.0.1", port: 18007)
    private let clientEndpoint = HelloProof.Endpoint(host: "127.0.0.1", port: 51234)
    private let secretCookie = "se_session=ws-cookie-99"

    private func makeWSConnection(
        secret: AppSecret,
        make101: @escaping @Sendable (_ rawUpgrade: String) -> Data
    ) -> VerifiedConnection {
        VerifiedConnection(port: 18007, secret: secret) { _, _, opts in
            RedTeamFakeTransport(
                options: opts,
                remoteEndpoint: self.serverEndpoint,
                localEndpoint: self.clientEndpoint
            ) { raw, _, _ in
                if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                    return [validHelloResponse(
                        secret: secret,
                        nonce: n,
                        purpose: purpose,
                        server: self.serverEndpoint,
                        client: self.clientEndpoint
                    )]
                }
                return [make101(raw)]
            }
        }
    }

    @Test("rejects 101 missing Sec-WebSocket-Accept")
    func rejectsMissingAccept() async {
        let secret = AppSecret.generate()
        let conn = makeWSConnection(secret: secret) { _ in
            httpResponseData(
                status: 101,
                reason: "Switching Protocols",
                headers: ["Upgrade": "websocket", "Connection": "Upgrade"]
            )
        }
        let ws = LoopbackWebSocket(connection: conn)
        await #expect(throws: (any Error).self) {
            _ = try await ws.connect(path: "/ws?src=ch1_sub", cookie: secretCookie)
        }
    }

    @Test("rejects 101 with wrong Sec-WebSocket-Accept")
    func rejectsWrongAccept() async {
        let secret = AppSecret.generate()
        let conn = makeWSConnection(secret: secret) { _ in
            httpResponseData(
                status: 101,
                reason: "Switching Protocols",
                headers: [
                    "Upgrade": "websocket",
                    "Connection": "Upgrade",
                    "Sec-WebSocket-Accept": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
                ]
            )
        }
        let ws = LoopbackWebSocket(connection: conn)
        await #expect(throws: (any Error).self) {
            _ = try await ws.connect(path: "/ws?src=ch1_sub", cookie: secretCookie)
        }
    }

    @Test("rejects 101 missing Upgrade: websocket")
    func rejectsMissingUpgrade() async {
        let secret = AppSecret.generate()
        let conn = makeWSConnection(secret: secret) { raw in
            let key = extractHeaderValue("Sec-WebSocket-Key", from: raw) ?? ""
            return httpResponseData(
                status: 101,
                reason: "Switching Protocols",
                headers: [
                    "Connection": "Upgrade",
                    "Sec-WebSocket-Accept": expectedWebSocketAccept(for: key),
                ]
            )
        }
        let ws = LoopbackWebSocket(connection: conn)
        await #expect(throws: (any Error).self) {
            _ = try await ws.connect(path: "/ws?src=ch1_sub", cookie: secretCookie)
        }
    }

    @Test("rejects 101 missing Connection: Upgrade")
    func rejectsMissingConnectionUpgrade() async {
        let secret = AppSecret.generate()
        let conn = makeWSConnection(secret: secret) { raw in
            let key = extractHeaderValue("Sec-WebSocket-Key", from: raw) ?? ""
            return httpResponseData(
                status: 101,
                reason: "Switching Protocols",
                headers: [
                    "Upgrade": "websocket",
                    "Sec-WebSocket-Accept": expectedWebSocketAccept(for: key),
                ]
            )
        }
        let ws = LoopbackWebSocket(connection: conn)
        await #expect(throws: (any Error).self) {
            _ = try await ws.connect(path: "/ws?src=ch1_sub", cookie: secretCookie)
        }
    }

    @Test("accepts 101 with valid Upgrade, Connection, and Sec-WebSocket-Accept")
    func acceptsValid101() async throws {
        let secret = AppSecret.generate()
        let conn = makeWSConnection(secret: secret) { raw in
            let key = extractHeaderValue("Sec-WebSocket-Key", from: raw) ?? ""
            return httpResponseData(
                status: 101,
                reason: "Switching Protocols",
                headers: [
                    "Upgrade": "websocket",
                    "Connection": "Upgrade",
                    "Sec-WebSocket-Accept": expectedWebSocketAccept(for: key),
                ]
            )
        }
        let ws = LoopbackWebSocket(connection: conn)
        let resp = try await ws.connect(path: "/ws?src=ch1_sub", cookie: secretCookie)
        #expect(resp.status == 101)
    }
}

// MARK: - [MEDIUM 7] Loopback-only host & transport.options enforcement

@Suite("VerifiedConnection Red-Team: [MEDIUM 7] Loopback host & transport options")
struct VerifiedConnectionBoundsRedTeamTests {
    private let serverEndpoint = HelloProof.Endpoint(host: "127.0.0.1", port: 18007)
    private let clientEndpoint = HelloProof.Endpoint(host: "127.0.0.1", port: 51234)
    private let secretCookie = "se_session=bounds-cookie-77"

    @Test("rejects non-loopback host 203.0.113.10 with zero bytes sent")
    func rejectsNonLoopbackHost() async {
        let secret = AppSecret.generate()
        let recorder = RedTeamTransportRecorder()
        let conn = VerifiedConnection(host: "203.0.113.10", port: 18007, secret: secret) { _, _, opts in
            let t = RedTeamFakeTransport(
                options: opts,
                remoteEndpoint: HelloProof.Endpoint(host: "203.0.113.10", port: 18007),
                localEndpoint: self.clientEndpoint
            ) { raw, _, _ in
                if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                    return [validHelloResponse(
                        secret: secret,
                        nonce: n,
                        purpose: purpose,
                        server: HelloProof.Endpoint(host: "203.0.113.10", port: 18007),
                        client: self.clientEndpoint
                    )]
                }
                return [httpResponseData(status: 200, body: "{}")]
            }
            recorder.add(t)
            return t
        }
        let http = LoopbackHTTP(connection: conn)
        do {
            _ = try await http.send(LoopbackHTTPRequest(path: "/api/auth/me"), cookie: secretCookie)
            Issue.record("expected non-loopback host 203.0.113.10 to be rejected")
        } catch {
            #expect(recorder.allSentStrings.allSatisfy { !rawContainsCredential($0, secret: secret, cookie: secretCookie) })
        }
    }

    @Test("rejects transport factory returning preferNoProxies == false")
    func rejectsFactoryPreferNoProxiesFalse() async {
        let secret = AppSecret.generate()
        let recorder = RedTeamTransportRecorder()
        let conn = VerifiedConnection(port: 18007, secret: secret) { _, _, _ in
            let badOpts = LoopbackTransportOptions(preferNoProxies: false, useTLS: false)
            let t = RedTeamFakeTransport(
                options: badOpts,
                remoteEndpoint: self.serverEndpoint,
                localEndpoint: self.clientEndpoint
            ) { raw, _, _ in
                if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                    return [validHelloResponse(
                        secret: secret,
                        nonce: n,
                        purpose: purpose,
                        server: self.serverEndpoint,
                        client: self.clientEndpoint
                    )]
                }
                return [httpResponseData(status: 200, body: "{}")]
            }
            recorder.add(t)
            return t
        }
        let http = LoopbackHTTP(connection: conn)
        do {
            _ = try await http.send(LoopbackHTTPRequest(path: "/api/auth/me"), cookie: secretCookie)
            Issue.record("expected preferNoProxies == false to be rejected")
        } catch {
            #expect(recorder.allSentStrings.isEmpty)
        }
    }

    @Test("rejects transport factory returning useTLS == true")
    func rejectsFactoryUseTLSTrue() async {
        let secret = AppSecret.generate()
        let recorder = RedTeamTransportRecorder()
        let conn = VerifiedConnection(port: 18007, secret: secret) { _, _, _ in
            let badOpts = LoopbackTransportOptions(preferNoProxies: true, useTLS: true)
            let t = RedTeamFakeTransport(
                options: badOpts,
                remoteEndpoint: self.serverEndpoint,
                localEndpoint: self.clientEndpoint
            ) { raw, _, _ in
                if let (n, p) = parseHelloQuery(from: raw), let purpose = HelloProof.Purpose(rawValue: p) {
                    return [validHelloResponse(
                        secret: secret,
                        nonce: n,
                        purpose: purpose,
                        server: self.serverEndpoint,
                        client: self.clientEndpoint
                    )]
                }
                return [httpResponseData(status: 200, body: "{}")]
            }
            recorder.add(t)
            return t
        }
        let http = LoopbackHTTP(connection: conn)
        do {
            _ = try await http.send(LoopbackHTTPRequest(path: "/api/auth/me"), cookie: secretCookie)
            Issue.record("expected useTLS == true to be rejected")
        } catch {
            #expect(recorder.allSentStrings.isEmpty)
        }
    }
}
