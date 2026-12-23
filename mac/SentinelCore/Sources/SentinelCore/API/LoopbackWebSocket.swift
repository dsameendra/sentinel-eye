import CryptoKit
import Foundation
import Security

/// WebSocket handshake client that always executes a fresh `p=ws` hello
/// verification on an independent connection immediately before sending the Upgrade request.
public final class LoopbackWebSocket: Sendable {
    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    public let connection: VerifiedConnection

    public init(connection: VerifiedConnection) {
        self.connection = connection
    }

    /// The upgrade exchange before its response is judged. `response.body` holds any bytes the server sent
    /// after the 101 head. The caller owns `transport`.
    struct Upgrade: Sendable {
        let response: LoopbackHTTPResponse
        let transport: any LoopbackTransport
        let wsKey: String
    }

    public func connect(
        path: String,
        headers: [String: String] = [:],
        cookie: String? = nil
    ) async throws -> LoopbackHTTPResponse {
        let upgraded = try await upgrade(path: path, headers: headers, cookie: cookie)
        do {
            try Self.validateUpgradeResponse(upgraded.response, wsKey: upgraded.wsKey, port: connection.port)
        } catch {
            await upgraded.transport.close()
            throw error
        }
        return LoopbackHTTPResponse(
            status: upgraded.response.status,
            headers: upgraded.response.headers,
            body: Data()
        )
    }

    /// Hello, then the credentialed Upgrade request on that same connection (AC-029).
    func upgrade(
        path: String,
        headers: [String: String] = [:],
        cookie: String? = nil
    ) async throws -> Upgrade {
        try LoopbackHTTP.validateNoControlChars(connection.host, field: "host")
        try LoopbackHTTP.validateRequestTarget(path)
        if let cookie {
            try LoopbackHTTP.validateNoControlChars(cookie, field: "cookie")
        }

        let suppressed: Set<String> = [
            "host",
            "origin",
            "referer",
            "upgrade",
            "connection",
            "sec-websocket-version",
            "sec-websocket-key",
            "x-sentinel-app",
            "cookie",
            "transfer-encoding",
        ]
        var extraHeaderLines: [String] = []
        for (rawKey, value) in headers {
            try LoopbackHTTP.validateNoControlChars(rawKey, field: "header key")
            try LoopbackHTTP.validateNoControlChars(value, field: "header value")
            let trimmedKey = rawKey.trimmingCharacters(in: .whitespaces)
            try LoopbackHTTP.validateHeaderName(trimmedKey)
            if suppressed.contains(trimmedKey.lowercased()) {
                continue
            }
            extraHeaderLines.append("\(trimmedKey): \(value)")
        }

        let transport = try await connection.verifyIndependentWebSocketTransport()

        var keyBytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, keyBytes.count, &keyBytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        let wsKey = Data(keyBytes).base64EncodedString()

        let hostHeader = VerifiedConnection.hostHeaderValue(host: connection.host, port: connection.port)
        var lines = [
            "GET \(path) HTTP/1.1",
            "Host: \(hostHeader)",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Version: 13",
            "Sec-WebSocket-Key: \(wsKey)",
            "X-Sentinel-App: \(connection.secret.rawValue)",
        ]

        if let cookieValue = LoopbackHTTP.cookieHeaderValue(from: cookie) {
            lines.append("Cookie: \(cookieValue)")
        }
        lines.append(contentsOf: extraHeaderLines)

        let wire = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        do {
            try await transport.send(wire)
            let response = try await HTTPWireParser.readResponse(
                from: transport,
                port: connection.port,
                maxBodyBytes: 16 * 1024
            )
            return Upgrade(response: response, transport: transport, wsKey: wsKey)
        } catch {
            await transport.close()
            throw error
        }
    }

    static func validateUpgradeResponse(
        _ response: LoopbackHTTPResponse,
        wsKey: String,
        port: UInt16
    ) throws {
        guard response.status == 101 else {
            throw VerifiedConnectionError.unverified(
                port: port,
                reason: "unexpected websocket upgrade status \(response.status)"
            )
        }

        let lower = Dictionary(
            response.headers.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { _, latest in latest }
        )

        guard let upgrade = lower["upgrade"],
              upgrade.trimmingCharacters(in: .whitespaces).lowercased() == "websocket"
        else {
            throw VerifiedConnectionError.unverified(port: port, reason: "missing or invalid Upgrade header")
        }

        guard let connHeader = lower["connection"] else {
            throw VerifiedConnectionError.unverified(port: port, reason: "missing Connection header")
        }
        let tokens = connHeader
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard tokens.contains("upgrade") else {
            throw VerifiedConnectionError.unverified(port: port, reason: "missing upgrade token in Connection header")
        }

        let expectedAccept = Data(Insecure.SHA1.hash(data: Data((wsKey + wsGUID).utf8))).base64EncodedString()
        guard let accept = lower["sec-websocket-accept"],
              accept.trimmingCharacters(in: .whitespaces) == expectedAccept
        else {
            throw VerifiedConnectionError.unverified(port: port, reason: "invalid Sec-WebSocket-Accept header")
        }
    }
}
