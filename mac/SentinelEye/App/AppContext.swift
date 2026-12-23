// The one object every screen receives: API access with the session applied, who is signed in, and navigation.
// Screens call `send`/`decode` here rather than APIClient, so a 401 or a two-factor demand is handled in one place.

import Foundation
import Observation
import SentinelCore

@MainActor
@Observable
public final class AppContext {
    public let session: SessionStore
    public let router: Router
    /// False during launch, sign-in and two-factor setup. Windows other than the main one must check it.
    public internal(set) var isShellOpen = false
    @ObservationIgnored public private(set) lazy var loginItem = LoginItemController(service: SMAppServiceLoginItemService())
    /// The bell, the exports tray and the events list of whoever is signed in. They outlive their views.
    @ObservationIgnored private(set) lazy var features = ShellFeatures(context: self)
    /// True while the engine is being restarted: polling waits, so a dead port isn't taken for a stranger.
    @ObservationIgnored var isRestarting = false
    /// The engine's own exports folder, which is never shown in the Finder; nil when the engine isn't ours.
    @ObservationIgnored var internalExportsDirectory: URL?

    /// Makes a further verified connection to the current backend, for a WebSocket; nil while the engine is down.
    @ObservationIgnored var makeConnection: (() -> VerifiedConnection)?
    @ObservationIgnored private let sockets: SocketRegistry

    init(session: SessionStore, router: Router, sockets: SocketRegistry) {
        self.session = session
        self.router = router
        self.sockets = sockets
    }

    /// `ownConnection` is for slow answers, which would otherwise hold up every other request.
    @discardableResult
    public func send(
        _ endpoint: APIEndpoint,
        pathParameters: [String: String] = [:],
        query: [(String, String)] = [],
        headers: [String: String] = [:],
        body: Data? = nil,
        ownConnection: Bool = false
    ) async throws -> LoopbackHTTPResponse {
        try await withSession(isExtraConnection: ownConnection) { client, cookie in
            let response = try await client.core.send(
                endpoint,
                pathParameters: pathParameters,
                query: query,
                headers: headers,
                body: body,
                cookie: cookie,
                ownConnection: ownConnection
            )
            await session.applyResponseHeaders(response.headers, sentCookie: cookie)
            return response
        }
    }

    /// Streams a finished export into `destination`, which only a complete download replaces.
    func downloadExport(jobID: String, to destination: URL) async throws -> ExportDownload {
        try await withSession(isExtraConnection: true) { client, cookie in
            try await ExportDownloader(client: client.core, cookie: cookie).download(jobID: jobID, to: destination)
        }
    }

    private func withSession<T>(
        isExtraConnection: Bool, _ request: (APIClient, String?) async throws -> T
    ) async throws -> T {
        guard let client = session.apiClient else { throw VerifiedConnectionError.connectionClosed }
        let cookie = await session.currentCookieHeader()
        do {
            return try await request(client, cookie)
        } catch let error as APIError {
            await session.handleHTTPFailure(error, sentCookie: cookie, currentRoute: router.currentRoute.hashPath)
            throw error
        } catch {
            // An extra connection says its own hello, and silence there is no evidence against the engine: reporting
            // it would restart a busy one. A wrong answer still counts, and the shared connection judges silence.
            if isExtraConnection, case VerifiedConnectionError.unanswered = error { throw error }
            session.reportIfUnverified(error, from: client)
            throw error
        }
    }

    public func decode<T: Decodable>(
        _ type: T.Type,
        from endpoint: APIEndpoint,
        pathParameters: [String: String] = [:],
        query: [(String, String)] = [],
        headers: [String: String] = [:],
        body: Data? = nil
    ) async throws -> T {
        let response = try await send(
            endpoint,
            pathParameters: pathParameters,
            query: query,
            headers: headers,
            body: body
        )
        do {
            return try JSONDecoder().decode(type, from: response.body)
        } catch {
            throw APIError.decodingError("unexpected \(endpoint) response")
        }
    }

    // MARK: - WebSockets

    /// Registers how to close a WebSocket, so signing out ends it (AC-217). Unregister when the socket ends itself.
    public func registerSocket(close: @escaping @Sendable () async -> Void) async -> UUID {
        await sockets.add(close)
    }

    public func unregisterSocket(_ id: UUID) async {
        await sockets.remove(id)
    }

    /// Reports the close code of a WebSocket; 4401 ends the session. `sentCookie` is the cookie it was opened with, so
    /// a socket left over from an earlier session can't end the current one.
    public func socketClosed(code: Int, sentCookie: String?) async {
        await session.handleWebSocketClose(code: code, sentCookie: sentCookie, currentRoute: router.currentRoute.hashPath)
    }
}

actor SocketRegistry {
    private var closers: [UUID: @Sendable () async -> Void] = [:]

    func add(_ close: @escaping @Sendable () async -> Void) -> UUID {
        let id = UUID()
        closers[id] = close
        return id
    }

    func remove(_ id: UUID) {
        closers[id] = nil
    }

    func closeAll() async {
        let all = closers.values
        closers = [:]
        for close in all {
            await close()
        }
    }
}
