// U-26 / AC-201 / AC-222 / AC-223 / AC-224 / AC-225 / AC-232 / AC-611 / F-160 / F-161:
// Fail-first tests for APIEndpoint, APIError, ChannelMap, Codable DTOs (Settings/Status/Me),
// and SentinelCoreAPIClient over VerifiedConnection / LoopbackHTTP.
//
// Exact public Swift API contract expected in SentinelCore (mac/SentinelCore/Sources/SentinelCore/API/**):
//
//   public struct RouteEntry: Equatable, Hashable, Sendable {
//       public let method: String
//       public let path: String
//       public let role: String
//       public let conditional: Bool
//       public init(method: String, path: String, role: String, conditional: Bool = false)
//   }
//
//   public enum APIEndpoint: Sendable, CaseIterable {
//       // 62 cases matching routes.json minus the 5 unusedRoutes (see AC-224):
//       case authAdminAudit, authAdminConfigGet, authAdminConfigPut
//       case authAdminDevicesGet, authAdminDeviceDelete, authAdminDevicePatch
//       case authAdminSessionsGet, authAdminSessionDelete
//       case authAdminUsersGet, authAdminUsersPost, authAdminUserDelete, authAdminUserPatch
//       case authAdminUserPassword, authAdminUserReset2FA, authAdminUserRevokeSessions
//       case authAvatarPut, authAvatarGet
//       case authLogin, authLoginTotp, authLogout, authMe
//       case authPairApprove, authPassword, authProfile
//       case authSessionsGet, authSessionsRevokeOthers, authSessionDelete
//       case authTotpBegin, authTotpConfirm, authTotpDisable, authTotpRecovery
//       case bookmarksGet, bookmarksPost, bookmarkDelete, bookmarkPatch
//       case discover, displayPut
//       case enhancePost, enhanceModelsGet, enhanceModelsDownload
//       case enhanceJobGet, enhanceJobOCR, enhanceJobResult, enhanceJobSource
//       case exportsGet, exportsPost, exportSigningKey, exportDelete, exportJobGet, exportJobDownload
//       case playbackPool, recorderRetry
//       case settingsGet, settingsPut, status, testConnection
//       case timelineCoverage, timelineEvents, timelineEventsCSV, timelineEventThumbnail
//       case timelineRetention, timelineTz
//
//       public var method: String { get }
//       public var pathTemplate: String { get }
//       public var role: String { get }
//       public var routeEntry: RouteEntry { get }
//
//       /// GET /login, GET /pair, GET /api/timeline/calibration,
//       /// POST /api/auth/pair/poll, POST /api/auth/pair/start
//       public static let unusedRoutes: [RouteEntry]
//       /// GET /api/app/hello (role: "public", conditional: true)
//       public static let handshakeRoute: RouteEntry
//       /// ["/api/playback/ws", "/ws"]
//       public static let webSocketPaths: [String]
//   }
//
//   public enum APIError: Error, Equatable, Sendable {
//       case unauthorized(code: String?, detail: String)
//       case forbidden(code: String?, detail: String)
//       case notFound(detail: String)
//       case rateLimited(retryAfter: Int?, detail: String)
//       case clockUnknown(detail: String)
//       case serviceUnavailable(detail: String)
//       case serverError(status: Int, detail: String)
//       case httpError(status: Int, code: String?, detail: String)
//       case decodingError(String)
//
//       public var status: Int? { get }
//       public var code: String? { get }
//       public var detail: String { get }
//       public var retryAfter: Int? { get }
//       public var requiresSignIn: Bool { get }
//       public var requiresTwoFactorEnrolment: Bool { get }
//       public static func from(response: LoopbackHTTPResponse) -> APIError
//   }
//
//   public enum FPSValue: Codable, Equatable, Sendable {
//       case auto
//       case numeric(Double)
//   }
//
//   public struct ChannelDTO: Codable, Equatable, Sendable {
//       public let id: String
//       public let channel: Int
//       public let name: String
//       public let enabled: Bool
//       public let subFps: FPSValue
//       public let mainFps: FPSValue
//       public let subPath: String
//       public let mainPath: String
//       public let aspect: String
//       public let playbackPath: String
//       // CodingKeys: id, channel, name, enabled, sub_fps, main_fps, sub_path, main_path, aspect, playback_path
//   }
//
//   public struct ConnectionDTO: Codable, Equatable, Sendable {
//       public let host: String
//       public let httpPort: Int
//       public let rtspPort: Int
//       public let username: String
//       public let password: String
//       public let encrypted: Bool
//       public let key: String
//       public let channelZero: Bool
//       public let channelZeroPath: String
//       // CodingKeys: host, http_port, rtsp_port, username, password, encrypted, key, channel_zero, channel_zero_path
//   }
//
//   public struct RedactedConnectionDTO: Codable, Equatable, Sendable {
//       public let channelZero: Bool
//       public let configured: Bool
//       // CodingKeys: channel_zero, configured
//   }
//
//   public enum ConnectionStateDTO: Codable, Equatable, Sendable {
//       case full(ConnectionDTO)
//       case redacted(RedactedConnectionDTO)
//   }
//
//   public struct DisplayDTO: Codable, Equatable, Sendable {
//       public let layout: String
//       public let quality: String
//       public let mainCodec: String
//       public let fit: String
//       public let rotateSeconds: Int
//       public let theme: String
//       public let order: [String]
//       public let controlsAutohideSec: Double
//       public let snapshotQuality: Double
//       public let enhanceDefaultMode: String
//       public let enhanceDefaultPreset: String
//       public let enhanceDefaultFidelity: Double
//       public let enhanceFaceModel: String
//       public let enhancePlateModel: String
//       public let enhanceUpscaler: String
//       // CodingKeys match snake_case keys in settings_schema.json
//   }
//
//   public struct SettingsDTO: Codable, Equatable, Sendable {
//       public let connection: ConnectionStateDTO
//       public let channels: [ChannelDTO]
//       public let display: DisplayDTO
//       public var isRedacted: Bool { get }
//   }
//
//   public struct RecorderStatusDTO: Codable, Equatable, Sendable {
//       public let ok: Bool
//       public let error: String?
//       public let host: String?
//   }
//
//   public struct StatusDTO: Codable, Equatable, Sendable {
//       public let go2rtc: Bool
//       public let recorder: RecorderStatusDTO?
//       public let channels: [String]?
//       public let configured: Bool?
//       public var recorderHealthy: Bool? { get }
//   }
//
//   public struct MeUserDTO: Codable, Equatable, Sendable {
//       public let id: Int?
//       public let username: String?
//       public let kind: String?
//       public let label: String?
//       public let role: String?
//       public let hasTotp: Bool?
//       public let avatar: String?
//       // CodingKeys: id, username, kind, label, role, has_totp, avatar
//   }
//
//   public struct MeDTO: Codable, Equatable, Sendable {
//       public let authEnabled: Bool
//       public let via: String
//       public let role: String?
//       public let limited: Bool
//       public let sessionId: String?
//       public let user: MeUserDTO?
//       // CodingKeys: auth_enabled, via, role, limited, session_id, user
//   }
//
//   public struct ChannelMap: Equatable, Sendable {
//       public let channels: [ChannelDTO]
//       public init(channels: [ChannelDTO])
//       public func channel(forID id: String) -> ChannelDTO?
//       public func channel(forNumber number: Int) -> ChannelDTO?
//       public func id(forChannelNumber number: Int) -> String?
//       public func channelNumber(forID id: String) -> Int?
//       public func displayName(forChannelNumber number: Int) -> String
//       public func displayName(forID id: String) -> String
//   }
//
//   public final class SentinelCoreAPIClient: Sendable {
//       public let http: LoopbackHTTP
//       public init(connection: VerifiedConnection)
//       public init(http: LoopbackHTTP)
//       public func send(
//           _ endpoint: APIEndpoint,
//           pathParameters: [String: String] = [:],
//           query: [(String, String)] = [],
//           headers: [String: String] = [:],
//           body: Data? = nil,
//           cookie: String? = nil,
//           includeAppSecret: Bool = true
//       ) async throws -> LoopbackHTTPResponse
//       public func decode<T: Decodable>(
//           _ type: T.Type,
//           from endpoint: APIEndpoint,
//           pathParameters: [String: String] = [:],
//           query: [(String, String)] = [],
//           headers: [String: String] = [:],
//           body: Data? = nil,
//           cookie: String? = nil,
//           includeAppSecret: Bool = true
//       ) async throws -> T
//       public func me(cookie: String? = nil) async throws -> MeDTO
//       public func status(cookie: String? = nil) async throws -> StatusDTO
//       public func settings(cookie: String? = nil) async throws -> SettingsDTO
//   }

