import Foundation

/// Typed API client over ``VerifiedConnection`` and ``LoopbackHTTP``.
///
/// Every request runs the channel-bound loopback handshake before sending
/// `X-Sentinel-App` or session cookies, and suppresses `Origin` / `Referer`.
public final class SentinelCoreAPIClient: Sendable {
    public let http: LoopbackHTTP

    public init(connection: VerifiedConnection) {
        self.http = LoopbackHTTP(connection: connection)
    }

    public init(http: LoopbackHTTP) {
        self.http = http
    }

    public func send(
        _ endpoint: APIEndpoint,
        pathParameters: [String: String] = [:],
        query: [(String, String)] = [],
        headers: [String: String] = [:],
        body: Data? = nil,
        cookie: String? = nil,
        includeAppSecret: Bool = true,
        ownConnection: Bool = false
    ) async throws -> LoopbackHTTPResponse {
        let path = try endpoint.resolvedPath(pathParameters: pathParameters, query: query)
        for key in headers.keys {
            try LoopbackHTTP.validateHeaderName(key.trimmingCharacters(in: .whitespaces))
        }
        let filteredHeaders = headers.filter { key, _ in
            let lower = key.trimmingCharacters(in: .whitespaces).lowercased()
            return lower != "origin" && lower != "referer"
        }
        let request = LoopbackHTTPRequest(
            method: endpoint.method,
            path: path,
            headers: filteredHeaders,
            body: body
        )
        let response = ownConnection
            ? try await http.sendOnOwnConnection(request, cookie: cookie)
            : try await http.send(request, appSecretHeader: includeAppSecret, cookie: cookie)
        guard (200 ..< 300).contains(response.status) else {
            throw APIError.from(response: response)
        }
        return response
    }

    /// A GET streamed into `file`; the returned response of a success carries no body.
    func download(
        _ endpoint: APIEndpoint,
        pathParameters: [String: String],
        cookie: String?,
        to file: DownloadFile
    ) async throws -> LoopbackHTTPResponse {
        let path = try endpoint.resolvedPath(pathParameters: pathParameters)
        let request = LoopbackHTTPRequest(method: endpoint.method, path: path)
        let response = try await http.download(request, cookie: cookie, to: file)
        guard response.status == 200 else {
            throw APIError.from(response: response)
        }
        return response
    }

    public func decode<T: Decodable>(
        _ type: T.Type,
        from endpoint: APIEndpoint,
        pathParameters: [String: String] = [:],
        query: [(String, String)] = [],
        headers: [String: String] = [:],
        body: Data? = nil,
        cookie: String? = nil,
        includeAppSecret: Bool = true
    ) async throws -> T {
        let response = try await send(
            endpoint,
            pathParameters: pathParameters,
            query: query,
            headers: headers,
            body: body,
            cookie: cookie,
            includeAppSecret: includeAppSecret
        )
        do {
            return try JSONDecoder().decode(type, from: response.body)
        } catch {
            throw APIError.decodingError(Self.sanitizedDecodingMessage(error))
        }
    }

    /// Describes a decoding failure by kind and coding-key path only; never echoes server values.
    static func sanitizedDecodingMessage(_ error: any Error) -> String {
        func path(_ ctx: DecodingError.Context) -> String {
            let p = ctx.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
            return p.isEmpty ? "(root)" : p
        }
        guard let e = error as? DecodingError else { return "response could not be decoded" }
        switch e {
        case let .keyNotFound(key, ctx):
            let base = path(ctx)
            return "missing key \(APIError.capped(key.stringValue)) at \(base)"
        case let .typeMismatch(_, ctx): return "unexpected type at \(path(ctx))"
        case let .valueNotFound(_, ctx): return "missing value at \(path(ctx))"
        case .dataCorrupted: return "response is not valid JSON or has a corrupted value"
        @unknown default: return "response could not be decoded"
        }
    }

    public func me(cookie: String? = nil) async throws -> MeDTO {
        try await decode(MeDTO.self, from: .authMe, cookie: cookie)
    }

    public func status(cookie: String? = nil) async throws -> StatusDTO {
        try await decode(StatusDTO.self, from: .status, cookie: cookie)
    }

    public func settings(cookie: String? = nil) async throws -> SettingsDTO {
        try await decode(SettingsDTO.self, from: .settingsGet, cookie: cookie)
    }
}
