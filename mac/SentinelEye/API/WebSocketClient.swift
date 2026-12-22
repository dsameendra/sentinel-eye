import Foundation
import SentinelCore

/// Thin app-target wrapper over ``LoopbackWebSocket`` and ``VerifiedConnection``.
public final class WebSocketClient: Sendable {
    public let socket: LoopbackWebSocket

    public init(connection: VerifiedConnection) {
        self.socket = LoopbackWebSocket(connection: connection)
    }

    public init(socket: LoopbackWebSocket) {
        self.socket = socket
    }

    public func connect(
        path: String,
        headers: [String: String] = [:],
        cookie: String? = nil
    ) async throws -> LoopbackHTTPResponse {
        let base = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? path
        guard APIEndpoint.webSocketPaths.contains(base) else {
            throw VerifiedConnectionError.invalidRequest("unsupported WebSocket path")
        }
        let filtered = headers.filter { key, _ in
            let lower = key.trimmingCharacters(in: .whitespaces).lowercased()
            return lower != "origin" && lower != "referer"
        }
        return try await socket.connect(path: path, headers: filtered, cookie: cookie)
    }
}