import Foundation
import Testing

@testable import SentinelCore

// MARK: - Fixtures

private func repoRootURL() -> URL {
    // mac/SentinelCore/Tests/SentinelCoreTests/APIClientTests.swift -> repo root (5 levels up)
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // SentinelCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // SentinelCore
        .deletingLastPathComponent() // mac
        .deletingLastPathComponent() // repo root
}

private func loadFixtureData(_ relativePath: String) throws -> Data {
    let url = repoRootURL().appendingPathComponent(relativePath)
    return try Data(contentsOf: url)
}

private struct RouteManifestFixture: Decodable {
    struct Entry: Decodable, Equatable {
        let method: String
        let path: String
        let role: String
        let conditional: Bool?
    }
    struct WSEntry: Decodable, Equatable {
        let path: String
    }
    let routes: [Entry]
    let websockets: [WSEntry]
}

// MARK: - Fake Loopback Transport

private final class ScriptedAPITransport: LoopbackTransport, @unchecked Sendable {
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
        clientEndpoint: HelloProof.Endpoint = .init(host: "127.0.0.1", port: 54321),
        responder: @escaping @Sendable (String) -> Data
    ) {
        self.options = options
        self.secret = secret
        self.serverEndpoint = serverEndpoint
        self.clientEndpoint = clientEndpoint
        self.responder = responder
    }

    var state: LoopbackTransportState {
        lock.withLock { _state }
    }

    var remoteEndpoint: HelloProof.Endpoint? { serverEndpoint }
    var localEndpoint: HelloProof.Endpoint? { clientEndpoint }

    var sentRequests: [String] {
        lock.withLock { _sentRequests }
    }

    func start() async throws {
        lock.withLock { _state = .ready }
    }

    func send(_ data: Data) async throws {
        let raw = String(decoding: data, as: UTF8.self)
        lock.withLock { _sentRequests.append(raw) }

        if raw.hasPrefix("GET /api/app/hello?") {
            let reply = buildHelloResponse(rawRequest: raw)
            lock.withLock { _pendingResponses.append(reply) }
        } else {
            let reply = responder(raw)
            lock.withLock { _pendingResponses.append(reply) }
        }
    }

    func receive(maximumLength: Int) async throws -> Data {
        lock.withLock {
            guard !_pendingResponses.isEmpty else { return Data() }
            return _pendingResponses.removeFirst()
        }
    }

    func close() async {
        lock.withLock { _state = .cancelled }
    }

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
        return makeHTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: body)
    }
}

