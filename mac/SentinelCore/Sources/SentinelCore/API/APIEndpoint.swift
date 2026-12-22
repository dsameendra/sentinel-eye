import Foundation

/// A single HTTP route entry matching the backend's route manifest.
public struct RouteEntry: Equatable, Hashable, Sendable {
    public let method: String
    public let path: String
    public let role: String
    public let conditional: Bool

    public init(method: String, path: String, role: String, conditional: Bool = false) {
        self.method = method
        self.path = path
        self.role = role
        self.conditional = conditional
    }
}

/// Complete table of HTTP API endpoints consumed by the macOS app.
///
/// The union of ``allCases`` and ``unusedRoutes`` matches `routes.json` verbatim;
/// `routes_secret.json` adds ``handshakeRoute`` (`GET /api/app/hello`).
public enum APIEndpoint: Sendable, CaseIterable {
    case authAdminAudit
    case authAdminConfigGet
    case authAdminConfigPut
    case authAdminDevicesGet
    case authAdminDeviceDelete
    case authAdminDevicePatch
    case authAdminSessionsGet
    case authAdminSessionDelete
    case authAdminUsersGet
    case authAdminUsersPost
    case authAdminUserDelete
    case authAdminUserPatch
    case authAdminUserPassword
    case authAdminUserReset2FA
    case authAdminUserRevokeSessions
    case authAvatarPut
    case authAvatarGet
    case authLogin
    case authLoginTotp
    case authLogout
    case authMe
    case authPairApprove
    case authPassword
    case authProfile
    case authSessionsGet
    case authSessionsRevokeOthers
    case authSessionDelete
    case authTotpBegin
    case authTotpConfirm
    case authTotpDisable
    case authTotpRecovery
    case bookmarksGet
    case bookmarksPost
    case bookmarkDelete
    case bookmarkPatch
    case discover
    case displayPut
    case enhancePost
    case enhanceModelsGet
    case enhanceModelsDownload
    case enhanceJobGet
    case enhanceJobOCR
    case enhanceJobResult
    case enhanceJobSource
    case exportsGet
    case exportsPost
    case exportSigningKey
    case exportDelete
    case exportJobGet
    case exportJobDownload
    case playbackPool
    case recorderRetry
    case settingsGet
    case settingsPut
    case status
    case testConnection
    case timelineCoverage
    case timelineEvents
    case timelineEventsCSV
    case timelineEventThumbnail
    case timelineRetention
    case timelineTz

