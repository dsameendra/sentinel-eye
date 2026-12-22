import CryptoKit
import Foundation
import Security

/// Wire-level WebSocket frame delivered by an ``MSEWebSocketSession``.
public enum MSEWireMessage: Equatable, Sendable {
    case text(String)
    case binary(Data)
    case closed(code: UInt16?, reason: String)
}

/// Action policy derived from a WebSocket close code.
public enum MSECloseAction: Equatable, Sendable {
    case reconnect
    case authRequired
    case forbidden
    case protocolError
    case stopped
}

/// High-level events emitted by ``MSEClient``.
public enum MSEClientEvent: Equatable, Sendable {
    case connected(codecHeader: String?)
    case fragment(Data)
    case serverError(String)
    case stalled
    case closed(code: UInt16?, action: MSECloseAction)
    case reconnecting(attempt: Int, delay: Duration)
    case failed(String)
}

/// Minimal async WebSocket session interface for ``MSEClient``.
public protocol MSEWebSocketSession: Sendable {
    func sendText(_ text: String) async throws
    func receive() async throws -> MSEWireMessage
    func close() async
}

/// Opens a verified WebSocket session for a go2rtc MSE live stream.
public typealias MSEWebSocketOpener = @Sendable (
    _ connection: VerifiedConnection,
    _ path: String,
    _ cookie: String?
) async throws -> any MSEWebSocketSession

/// Configuration for ``MSEClient``.
public struct MSEClientConfig: Equatable, Sendable {
    public let streamName: String
    public let cookie: String?
    public let stallTimeout: Duration
    public let maximumMessageSize: Int

    public init(
        streamName: String,
        cookie: String? = nil,
        stallTimeout: Duration = MSEClient.defaultStallTimeout,
        maximumMessageSize: Int = MSEClient.defaultMaximumMessageSize
    ) {
        self.streamName = streamName
        self.cookie = cookie
        self.stallTimeout = stallTimeout
        self.maximumMessageSize = maximumMessageSize
    }
}

/// fMP4/MSE live WebSocket client speaking go2rtc's MSE protocol over ``VerifiedConnection``.
public final class MSEClient: Sendable {
    public static let mseCodecs: String = "avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0"
    public static let initialMessage: String = "{\"type\":\"mse\",\"value\":\"avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0\"}"
    public static let defaultMaximumMessageSize: Int = 64 * 1024 * 1024
    public static let defaultStallTimeout: Duration = .seconds(2)
    public static let backoffSchedule: [Double] = [0.25, 0.5, 1.0, 2.0]

    private let connection: VerifiedConnection
    private let config: MSEClientConfig
    private let opener: MSEWebSocketOpener
    private let sleeper: @Sendable (Duration) async throws -> Void
    private let state = CancelState()

    private actor CancelState {
        private var cancelled = false
        private var task: Task<Void, Never>?
        private var activeSession: (any MSEWebSocketSession)?

        func isCancelled() -> Bool { cancelled }

        func setTask(_ newTask: Task<Void, Never>) {
            if cancelled {
                newTask.cancel()
            } else {
                task = newTask
            }
        }

        func setSession(_ session: (any MSEWebSocketSession)?) {
            activeSession = session
        }

        func cancel() async {
            cancelled = true
            task?.cancel()
            task = nil
            if let session = activeSession {
                activeSession = nil
                await session.close()
            }
        }
    }

    public init(
        connection: VerifiedConnection,
        config: MSEClientConfig,
        opener: @escaping MSEWebSocketOpener = MSEClient.defaultOpener,
        sleeper: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.connection = connection
        self.config = config
        self.opener = opener
        self.sleeper = sleeper
    }

    public static func backoffDelay(attempt: Int) -> Duration {
        let clamped = max(0, min(attempt, backoffSchedule.count - 1))
        let ms = Int64((backoffSchedule[clamped] * 1000.0).rounded())
        return .milliseconds(ms)
    }

    public static func classifyClose(code: UInt16?) -> MSECloseAction {
        switch code {
        case 4401: return .authRequired
        case 4403: return .forbidden
        case 1008: return .protocolError
        case 1000: return .stopped
        default: return .reconnect
        }
    }

    public static func parseServerText(_ text: String) -> MSEClientEvent? {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String
        else {
            return nil
        }
        switch type {
        case "mse":
            return .connected(codecHeader: json["value"] as? String)
        case "error":
            return .serverError((json["value"] as? String) ?? "unknown error")
        default:
            return nil
        }
    }

    public static func defaultOpener(
        connection: VerifiedConnection,
        path: String,
        cookie: String?
    ) async throws -> any MSEWebSocketSession {
        try await LoopbackMSEWebSocketSession.open(
            connection: connection,
            path: path,
            cookie: cookie,
            maximumMessageSize: defaultMaximumMessageSize
        )
    }