private func makeHTTPResponse(
    status: Int,
    reason: String = "OK",
    headers: [String: String] = [:],
    body: Data = Data()
) -> Data {
    var lines = ["HTTP/1.1 \(status) \(reason)"]
    var allHeaders = headers
    allHeaders["Content-Length"] = String(body.count)
    for (k, v) in allHeaders.sorted(by: { $0.key < $1.key }) {
        lines.append("\(k): \(v)")
    }
    var out = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    out.append(body)
    return out
}

private func makeClient(
    secret: AppSecret,
    recorder: @escaping @Sendable (ScriptedAPITransport) -> Void = { _ in },
    responder: @escaping @Sendable (String) -> Data
) -> SentinelCoreAPIClient {
    let conn = VerifiedConnection(
        host: "127.0.0.1",
        port: 8007,
        secret: secret,
        helloTimeout: .seconds(2),
        transportFactory: { _, _, options in
            let t = ScriptedAPITransport(options: options, secret: secret, responder: responder)
            recorder(t)
            return t
        }
    )
    return SentinelCoreAPIClient(connection: conn)
}

private func headerValue(named name: String, in rawRequest: String) -> String? {
    let target = name.lowercased()
    for line in rawRequest.components(separatedBy: "\r\n").dropFirst() {
        if line.isEmpty { break }
        guard let colon = line.firstIndex(of: ":") else { continue }
        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        if key == target {
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
    }
    return nil
}

private final class TransportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _transport: ScriptedAPITransport?

    func set(_ t: ScriptedAPITransport) {
        lock.withLock { _transport = t }
    }

    var value: ScriptedAPITransport? {
        lock.withLock { _transport }
    }
}