    public var routeEntry: RouteEntry {
        switch self {
        case .authAdminAudit:
            return RouteEntry(method: "GET", path: "/api/auth/admin/audit", role: "admin")
        case .authAdminConfigGet:
            return RouteEntry(method: "GET", path: "/api/auth/admin/config", role: "admin")
        case .authAdminConfigPut:
            return RouteEntry(method: "PUT", path: "/api/auth/admin/config", role: "admin")
        case .authAdminDevicesGet:
            return RouteEntry(method: "GET", path: "/api/auth/admin/devices", role: "admin")
        case .authAdminDeviceDelete:
            return RouteEntry(method: "DELETE", path: "/api/auth/admin/devices/{user_id}", role: "admin")
        case .authAdminDevicePatch:
            return RouteEntry(method: "PATCH", path: "/api/auth/admin/devices/{user_id}", role: "admin")
        case .authAdminSessionsGet:
            return RouteEntry(method: "GET", path: "/api/auth/admin/sessions", role: "admin")
        case .authAdminSessionDelete:
            return RouteEntry(method: "DELETE", path: "/api/auth/admin/sessions/{sid}", role: "admin")
        case .authAdminUsersGet:
            return RouteEntry(method: "GET", path: "/api/auth/admin/users", role: "admin")
        case .authAdminUsersPost:
            return RouteEntry(method: "POST", path: "/api/auth/admin/users", role: "admin")
        case .authAdminUserDelete:
            return RouteEntry(method: "DELETE", path: "/api/auth/admin/users/{user_id}", role: "admin")
        case .authAdminUserPatch:
            return RouteEntry(method: "PATCH", path: "/api/auth/admin/users/{user_id}", role: "admin")
        case .authAdminUserPassword:
            return RouteEntry(method: "POST", path: "/api/auth/admin/users/{user_id}/password", role: "admin")
        case .authAdminUserReset2FA:
            return RouteEntry(method: "POST", path: "/api/auth/admin/users/{user_id}/reset-2fa", role: "admin")
        case .authAdminUserRevokeSessions:
            return RouteEntry(method: "POST", path: "/api/auth/admin/users/{user_id}/revoke-sessions", role: "admin")
        case .authAvatarPut:
            return RouteEntry(method: "PUT", path: "/api/auth/avatar", role: "viewer")
        case .authAvatarGet:
            return RouteEntry(method: "GET", path: "/api/auth/avatar/{user_id}", role: "viewer")
        case .authLogin:
            return RouteEntry(method: "POST", path: "/api/auth/login", role: "public")
        case .authLoginTotp:
            return RouteEntry(method: "POST", path: "/api/auth/login/totp", role: "public")
        case .authLogout:
            return RouteEntry(method: "POST", path: "/api/auth/logout", role: "public")
        case .authMe:
            return RouteEntry(method: "GET", path: "/api/auth/me", role: "public")
        case .authPairApprove:
            return RouteEntry(method: "POST", path: "/api/auth/pair/approve", role: "admin")
        case .authPassword:
            return RouteEntry(method: "POST", path: "/api/auth/password", role: "viewer")
        case .authProfile:
            return RouteEntry(method: "PATCH", path: "/api/auth/profile", role: "viewer")
        case .authSessionsGet:
            return RouteEntry(method: "GET", path: "/api/auth/sessions", role: "viewer")
        case .authSessionsRevokeOthers:
            return RouteEntry(method: "POST", path: "/api/auth/sessions/revoke-others", role: "viewer")
        case .authSessionDelete:
            return RouteEntry(method: "DELETE", path: "/api/auth/sessions/{sid}", role: "viewer")
        case .authTotpBegin:
            return RouteEntry(method: "POST", path: "/api/auth/totp/begin", role: "viewer")
        case .authTotpConfirm:
            return RouteEntry(method: "POST", path: "/api/auth/totp/confirm", role: "viewer")
        case .authTotpDisable:
            return RouteEntry(method: "POST", path: "/api/auth/totp/disable", role: "viewer")
        case .authTotpRecovery:
            return RouteEntry(method: "POST", path: "/api/auth/totp/recovery", role: "viewer")
        case .bookmarksGet:
            return RouteEntry(method: "GET", path: "/api/bookmarks", role: "operator")
        case .bookmarksPost:
            return RouteEntry(method: "POST", path: "/api/bookmarks", role: "operator")
        case .bookmarkDelete:
            return RouteEntry(method: "DELETE", path: "/api/bookmarks/{bookmark_id}", role: "operator")
        case .bookmarkPatch:
            return RouteEntry(method: "PATCH", path: "/api/bookmarks/{bookmark_id}", role: "operator")
        case .discover:
            return RouteEntry(method: "POST", path: "/api/discover", role: "admin")
        case .displayPut:
            return RouteEntry(method: "PUT", path: "/api/display", role: "operator")
        case .enhancePost:
            return RouteEntry(method: "POST", path: "/api/enhance", role: "operator")
        case .enhanceModelsGet:
            return RouteEntry(method: "GET", path: "/api/enhance/models", role: "operator")
        case .enhanceModelsDownload:
            return RouteEntry(method: "POST", path: "/api/enhance/models/download", role: "operator")
        case .enhanceJobGet:
            return RouteEntry(method: "GET", path: "/api/enhance/{job_id}", role: "operator")
        case .enhanceJobOCR:
            return RouteEntry(method: "POST", path: "/api/enhance/{job_id}/ocr", role: "operator")
        case .enhanceJobResult:
            return RouteEntry(method: "GET", path: "/api/enhance/{job_id}/result", role: "operator")
        case .enhanceJobSource:
            return RouteEntry(method: "GET", path: "/api/enhance/{job_id}/source", role: "operator")
        case .exportsGet:
            return RouteEntry(method: "GET", path: "/api/export", role: "operator")
        case .exportsPost:
            return RouteEntry(method: "POST", path: "/api/export", role: "operator")
        case .exportSigningKey:
            return RouteEntry(method: "GET", path: "/api/export/signing-key", role: "operator")
        case .exportDelete:
            return RouteEntry(method: "DELETE", path: "/api/export/{job_id}", role: "operator")
        case .exportJobGet:
            return RouteEntry(method: "GET", path: "/api/export/{job_id}", role: "operator")
        case .exportJobDownload:
            return RouteEntry(method: "GET", path: "/api/export/{job_id}/download", role: "operator")
        case .playbackPool:
            return RouteEntry(method: "GET", path: "/api/playback/pool", role: "operator")
        case .recorderRetry:
            return RouteEntry(method: "POST", path: "/api/recorder/retry", role: "admin")
        case .settingsGet:
            return RouteEntry(method: "GET", path: "/api/settings", role: "viewer")
        case .settingsPut:
            return RouteEntry(method: "PUT", path: "/api/settings", role: "admin")
        case .status:
            return RouteEntry(method: "GET", path: "/api/status", role: "public")
        case .testConnection:
            return RouteEntry(method: "POST", path: "/api/test", role: "admin")
        case .timelineCoverage:
            return RouteEntry(method: "GET", path: "/api/timeline/coverage", role: "operator")
        case .timelineEvents:
            return RouteEntry(method: "GET", path: "/api/timeline/events", role: "operator")
        case .timelineEventsCSV:
            return RouteEntry(method: "GET", path: "/api/timeline/events.csv", role: "operator")
        case .timelineEventThumbnail:
            return RouteEntry(method: "GET", path: "/api/timeline/events/{event_id}/thumbnail", role: "operator")
        case .timelineRetention:
            return RouteEntry(method: "GET", path: "/api/timeline/retention", role: "operator")
        case .timelineTz:
            return RouteEntry(method: "GET", path: "/api/timeline/tz", role: "operator")
        }
    }

