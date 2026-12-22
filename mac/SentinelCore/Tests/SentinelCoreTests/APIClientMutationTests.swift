// U-26 companion mutation-kill & hardening tests.
// Kills survivors M1, M2, M3, M9, M14, M15, M16 and verifies Fix B/C hardening
// (ConnectionDTO redaction and Retry-After validation/clamping).

import Foundation
import Testing

@testable import SentinelCore

// MARK: - Local Fake Transport

private final class MutationScriptedTransport: LoopbackTransport, @unchecked Sendable {
    let options: LoopbackTransportOptions
    let secret: AppSecret
    let serverEndpoint: HelloProof.Endpoint
    let clientEndpoint: HelloProof.Endpoint

    private let lock = NSLock()
    private var _state: LoopbackTransportState = .setup
    private var _sentRequests: [String] = []
    private var _pendingResponses: [Data] = []
    private let responder: @Sendable (String) -> Data

    init(
        options: LoopbackTransportOptions,
        secret: AppSecret,
        serverEndpoint: HelloProof.Endpoint = .init(host: "127.0.0.1", port: 8007),
        clientEndpoint: HelloProof.Endpoint = .init(host: "127.0.0.1", port: 54322),
        responder: @escaping @Sendable (String) -> Data
    ) {
        self.options = options
        self.secret = secret
        self.serverEndpoint = serverEndpoint
        self.clientEndpoint = clientEndpoint
        self.responder = responder
    }

    var state: LoopbackTransportState { lock.withLock { _state } }
    var remoteEndpoint: HelloProof.Endpoint? { serverEndpoint }
    var localEndpoint: HelloProof.Endpoint? { clientEndpoint }
    var sentRequests: [String] { lock.withLock { _sentRequests } }

    func start() async throws { lock.withLock { _state = .ready } }

    func send(_ data: Data) async throws {
        let raw = String(decoding: data, as: UTF8.self)
        lock.withLock { _sentRequests.append(raw) }
        let reply = raw.hasPrefix("GET /api/app/hello?")
            ? buildHelloResponse(rawRequest: raw)
            : responder(raw)
        lock.withLock { _pendingResponses.append(reply) }
    }

    func receive(maximumLength: Int) async throws -> Data {
        lock.withLock {
            guard !_pendingResponses.isEmpty else { return Data() }
            return _pendingResponses.removeFirst()
        }
    }

    func close() async { lock.withLock { _state = .cancelled } }

    private func buildHelloResponse(rawRequest: String) -> Data {
        let firstLine = rawRequest.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        let target = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        let comps = URLComponents(string: "http://127.0.0.1\(target)")
        let nonce = comps?.queryItems?.first(where: { $0.name == "n" })?.value ?? ""
        let purposeRaw = comps?.queryItems?.first(where: { $0.name == "p" })?.value ?? "http"
        let purpose = HelloProof.Purpose(rawValue: purposeRaw) ?? .http
        let proof = (try? HelloProof.compute(
            secret: secret,
            nonce: nonce,
            purpose: purpose,
            server: serverEndpoint,
            client: clientEndpoint
        )) ?? ""
        let body = Data(#"{"proof":"\#(proof)","purpose":"\#(purpose.rawValue)"}"#.utf8)
        return mutationHTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: body)
    }
}

private final class MutationTransportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _transports: [MutationScriptedTransport] = []

    func append(_ t: MutationScriptedTransport) { lock.withLock { _transports.append(t) } }
    var transports: [MutationScriptedTransport] { lock.withLock { _transports } }
}

private func mutationHTTPResponse(
    status: Int,
    reason: String = "OK",
    headers: [String: String] = [:],
    body: Data = Data()
) -> Data {
    var allHeaders = headers
    allHeaders["Content-Length"] = String(body.count)
    var lines = ["HTTP/1.1 \(status) \(reason)"]
    for (k, v) in allHeaders.sorted(by: { $0.key < $1.key }) {
        lines.append("\(k): \(v)")
    }
    var out = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    out.append(body)
    return out
}

private func makeMutationClient(
    secret: AppSecret = .generate(),
    box: MutationTransportBox? = nil,
    responder: @escaping @Sendable (String) -> Data = { _ in
        mutationHTTPResponse(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"go2rtc":true}"#.utf8)
        )
    }
) -> SentinelCoreAPIClient {
    let conn = VerifiedConnection(
        host: "127.0.0.1",
        port: 8007,
        secret: secret,
        helloTimeout: .seconds(2),
        transportFactory: { _, _, options in
            let t = MutationScriptedTransport(options: options, secret: secret, responder: responder)
            box?.append(t)
            return t
        }
    )
    return SentinelCoreAPIClient(connection: conn)
}

private func rawHeaderLines(in rawRequest: String) -> [String] {
    var lines: [String] = []
    for line in rawRequest.components(separatedBy: "\r\n").dropFirst() {
        if line.isEmpty { break }
        lines.append(line)
    }
    return lines
}