// MARK: - 1. Route Manifest Equality (AC-224)

@Suite("APIClient Route Manifest")
struct APIRouteManifestTests {
    @Test("APIEndpoint + unusedRoutes exactly equals routes.json")
    func matchesUnsetRouteManifest() throws {
        let data = try loadFixtureData("mac/SentinelCore/Tests/Fixtures/routes.json")
        let manifest = try JSONDecoder().decode(RouteManifestFixture.self, from: data)

        let expectedRoutes = Set(manifest.routes.map {
            RouteEntry(method: $0.method, path: $0.path, role: $0.role, conditional: $0.conditional ?? false)
        })

        let endpointRoutes = Set(APIEndpoint.allCases.map(\.routeEntry))
        let unusedRoutes = Set(APIEndpoint.unusedRoutes)

        #expect(endpointRoutes.isDisjoint(with: unusedRoutes))
        #expect(endpointRoutes.union(unusedRoutes) == expectedRoutes)
        #expect(APIEndpoint.allCases.count == endpointRoutes.count)
        #expect(APIEndpoint.unusedRoutes.count == unusedRoutes.count)

        let expectedWS = manifest.websockets.map(\.path).sorted()
        #expect(APIEndpoint.webSocketPaths.sorted() == expectedWS)
    }

    @Test("routes_secret.json adds exactly GET /api/app/hello (public, conditional)")
    func matchesSecretRouteManifest() throws {
        let unsetData = try loadFixtureData("mac/SentinelCore/Tests/Fixtures/routes.json")
        let secretData = try loadFixtureData("mac/SentinelCore/Tests/Fixtures/routes_secret.json")
        let unsetManifest = try JSONDecoder().decode(RouteManifestFixture.self, from: unsetData)
        let secretManifest = try JSONDecoder().decode(RouteManifestFixture.self, from: secretData)

        let unsetSet = Set(unsetManifest.routes.map {
            RouteEntry(method: $0.method, path: $0.path, role: $0.role, conditional: $0.conditional ?? false)
        })
        let secretSet = Set(secretManifest.routes.map {
            RouteEntry(method: $0.method, path: $0.path, role: $0.role, conditional: $0.conditional ?? false)
        })

        let diff = secretSet.subtracting(unsetSet)
        #expect(diff == Set([APIEndpoint.handshakeRoute]))
        #expect(APIEndpoint.handshakeRoute.method == "GET")
        #expect(APIEndpoint.handshakeRoute.path == "/api/app/hello")
        #expect(APIEndpoint.handshakeRoute.role == "public")
        #expect(APIEndpoint.handshakeRoute.conditional == true)

        let expectedWS = secretManifest.websockets.map(\.path).sorted()
        #expect(APIEndpoint.webSocketPaths.sorted() == expectedWS)
    }
}

// MARK: - 2. Header & Origin Hygiene (AC-201)

@Suite("APIClient Header Hygiene")
struct APIHeaderHygieneTests {
    @Test("Sends X-Sentinel-App after hello and never sends Origin or Referer")
    func sendsAppSecretAndSuppressesOriginAndReferer() async throws {
        let secret = AppSecret.generate()
        let box = TransportBox()
        let client = makeClient(secret: secret, recorder: { box.set($0) }) { _ in
            makeHTTPResponse(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"go2rtc":true}"#.utf8)
            )
        }