    public var method: String { routeEntry.method }
    public var pathTemplate: String { routeEntry.path }
    public var role: String { routeEntry.role }

    /// Routes present in the backend manifest that are intentionally unused by the macOS app:
    /// `GET /login`, `GET /pair`, `GET /api/timeline/calibration`,
    /// `POST /api/auth/pair/poll`, `POST /api/auth/pair/start`.
    public static let unusedRoutes: [RouteEntry] = [
        RouteEntry(method: "GET", path: "/login", role: "public"),
        RouteEntry(method: "GET", path: "/pair", role: "public"),
        RouteEntry(method: "GET", path: "/api/timeline/calibration", role: "operator"),
        RouteEntry(method: "POST", path: "/api/auth/pair/poll", role: "public"),
        RouteEntry(method: "POST", path: "/api/auth/pair/start", role: "public"),
    ]

    /// Channel-binding handshake route enabled when the app secret is configured.
    public static let handshakeRoute = RouteEntry(
        method: "GET",
        path: "/api/app/hello",
        role: "public",
        conditional: true
    )

    /// WebSocket paths exposed by the backend.
    public static let webSocketPaths: [String] = [
        "/api/playback/ws",
        "/ws",
    ]

    /// Substitutes `{name}` path parameters and appends percent-encoded query parameters.
    func resolvedPath(
        pathParameters: [String: String] = [:],
        query: [(String, String)] = []
    ) throws -> String {
        var resolved = pathTemplate
        for (key, value) in pathParameters {
            let token = "{\(key)}"
            if value.isEmpty || value == "." || value == ".." {
                throw VerifiedConnectionError.invalidRequest("invalid path parameter \(key)")
            }
            let encoded = try Self.encodePathSegment(value)
            resolved = resolved.replacingOccurrences(of: token, with: encoded)
        }
        if resolved.contains("{") || resolved.contains("}") {
            throw VerifiedConnectionError.invalidRequest("unresolved path parameter in \(resolved)")
        }
        guard !query.isEmpty else {
            return resolved
        }
        let encodedQuery = try query.map { key, value in
            "\(try Self.encodeQueryComponent(key))=\(try Self.encodeQueryComponent(value))"
        }.joined(separator: "&")
        return "\(resolved)?\(encodedQuery)"
    }

    // Explicit RFC 3986 unreserved ASCII set so non-ASCII characters are percent-encoded.
    private static let unreservedASCII = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )
    private static let pathSegmentAllowed = unreservedASCII
    private static let queryComponentAllowed = unreservedASCII

    private static func encodePathSegment(_ raw: String) throws -> String {
        guard let out = raw.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) else {
            throw VerifiedConnectionError.invalidRequest("path parameter cannot be encoded")
        }
        return out
    }

    private static func encodeQueryComponent(_ raw: String) throws -> String {
        guard let out = raw.addingPercentEncoding(withAllowedCharacters: queryComponentAllowed) else {
            throw VerifiedConnectionError.invalidRequest("query value cannot be encoded")
        }
        return out
    }
}