private func expectInvalidRequest(
    _ body: () throws -> Void,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    do {
        try body()
        Issue.record("Expected VerifiedConnectionError.invalidRequest", sourceLocation: sourceLocation)
    } catch VerifiedConnectionError.invalidRequest {
        // expected
    } catch {
        Issue.record("Expected VerifiedConnectionError.invalidRequest, got \(error)", sourceLocation: sourceLocation)
    }
}

private func expectInvalidRequestAsync(
    _ body: () async throws -> Void,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    do {
        try await body()
        Issue.record("Expected VerifiedConnectionError.invalidRequest", sourceLocation: sourceLocation)
    } catch VerifiedConnectionError.invalidRequest {
        // expected
    } catch {
        Issue.record("Expected VerifiedConnectionError.invalidRequest, got \(error)", sourceLocation: sourceLocation)
    }
}

// MARK: - Mutation-Kill & Hardening Suite

@Suite("APIClient Mutation Kills")
struct APIClientMutationTests {
    // M1: empty "", ".", and ".." path parameter values throw invalidRequest.
    @Test("M1: rejects empty, dot, and dot-dot path parameter values")
    func rejectsTraversalAndEmptyPathParameters() async {
        let box = MutationTransportBox()
        let client = makeMutationClient(box: box)

        for bad in ["", ".", ".."] {
            expectInvalidRequest {
                _ = try APIEndpoint.authAdminUserDelete.resolvedPath(pathParameters: ["user_id": bad])
            }
            await expectInvalidRequestAsync {
                _ = try await client.send(.authAdminUserDelete, pathParameters: ["user_id": bad])
            }
        }
        #expect(box.transports.isEmpty)
    }

    // M2: omitting a required {...} path parameter throws invalidRequest.
    @Test("M2: rejects omitted required path parameter")
    func rejectsMissingRequiredPathParameter() async {
        let box = MutationTransportBox()
        let client = makeMutationClient(box: box)

        expectInvalidRequest {
            _ = try APIEndpoint.authAdminUserDelete.resolvedPath(pathParameters: [:])
        }
        await expectInvalidRequestAsync {
            _ = try await client.send(.authAdminUserDelete)
        }
        #expect(box.transports.isEmpty)
    }

    // M3: "a/b" is percent-encoded to "a%2Fb", and non-ASCII "café" is percent-encoded (not raw UTF-8).
    @Test("M3: percent-encodes slashes and non-ASCII UTF-8 bytes in path parameters")
    func percentEncodesSlashAndNonASCIIPathParameters() async throws {
        let slashResolved = try APIEndpoint.enhanceJobGet.resolvedPath(pathParameters: ["job_id": "a/b"])
        #expect(slashResolved == "/api/enhance/a%2Fb")

        let utf8Resolved = try APIEndpoint.enhanceJobGet.resolvedPath(pathParameters: ["job_id": "café"])
        #expect(utf8Resolved == "/api/enhance/caf%C3%A9")
        #expect(!utf8Resolved.contains("é"))

        let box = MutationTransportBox()
        let client = makeMutationClient(box: box)
        _ = try await client.send(.enhanceJobGet, pathParameters: ["job_id": "a/b"])
        let requests = try #require(box.transports.first?.sentRequests)
        #expect(requests.count == 2)
        #expect(requests[1].hasPrefix("GET /api/enhance/a%2Fb HTTP/1.1"))
    }

    // M9: JSON detail/code > 512 chars and raw non-JSON body > 512 chars are truncated to <= 512 chars.
    @Test("M9: truncates oversized JSON detail, code, and raw non-JSON error bodies to <= 512 chars")
    func capsOversizedErrorFields() {
        let longCode = String(repeating: "c", count: 1000)
        let longDetail = String(repeating: "d", count: 1000)
        let longRaw = String(repeating: "r", count: 1000)

        let jsonBody = Data(#"{"code":"\#(longCode)","detail":"\#(longDetail)"}"#.utf8)
        let err401 = APIError.from(response: LoopbackHTTPResponse(
            status: 401,
            headers: ["Content-Type": "application/json"],
            body: jsonBody
        ))
        #expect(err401.detail.count <= 512)
        #expect((err401.code?.count ?? 0) <= 512)

        let err404 = APIError.from(response: LoopbackHTTPResponse(
            status: 404,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"detail":"\#(longDetail)"}"#.utf8)
        ))
        #expect(err404.detail.count <= 512)

        let err429 = APIError.from(response: LoopbackHTTPResponse(
            status: 429,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"code":"\#(longCode)","detail":"\#(longDetail)"}"#.utf8)
        ))
        #expect(err429.detail.count <= 512)
        #expect((err429.code?.count ?? 0) <= 512)