        _ = try await client.send(
            .status,
            headers: [
                "Origin": "http://evil.example",
                "Referer": "http://evil.example/page",
                "X-Custom": "ok",
            ],
            cookie: "abc123session"
        )

        let requests = try #require(box.value?.sentRequests)
        #expect(requests.count == 2)

        let helloReq = requests[0]
        #expect(helloReq.hasPrefix("GET /api/app/hello?"))
        #expect(headerValue(named: "X-Sentinel-App", in: helloReq) == nil)
        #expect(headerValue(named: "Cookie", in: helloReq) == nil)
        #expect(headerValue(named: "Origin", in: helloReq) == nil)
        #expect(headerValue(named: "Referer", in: helloReq) == nil)

        let apiReq = requests[1]
        #expect(apiReq.hasPrefix("GET /api/status HTTP/1.1"))
        #expect(headerValue(named: "X-Sentinel-App", in: apiReq) == secret.rawValue)
        #expect(headerValue(named: "Cookie", in: apiReq) == "se_session=abc123session")
        #expect(headerValue(named: "Origin", in: apiReq) == nil)
        #expect(headerValue(named: "Referer", in: apiReq) == nil)
        #expect(headerValue(named: "X-Custom", in: apiReq) == "ok")
    }
}

// MARK: - 3. Error Model Mapping (AC-201, AC-232, F-160, F-161)

