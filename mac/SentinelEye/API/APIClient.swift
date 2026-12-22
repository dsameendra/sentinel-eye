import Foundation
import SentinelCore

/// Thin app-target wrapper exposing ``SentinelCoreAPIClient`` to SwiftUI views.
public final class APIClient: Sendable {
    public let core: SentinelCoreAPIClient

    public init(connection: VerifiedConnection) {
        self.core = SentinelCoreAPIClient(connection: connection)
    }

    public init(core: SentinelCoreAPIClient) {
        self.core = core
    }

    public func send(
        _ endpoint: APIEndpoint,
        pathParameters: [String: String] = [:],
        query: [(String, String)] = [],
        headers: [String: String] = [:],
        body: Data? = nil,
        cookie: String? = nil,
        includeAppSecret: Bool = true
    ) async throws -> LoopbackHTTPResponse {
        try await core.send(
            endpoint,
            pathParameters: pathParameters,
            query: query,
            headers: headers,
            body: body,
            cookie: cookie,
            includeAppSecret: includeAppSecret
        )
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
        try await core.decode(
            type,
            from: endpoint,
            pathParameters: pathParameters,
            query: query,
            headers: headers,
            body: body,
            cookie: cookie,
            includeAppSecret: includeAppSecret
        )
    }

    public func me(cookie: String? = nil) async throws -> MeDTO {
        try await core.me(cookie: cookie)
    }

    public func status(cookie: String? = nil) async throws -> StatusDTO {
        try await core.status(cookie: cookie)
    }

    public func settings(cookie: String? = nil) async throws -> SettingsDTO {
        try await core.settings(cookie: cookie)
    }
}