    public func streamPath() -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = config.streamName.addingPercentEncoding(withAllowedCharacters: allowed) ?? config.streamName
        return "/ws?src=\(encoded)"
    }

    public func cancel() {
        Task {
            await state.cancel()
        }
    }

    public func events() -> AsyncStream<MSEClientEvent> {
        AsyncStream { continuation in
            let runner = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                await self.runLoop(continuation: continuation)
                continuation.finish()
            }
            Task {
                await self.state.setTask(runner)
            }
            continuation.onTermination = { [weak self] _ in
                runner.cancel()
                guard let self else { return }
                Task {
                    await self.state.cancel()
                }
            }
        }
    }

    private func isStopped() async -> Bool {
        if Task.isCancelled { return true }
        return await state.isCancelled()
    }

    private func runLoop(continuation: AsyncStream<MSEClientEvent>.Continuation) async {
        var attempt = 0
        let path = streamPath()

        while !(await isStopped()) {
            let session: any MSEWebSocketSession
            do {
                session = try await opener(connection, path, config.cookie)
            } catch let err as VerifiedConnectionError {
                if case .unverified = err {
                    continuation.yield(.failed(err.description))
                    return
                }
                guard await handleReconnect(attempt: &attempt, continuation: continuation) else {
                    return
                }
                continue
            } catch is CancellationError {
                return
            } catch {
                continuation.yield(.failed(error.localizedDescription))
                return
            }

            await state.setSession(session)

            do {
                try await session.sendText(Self.initialMessage)
            } catch is CancellationError {
                await session.close()
                await state.setSession(nil)
                return
            } catch {
                await session.close()
                await state.setSession(nil)
                guard await handleReconnect(attempt: &attempt, continuation: continuation) else {
                    return
                }
                continue
            }

            var shouldReconnect = false
            var stalled = false

            while !(await isStopped()) {
                let messageResult = await receiveWithStallTimeout(from: session, timeout: config.stallTimeout)
                switch messageResult {
                case .cancelled:
                    await session.close()
                    await state.setSession(nil)
                    return
                case .timedOut:
                    stalled = true
                    shouldReconnect = true
                    break
                case let .failure(error):
                    if error is CancellationError {
                        await session.close()
                        await state.setSession(nil)
                        return
                    }
                    shouldReconnect = true
                    break
                case let .message(message):
                    switch message {
                    case let .text(text):
                        attempt = 0
                        if let parsed = Self.parseServerText(text) {
                            continuation.yield(parsed)
                        }
                    case let .binary(data):
                        guard data.count <= config.maximumMessageSize else {
                            await session.close()
                            await state.setSession(nil)
                            continuation.yield(.closed(code: 1009, action: .protocolError))
                            return
                        }
                        attempt = 0
                        continuation.yield(.fragment(data))
                    case let .closed(code, _):
                        let action = Self.classifyClose(code: code)
                        continuation.yield(.closed(code: code, action: action))
                        if action == .reconnect {
                            shouldReconnect = true
                        } else {
                            await session.close()
                            await state.setSession(nil)
                            return
                        }
                    }
                }

                if shouldReconnect {
                    break
                }
            }

            await session.close()
            await state.setSession(nil)

            if await isStopped() {
                return
            }

            if stalled {
                continuation.yield(.stalled)
            }

            guard shouldReconnect else {
                return
            }

            guard await handleReconnect(attempt: &attempt, continuation: continuation) else {
                return
            }
        }
    }

    private func handleReconnect(
        attempt: inout Int,
        continuation: AsyncStream<MSEClientEvent>.Continuation
    ) async -> Bool {
        if await isStopped() {
            return false
        }
        let delay = Self.backoffDelay(attempt: attempt)
        continuation.yield(.reconnecting(attempt: attempt, delay: delay))
        attempt += 1
        do {
            try await sleeper(delay)
        } catch {
            return false
        }
        return !(await isStopped())
    }

    private enum ReceiveOutcome: Sendable {
        case message(MSEWireMessage)
        case timedOut
        case cancelled
        case failure(Error)
    }

    private func receiveWithStallTimeout(
        from session: any MSEWebSocketSession,
        timeout: Duration
    ) async -> ReceiveOutcome {
        await withTaskGroup(of: ReceiveOutcome.self) { group in
            group.addTask {
                do {
                    return .message(try await session.receive())
                } catch is CancellationError {
                    return .cancelled
                } catch {
                    return .failure(error)
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                    return .timedOut
                } catch {
                    return .cancelled
                }
            }

            let first = await group.next() ?? .cancelled
            group.cancelAll()
            return first
        }
    }
}

// MARK: - Production RFC 6455 WebSocket session over VerifiedConnection / LoopbackTransport