@Suite("APIError Mapping")
struct APIErrorMappingTests {
    @Test("Maps HTTP 401 auth_required to unauthorized requiring sign-in")
    func maps401AuthRequired() {
        let resp = LoopbackHTTPResponse(
            status: 401,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"code":"auth_required","detail":"Sign in required"}"#.utf8)
        )
        let err = APIError.from(response: resp)
        #expect(err == .unauthorized(code: "auth_required", detail: "Sign in required"))
        #expect(err.status == 401)
        #expect(err.code == "auth_required")
        #expect(err.requiresSignIn == true)
        #expect(err.requiresTwoFactorEnrolment == false)
    }

    @Test("Maps HTTP 403 2fa_required to forbidden requiring 2FA enrolment")
    func maps403TwoFactorRequired() {
        let resp = LoopbackHTTPResponse(
            status: 403,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"code":"2fa_required","detail":"Set up two-factor authentication"}"#.utf8)
        )
        let err = APIError.from(response: resp)
        #expect(err == .forbidden(code: "2fa_required", detail: "Set up two-factor authentication"))
        #expect(err.status == 403)
        #expect(err.code == "2fa_required")
        #expect(err.requiresTwoFactorEnrolment == true)
        #expect(err.requiresSignIn == false)
    }

    @Test("Maps HTTP 404 to notFound")
    func maps404NotFound() {
        let resp = LoopbackHTTPResponse(
            status: 404,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"detail":"No such session"}"#.utf8)
        )
        let err = APIError.from(response: resp)
        #expect(err == .notFound(detail: "No such session"))
        #expect(err.status == 404)
    }

    @Test("Maps HTTP 429 with and without Retry-After header")
    func maps429RateLimited() {
        let withRetry = LoopbackHTTPResponse(
            status: 429,
            headers: ["Retry-After": "42", "Content-Type": "application/json"],
            body: Data(#"{"code":"rate_limited","detail":"Too many attempts"}"#.utf8)
        )
        let errWithRetry = APIError.from(response: withRetry)
        #expect(errWithRetry == .rateLimited(retryAfter: 42, detail: "Too many attempts"))
        #expect(errWithRetry.retryAfter == 42)
        #expect(errWithRetry.status == 429)
        #expect(errWithRetry.code == "rate_limited")

        let withoutRetry = LoopbackHTTPResponse(
            status: 429,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"detail":"Slow down"}"#.utf8)
        )
        let errWithoutRetry = APIError.from(response: withoutRetry)
        #expect(errWithoutRetry == .rateLimited(retryAfter: nil, detail: "Slow down"))
        #expect(errWithoutRetry.retryAfter == nil)
    }

    @Test("Maps HTTP 500 to serverError")
    func maps500ServerError() {
        let resp = LoopbackHTTPResponse(
            status: 500,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"detail":"Internal failure"}"#.utf8)
        )
        let err = APIError.from(response: resp)
        #expect(err == .serverError(status: 500, detail: "Internal failure"))
        #expect(err.status == 500)
    }

    @Test("Maps HTTP 503 recorder clock unknown to clockUnknown and other 503 to serviceUnavailable")
    func maps503ClockUnknownAndOther() {
        let tzResp = LoopbackHTTPResponse(
            status: 503,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"detail":"The recorder's clock isn't known yet — try again shortly"}"#.utf8)
        )
        let tzErr = APIError.from(response: tzResp)
        #expect(tzErr == .clockUnknown(detail: "The recorder's clock isn't known yet — try again shortly"))
        #expect(tzErr.status == 503)

        let codeResp = LoopbackHTTPResponse(
            status: 503,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"detail":"TZ_UNKNOWN"}"#.utf8)
        )
        #expect(APIError.from(response: codeResp) == .clockUnknown(detail: "TZ_UNKNOWN"))

        let lockoutResp = LoopbackHTTPResponse(
            status: 503,
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"detail":"Recorder login paused after authentication failure"}"#.utf8)
        )
        #expect(
            APIError.from(response: lockoutResp)
                == .serviceUnavailable(detail: "Recorder login paused after authentication failure")
        )
    }

    @Test("Joins FastAPI validation detail array as field: msg; field: msg")
    func formatsValidationArrayDetail() {
        let json = """
        {"detail":[{"loc":["body","host"],"msg":"field required"},{"loc":["body","port"],"msg":"value out of range"}]}
        """
        let resp = LoopbackHTTPResponse(
            status: 422,
            headers: ["Content-Type": "application/json"],
            body: Data(json.utf8)
        )
        let err = APIError.from(response: resp)
        #expect(err.status == 422)
        #expect(err.detail == "host: field required; port: value out of range")
    }

    @Test("Maps non-JSON error body cleanly without crashing")
    func mapsNonJSONBody() {
        let resp = LoopbackHTTPResponse(
            status: 500,
            headers: ["Content-Type": "text/plain"],
            body: Data("Bad gateway text".utf8)
        )
        let err = APIError.from(response: resp)
        #expect(err == .serverError(status: 500, detail: "Bad gateway text"))
    }

    @Test("Client throws mapped APIError on non-2xx responses")
    func clientThrowsMappedAPIError() async throws {
        let secret = AppSecret.generate()
        let client = makeClient(secret: secret) { _ in
            makeHTTPResponse(
                status: 429,
                reason: "Too Many Requests",
                headers: ["Content-Type": "application/json", "Retry-After": "15"],
                body: Data(#"{"code":"rate_limited","detail":"Try later"}"#.utf8)
            )
        }

        await #expect(throws: APIError.rateLimited(retryAfter: 15, detail: "Try later")) {
            _ = try await client.status()
        }
    }
}

// MARK: - 4. ChannelMap (AC-225, C-001..C-012)

@Suite("ChannelMap")
struct ChannelMapTests {
    @Test("Remaps x9/c3 strictly from settings.channels without deriving 'c'+n")
    func remapsCustomIDsWithoutConvention() throws {
        let json = """
        [
          {"id":"x9","channel":3,"name":"Gate","enabled":true,"sub_fps":"auto","main_fps":15,"sub_path":"","main_path":"","aspect":"auto","playback_path":""},
          {"id":"c3","channel":7,"name":"Yard","enabled":true,"sub_fps":"auto","main_fps":"auto","sub_path":"","main_path":"","aspect":"16:9","playback_path":""}
        ]
        """
        let channels = try JSONDecoder().decode([ChannelDTO].self, from: Data(json.utf8))
        let map = ChannelMap(channels: channels)

        #expect(map.id(forChannelNumber: 3) == "x9")
        #expect(map.id(forChannelNumber: 7) == "c3")
        #expect(map.channelNumber(forID: "x9") == 3)
        #expect(map.channelNumber(forID: "c3") == 7)
        #expect(map.displayName(forChannelNumber: 3) == "Gate")
        #expect(map.displayName(forID: "c3") == "Yard")

        // Fallback lookups for unknown IDs/numbers
        #expect(map.id(forChannelNumber: 99) == nil)
        #expect(map.channelNumber(forID: "missing") == nil)
        #expect(map.channel(forID: "missing") == nil)
        #expect(map.channel(forNumber: 99) == nil)
        #expect(map.displayName(forChannelNumber: 99) == "Channel 99")
        #expect(map.displayName(forID: "missing") == "missing")
    }