        let errRaw = APIError.from(response: LoopbackHTTPResponse(
            status: 500,
            headers: ["Content-Type": "text/plain"],
            body: Data(longRaw.utf8)
        ))
        #expect(errRaw.detail.count <= 512)
    }

    // M14: caller passing Origin and Referer (including mixed case) has them stripped before reaching wire.
    @Test("M14: strips Origin and Referer headers case-insensitively before sending")
    func stripsOriginAndRefererOnWire() async throws {
        let box = MutationTransportBox()
        let client = makeMutationClient(box: box)

        _ = try await client.send(
            .status,
            headers: [
                "Origin": "https://evil.example",
                "oRiGiN": "https://evil2.example",
                "Referer": "https://evil.example/path",
                "rEfErEr": "https://evil2.example/path",
                "X-Allowed": "yes",
            ]
        )

        let requests = try #require(box.transports.first?.sentRequests)
        #expect(requests.count == 2)
        for req in requests {
            let names = rawHeaderLines(in: req).compactMap { line -> String? in
                guard let idx = line.firstIndex(of: ":") else { return nil }
                return line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
            }
            #expect(!names.contains("origin"))
            #expect(!names.contains("referer"))
        }
        let apiLines = rawHeaderLines(in: requests[1])
        #expect(apiLines.contains(where: { $0.lowercased() == "x-allowed: yes" }))
    }

    // M15: header key containing colon/space or empty header key rejected before any transport call.
    @Test("M15: rejects invalid header keys before any transport call")
    func rejectsInvalidHeaderKeysBeforeTransport() async {
        let box = MutationTransportBox()
        let client = makeMutationClient(box: box)

        await expectInvalidRequestAsync {
            _ = try await client.send(.status, headers: ["Origin: https://evil.example": "1"])
        }
        await expectInvalidRequestAsync {
            _ = try await client.send(.status, headers: ["": "value"])
        }
        #expect(box.transports.isEmpty)
    }

    // M16: decodingError message must use the sanitized format and NOT leak raw DecodingError or JSON values.
    @Test("M16: decodingError omits wrong-typed JSON sentinel values and raw DecodingError text")
    func decodingErrorDoesNotLeakJSONValue() async {
        let sentinel = "SECRET_VALUE_LEAK_CHECK"
        let client = makeMutationClient { _ in
            mutationHTTPResponse(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"go2rtc":"\#(sentinel)"}"#.utf8)
            )
        }

        do {
            _ = try await client.status()
            Issue.record("Expected APIError.decodingError to be thrown")
        } catch let error as APIError {
            guard case .decodingError(let message) = error else {
                Issue.record("Expected .decodingError, got \(error)")
                return
            }
            #expect(!message.contains(sentinel))
            #expect(!message.contains("typeMismatch"))
            #expect(!message.contains("debugDescription"))
            #expect(message == "unexpected type at go2rtc")
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    // Fix B: ConnectionDTO redacts password and key across String(describing:), String(reflecting:), and Mirror.
    @Test("Fix B: ConnectionDTO redacts password and key in describing, reflecting, and Mirror")
    func connectionDTORedactsSecrets() throws {
        let passwordSentinel = "SUPER_SECRET_PASSWORD_99"
        let keySentinel = "SUPER_SECRET_STREAM_KEY_88"
        let json = """
        {
          "host": "192.0.2.10",
          "http_port": 80,
          "rtsp_port": 554,
          "username": "stub",
          "password": "\(passwordSentinel)",
          "encrypted": true,
          "key": "\(keySentinel)",
          "channel_zero": false,
          "channel_zero_path": ""
        }
        """
        let dto = try JSONDecoder().decode(ConnectionDTO.self, from: Data(json.utf8))

        let described = String(describing: dto)
        let reflected = String(reflecting: dto)
        #expect(!described.contains(passwordSentinel))
        #expect(!described.contains(keySentinel))
        #expect(!reflected.contains(passwordSentinel))
        #expect(!reflected.contains(keySentinel))

        for child in Mirror(reflecting: dto).children {
            let valueText = String(describing: child.value)
            let valueReflect = String(reflecting: child.value)
            #expect(!valueText.contains(passwordSentinel))
            #expect(!valueText.contains(keySentinel))
            #expect(!valueReflect.contains(passwordSentinel))
            #expect(!valueReflect.contains(keySentinel))
        }
    }

    // Fix C: Retry-After rejects "+60" and clamps 999999 to 3600.
    @Test("Fix C: Retry-After rejects signed +60 and clamps 999999 to 3600")
    func retryAfterRejectsPlusAndClampsLargeValue() {
        let plusResp = LoopbackHTTPResponse(
            status: 429,
            headers: ["Retry-After": "+60", "Content-Type": "application/json"],
            body: Data(#"{"detail":"Too many requests"}"#.utf8)
        )
        #expect(APIError.from(response: plusResp) == .rateLimited(retryAfter: nil, detail: "Too many requests"))

        let largeResp = LoopbackHTTPResponse(
            status: 429,
            headers: ["Retry-After": "999999", "Content-Type": "application/json"],
            body: Data(#"{"detail":"Too many requests"}"#.utf8)
        )
        #expect(APIError.from(response: largeResp) == .rateLimited(retryAfter: 3600, detail: "Too many requests"))
    }
}