private actor LoopbackMSEWebSocketSession: MSEWebSocketSession {
    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    private let transport: any LoopbackTransport
    private let maximumMessageSize: Int
    private var readBuffer = Data()
    private var closed = false
    private var fragmentedOpcode: UInt8?
    private var fragmentedPayload = Data()

    private init(transport: any LoopbackTransport, maximumMessageSize: Int) {
        self.transport = transport
        self.maximumMessageSize = maximumMessageSize
    }

    static func open(
        connection: VerifiedConnection,
        path: String,
        cookie: String?,
        maximumMessageSize: Int
    ) async throws -> LoopbackMSEWebSocketSession {
        try LoopbackHTTP.validateNoControlChars(connection.host, field: "host")
        try LoopbackHTTP.validateRequestTarget(path)
        if let cookie {
            try LoopbackHTTP.validateNoControlChars(cookie, field: "cookie")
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
        let wire = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        do {
            try await transport.send(wire)
            let (responseHead, leftover) = try await readUpgradeHead(from: transport, port: connection.port)
            try validateUpgradeResponse(responseHead, wsKey: wsKey, port: connection.port)
            let session = LoopbackMSEWebSocketSession(transport: transport, maximumMessageSize: maximumMessageSize)
            if !leftover.isEmpty {
                await session.seedBuffer(leftover)
            }
            return session
        } catch {
            await transport.close()
            throw error
        }
    }

    private func seedBuffer(_ data: Data) {
        readBuffer.append(data)
    }

    func sendText(_ text: String) async throws {
        guard !closed else { throw VerifiedConnectionError.connectionClosed }
        try await sendFrame(opcode: 0x1, payload: Data(text.utf8))
    }

    func receive() async throws -> MSEWireMessage {
        while !closed {
            guard let frame = try await readNextFrame() else {
                closed = true
                return .closed(code: 1006, reason: "unexpected eof")
            }

            switch frame.opcode {
            case 0x0: // continuation
                guard let baseOpcode = fragmentedOpcode else {
                    return .closed(code: 1002, reason: "unexpected continuation frame")
                }
                guard fragmentedPayload.count + frame.payload.count <= maximumMessageSize else {
                    return .closed(code: 1009, reason: "message too large")
                }
                fragmentedPayload.append(frame.payload)
                if frame.fin {
                    let complete = fragmentedPayload
                    fragmentedPayload.removeAll(keepingCapacity: false)
                    fragmentedOpcode = nil
                    if baseOpcode == 0x1 {
                        return .text(String(decoding: complete, as: UTF8.self))
                    }
                    return .binary(complete)
                }
            case 0x1: // text
                if frame.fin {
                    return .text(String(decoding: frame.payload, as: UTF8.self))
                }
                fragmentedOpcode = 0x1
                fragmentedPayload = frame.payload
            case 0x2: // binary
                if frame.fin {
                    return .binary(frame.payload)
                }
                fragmentedOpcode = 0x2
                fragmentedPayload = frame.payload
            case 0x8: // close
                let code: UInt16?
                let reason: String
                if frame.payload.count >= 2 {
                    let b = frame.payload.startIndex
                    code = (UInt16(frame.payload[b]) << 8) | UInt16(frame.payload[b + 1])
                    reason = String(decoding: frame.payload[(b + 2)...], as: UTF8.self)
                } else {
                    code = nil
                    reason = ""
                }
                closed = true
                try? await sendFrame(opcode: 0x8, payload: frame.payload.prefix(2))
                return .closed(code: code, reason: reason)
            case 0x9: // ping
                try await sendFrame(opcode: 0xA, payload: frame.payload)
            case 0xA: // pong
                continue
            default:
                return .closed(code: 1002, reason: "unsupported opcode \(frame.opcode)")
            }
        }
        return .closed(code: 1000, reason: "closed")
    }

    func close() async {
        guard !closed else { return }
        closed = true
        try? await sendFrame(opcode: 0x8, payload: Data([0x03, 0xE8]))
        await transport.close()
    }

    private struct RawWSFrame {
        let fin: Bool
        let opcode: UInt8
        let payload: Data
    }

    private func ensureBytes(_ count: Int) async throws -> Bool {
        while readBuffer.count < count {
            let chunk = try await transport.receive(maximumLength: max(64 * 1024, min(count - readBuffer.count, 1024 * 1024)))
            if chunk.isEmpty {
                return false
            }
            readBuffer.append(chunk)
        }
        return true
    }

    private func consume(_ count: Int) -> Data {
        let base = readBuffer.startIndex
        let out = Data(readBuffer[base..<(base + count)])
        if count == readBuffer.count {
            readBuffer.removeAll(keepingCapacity: true)
        } else {
            readBuffer = Data(readBuffer[(base + count)...])
        }
        return out
    }

    private func readNextFrame() async throws -> RawWSFrame? {
        guard try await ensureBytes(2) else { return nil }
        let b0 = readBuffer[readBuffer.startIndex]
        let b1 = readBuffer[readBuffer.startIndex + 1]
        _ = consume(2)

        let fin = (b0 & 0x80) != 0
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        let len7 = UInt64(b1 & 0x7F)

        let payloadLen64: UInt64
        if len7 < 126 {
            payloadLen64 = len7
        } else if len7 == 126 {
            guard try await ensureBytes(2) else { return nil }
            let ext = consume(2)
            payloadLen64 = (UInt64(ext[ext.startIndex]) << 8) | UInt64(ext[ext.startIndex + 1])
        } else {
            guard try await ensureBytes(8) else { return nil }
            let ext = consume(8)
            var value: UInt64 = 0
            for byte in ext {
                value = (value << 8) | UInt64(byte)
            }
            payloadLen64 = value
        }

        guard payloadLen64 <= UInt64(maximumMessageSize) else {
            throw VerifiedConnectionError.invalidRequest("WebSocket frame exceeds maximumMessageSize")
        }

        var maskKey: [UInt8]?
        if masked {
            guard try await ensureBytes(4) else { return nil }
            maskKey = Array(consume(4))
        }

        let payloadLen = Int(payloadLen64)
        guard try await ensureBytes(payloadLen) else { return nil }
        var payload = consume(payloadLen)
        if let maskKey {
            var bytes = Array(payload)
            for i in bytes.indices {
                bytes[i] ^= maskKey[i & 3]
            }
            payload = Data(bytes)
        }

        return RawWSFrame(fin: fin, opcode: opcode, payload: payload)
    }

    private func sendFrame(opcode: UInt8, payload: Data) async throws {
        var frame = Data()
        frame.append(0x80 | opcode) // FIN = 1

        let len = payload.count
        if len < 126 {
            frame.append(0x80 | UInt8(len))
        } else if len <= 0xFFFF {
            frame.append(0x80 | 126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(0x80 | 127)
            let len64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xFF))
            }
        }

        var mask = [UInt8](repeating: 0, count: 4)
        let status = SecRandomCopyBytes(kSecRandomDefault, 4, &mask)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        frame.append(contentsOf: mask)

        var masked = Array(payload)
        for i in masked.indices {
            masked[i] ^= mask[i & 3]
        }
        frame.append(contentsOf: masked)

        try await transport.send(frame)
    }

    private struct UpgradeHead {
        let status: Int
        let headers: [String: String]
    }

    private static func readUpgradeHead(
        from transport: any LoopbackTransport,
        port: UInt16
    ) async throws -> (UpgradeHead, Data) {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let maxHeaderBytes = 64 * 1024
        var buffer = Data()

        while true {
            if let range = buffer.range(of: delimiter) {
                let headData = Data(buffer[..<range.lowerBound])
                let leftover = Data(buffer[range.upperBound...])
                let head = try parseUpgradeHead(headData, port: port)
                return (head, leftover)
            }
            guard buffer.count < maxHeaderBytes else {
                throw VerifiedConnectionError.unverified(port: port, reason: "upgrade header too large")
            }
            let chunk = try await transport.receive(maximumLength: 16 * 1024)
            guard !chunk.isEmpty else {
                throw VerifiedConnectionError.unverified(port: port, reason: "connection closed during upgrade")
            }
            buffer.append(chunk)
        }
    }

    private static func parseUpgradeHead(_ data: Data, port: UInt16) throws -> UpgradeHead {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let statusLine = lines.first else {
            throw VerifiedConnectionError.unverified(port: port, reason: "empty upgrade response")
        }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw VerifiedConnectionError.unverified(port: port, reason: "malformed upgrade status line")
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        return UpgradeHead(status: status, headers: headers)
    }

    private static func validateUpgradeResponse(_ head: UpgradeHead, wsKey: String, port: UInt16) throws {
        guard head.status == 101 else {
            throw VerifiedConnectionError.unverified(port: port, reason: "unexpected websocket upgrade status \(head.status)")
        }
        guard head.headers["upgrade"]?.lowercased() == "websocket" else {
            throw VerifiedConnectionError.unverified(port: port, reason: "missing or invalid Upgrade header")
        }
        let connTokens = (head.headers["connection"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard connTokens.contains("upgrade") else {
            throw VerifiedConnectionError.unverified(port: port, reason: "missing upgrade token in Connection header")
        }
        let expectedAccept = Data(Insecure.SHA1.hash(data: Data((wsKey + wsGUID).utf8))).base64EncodedString()
        guard head.headers["sec-websocket-accept"] == expectedAccept else {
            throw VerifiedConnectionError.unverified(port: port, reason: "invalid Sec-WebSocket-Accept header")
        }
    }
}