    @Test("Duplicate channel numbers resolve to the first match")
    func duplicateChannelNumbersReturnFirstMatch() throws {
        let json = """
        [
          {"id":"first","channel":4,"name":"Primary","enabled":true,"sub_fps":"auto","main_fps":"auto","sub_path":"","main_path":"","aspect":"auto","playback_path":""},
          {"id":"second","channel":4,"name":"Secondary","enabled":true,"sub_fps":"auto","main_fps":"auto","sub_path":"","main_path":"","aspect":"auto","playback_path":""}
        ]
        """
        let channels = try JSONDecoder().decode([ChannelDTO].self, from: Data(json.utf8))
        let map = ChannelMap(channels: channels)

        #expect(map.id(forChannelNumber: 4) == "first")
        #expect(map.channel(forNumber: 4)?.name == "Primary")
        #expect(map.channelNumber(forID: "second") == 4)
    }
}

// MARK: - 5. Codable Models (AC-222, AC-223, AC-611)

@Suite("APIClient Codable Models")
struct APIModelsTests {
    @Test("SettingsDTO decodes full and redacted shapes and matches settings_schema.json keys")
    func settingsDTODecodingAndSchemaKeys() throws {
        let fullJSON = """
        {
          "connection": {
            "host": "192.0.2.10",
            "http_port": 80,
            "rtsp_port": 554,
            "username": "stub",
            "password": "stub-password",
            "encrypted": false,
            "key": "",
            "channel_zero": false,
            "channel_zero_path": ""
          },
          "channels": [
            {
              "id": "t1",
              "channel": 1,
              "name": "Fake A",
              "enabled": true,
              "sub_fps": "auto",
              "main_fps": 25.0,
              "sub_path": "/cam_sub",
              "main_path": "/cam_main",
              "aspect": "auto",
              "playback_path": ""
            }
          ],
          "display": {
            "layout": "3x3",
            "quality": "auto",
            "main_codec": "h264",
            "fit": "contain",
            "rotate_seconds": 0,
            "theme": "auto",
            "order": ["t1"],
            "controls_autohide_sec": 2.6,
            "snapshot_quality": 0.92,
            "enhance_default_mode": "auto",
            "enhance_default_preset": "off",
            "enhance_default_fidelity": 0.5,
            "enhance_face_model": "gfpgan-1.4",
            "enhance_plate_model": "cct-s-v2-global-model",
            "enhance_upscaler": "realesrgan"
          }
        }
        """
        let full = try JSONDecoder().decode(SettingsDTO.self, from: Data(fullJSON.utf8))
        #expect(full.isRedacted == false)
        #expect(full.channels.first?.mainFps == .numeric(25.0))
        #expect(full.channels.first?.subFps == .auto)

        // Verify re-encoded keys match settings_schema.json properties
        let schemaData = try loadFixtureData("mac/SentinelCore/Tests/Fixtures/settings_schema.json")
        let schemaObj = try #require(JSONSerialization.jsonObject(with: schemaData) as? [String: Any])
        let schemaRoot = try #require(schemaObj["schema"] as? [String: Any])
        let rootDefs = try #require(schemaRoot["$defs"] as? [String: Any])
        let rootProps = try #require(schemaRoot["properties"] as? [String: Any])

        func rootDefKeys(_ name: String) throws -> Set<String> {
            let def = try #require(rootDefs[name] as? [String: Any])
            let props = try #require(def["properties"] as? [String: Any])
            return Set(props.keys)
        }

        let reencoded = try JSONEncoder().encode(full)
        let reencodedObj = try #require(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        #expect(Set(reencodedObj.keys) == Set(rootProps.keys))

        let connObj = try #require(reencodedObj["connection"] as? [String: Any])
        let chanArr = try #require(reencodedObj["channels"] as? [[String: Any]])
        let dispObj = try #require(reencodedObj["display"] as? [String: Any])
        #expect(Set(connObj.keys) == (try rootDefKeys("Connection")))
        #expect(Set(chanArr[0].keys) == (try rootDefKeys("Channel")))
        #expect(Set(dispObj.keys) == (try rootDefKeys("Display")))

        // Redacted connection shape ({channel_zero, configured})
        let redactedJSON = """
        {
          "connection": {
            "channel_zero": false,
            "configured": true
          },
          "channels": [],
          "display": {
            "layout": "3x3",
            "quality": "auto",
            "main_codec": "h264",
            "fit": "contain",
            "rotate_seconds": 0,
            "theme": "auto"
          }
        }
        """
        let redacted = try JSONDecoder().decode(SettingsDTO.self, from: Data(redactedJSON.utf8))
        #expect(redacted.isRedacted == true)
        #expect(redacted.connection == .redacted(.init(channelZero: false, configured: true)))
    }

    @Test("StatusDTO decodes anonymous, non-admin, and admin shapes")
    func statusDTODecodesAllShapes() throws {
        let anon = try JSONDecoder().decode(StatusDTO.self, from: Data(#"{"go2rtc":true}"#.utf8))
        #expect(anon.go2rtc == true)
        #expect(anon.recorder == nil)
        #expect(anon.recorderHealthy == nil)

        let nonAdmin = try JSONDecoder().decode(
            StatusDTO.self,
            from: Data(#"{"go2rtc":true,"recorder":{"ok":true},"channels":[],"configured":true}"#.utf8)
        )
        #expect(nonAdmin.recorderHealthy == true)
        #expect(nonAdmin.recorder?.error == nil)
        #expect(nonAdmin.recorder?.host == nil)

        let admin = try JSONDecoder().decode(
            StatusDTO.self,
            from: Data(#"{"go2rtc":false,"recorder":{"ok":false,"error":"refused","host":"192.0.2.10"},"channels":["t1"],"configured":true}"#.utf8)
        )
        #expect(admin.recorderHealthy == false)
        #expect(admin.recorder?.error == "refused")
        #expect(admin.recorder?.host == "192.0.2.10")
    }

    @Test("MeDTO decodes exact auth_api._me keys for admin, device, bypass, and anon")
    func meDTODecodesExactKeys() throws {
        let adminJSON = """
        {
          "auth_enabled": true,
          "via": "session",
          "role": "admin",
          "limited": false,
          "session_id": "0123456789abcdef",
          "user": {
            "id": 1,
            "username": "admin",
            "kind": "person",
            "label": null,
            "role": "admin",
            "has_totp": false,
            "avatar": null
          }
        }
        """
        let admin = try JSONDecoder().decode(MeDTO.self, from: Data(adminJSON.utf8))
        #expect(admin.authEnabled == true)
        #expect(admin.via == "session")
        #expect(admin.role == "admin")
        #expect(admin.limited == false)
        #expect(admin.sessionId == "0123456789abcdef")
        #expect(admin.user?.username == "admin")
        #expect(admin.user?.kind == "person")
        #expect(admin.user?.hasTotp == false)

        let reencoded = try JSONEncoder().encode(admin)
        let obj = try #require(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        #expect(Set(obj.keys).isSuperset(of: ["auth_enabled", "via", "role", "limited", "session_id", "user"]))

        let bypassJSON = """
        {
          "auth_enabled": true,
          "via": "bypass",
          "role": "viewer",
          "limited": false,
          "session_id": null,
          "user": {
            "id": null,
            "username": "lan-viewer",
            "kind": "bypass",
            "label": null,
            "role": "viewer",
            "has_totp": false,
            "avatar": null
          }
        }
        """
        let bypass = try JSONDecoder().decode(MeDTO.self, from: Data(bypassJSON.utf8))
        #expect(bypass.via == "bypass")
        #expect(bypass.user?.kind == "bypass")
        #expect(bypass.user?.id == nil)
    }
}
