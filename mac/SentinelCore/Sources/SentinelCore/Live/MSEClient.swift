import Foundation
import Security
import Synchronization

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
    /// How long a connection may go without binary data once media has arrived.
    public let stallTimeout: Duration
    /// How long a new connection has to deliver its first media message.
    public let startupTimeout: Duration
    public let maximumMessageSize: Int
    /// The backend closes with 1000 when go2rtc drops the stream (a restart, a settings save), so a live
    /// tile sets this. Off, a 1000 ends the event stream.
    public let reconnectOnNormalClose: Bool

    public init(
        streamName: String,
        cookie: String? = nil,
        stallTimeout: Duration = MSEClient.defaultStallTimeout,
        startupTimeout: Duration = MSEClient.defaultStartupTimeout,
        maximumMessageSize: Int = MSEClient.defaultMaximumMessageSize,
        reconnectOnNormalClose: Bool = false
    ) {
        self.streamName = streamName
        self.cookie = cookie
        self.stallTimeout = stallTimeout
        self.startupTimeout = startupTimeout
        self.maximumMessageSize = maximumMessageSize
        self.reconnectOnNormalClose = reconnectOnNormalClose
    }
}

/// The verified listener refused the upgrade (HTTP 403): the backend's 1008 cases, sent before accept (W-005).
private struct MSEUpgradeRefused: Error {}

/// fMP4/MSE live WebSocket client speaking go2rtc's MSE protocol over ``VerifiedConnection``.
public final class MSEClient: Sendable {
    public static let mseCodecs: String = "avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0"
    public static let initialMessage: String = "{\"type\":\"mse\",\"value\":\"avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0\"}"
    public static let defaultMaximumMessageSize: Int = 64 * 1024 * 1024
    public static let defaultStallTimeout: Duration = .seconds(2)
    /// AC-304's reconnect time.
    public static let defaultStartupTimeout: Duration = .seconds(12)
    public static let backoffSchedule: [Double] = [0.25, 0.5, 1.0, 2.0]

    private let connection: VerifiedConnection
    private let config: MSEClientConfig
    private let opener: MSEWebSocketOpener
    private let sleeper: @Sendable (Duration) async throws -> Void
    /// The task behind the live ``events()`` stream. A lock, not an actor, so that `cancel()` has taken
    /// effect when it returns and a following `events()` call is not cancelled by it.
    private let runner = Mutex<Task<Void, Never>?>(nil)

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

    /// Ends the current event stream and closes its socket.
    public func cancel() {
        runner.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    /// Connects, and keeps reconnecting with a fresh hello after a stall, a dropped socket or a close other
    /// than 1000. Only `.failed` (the listener did not prove itself) and, without
    /// `reconnectOnNormalClose`, a 1000 end the stream. One stream at a time: a second call ends the first.
    public func events() -> AsyncStream<MSEClientEvent> {
        AsyncStream { continuation in
            let task = Task { [weak self] in
                await self?.run(continuation)
                continuation.finish()
            }
            runner.withLock { current in
                current?.cancel()
                current = task
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(_ out: AsyncStream<MSEClientEvent>.Continuation) async {
        var attempt = 0
        while !Task.isCancelled {
            do {
                let session = try await opener(connection, streamPath(), config.cookie)
                let again = await serve(session, attempt: &attempt, out: out)
                await session.close()
                guard again else { return }
            } catch is MSEUpgradeRefused {
                out.yield(.closed(code: 1008, action: .protocolError))
            } catch let error as VerifiedConnectionError {
                switch error {
                case .unverified, .invalidRequest:
                    // Never retried with credentials on this listener (AC-029).
                    if !Task.isCancelled { out.yield(.failed(error.description)) }
                    return
                case .connectionClosed, .timeout:
                    break
                }
            } catch {
                // A transport error after a good hello: the next attempt proves the listener again.
            }

            if Task.isCancelled { return }
            let delay = Self.backoffDelay(attempt: attempt)
            out.yield(.reconnecting(attempt: attempt, delay: delay))
            attempt += 1
            do {
                try await sleeper(delay)
            } catch {
                return
            }
        }
    }

    /// Runs one open socket until it ends. Returns true when it should be reopened.
    private func serve(
        _ session: any MSEWebSocketSession,
        attempt: inout Int,
        out: AsyncStream<MSEClientEvent>.Continuation
    ) async -> Bool {
        do {
            try await session.sendText(Self.initialMessage)
        } catch {
            return !Task.isCancelled
        }

        // AC-301: go2rtc sends the init segment at once and media only from the next keyframe, which can be
        // longer away than `stallTimeout`. So the stall watchdog arms on the first media message, and until then
        // the connection has `startupTimeout`. Text never moves the deadline.
        let clock = ContinuousClock()
        var deadline = clock.now + config.startupTimeout
        var hasMedia = false

        while !Task.isCancelled {
            let message: MSEWireMessage?
            do {
                message = try await Self.receive(from: session, until: deadline)
            } catch {
                return !Task.isCancelled
            }
            guard let message else {
                out.yield(.stalled)
                return true
            }
            switch message {
            case let .text(text):
                if let event = Self.parseServerText(text) {
                    out.yield(event)
                }
            case let .binary(data):
                guard data.count <= config.maximumMessageSize else {
                    out.yield(.closed(code: 1009, action: .protocolError))
                    return true
                }
                if hasMedia || !Self.isInitSegment(data) {
                    hasMedia = true
                    attempt = 0
                    deadline = clock.now + config.stallTimeout
                }
                out.yield(.fragment(data))
            case let .closed(code, _):
                let action = Self.classifyClose(code: code)
                out.yield(.closed(code: code, action: action))
                return action != .stopped || config.reconnectOnNormalClose
            }
        }
        return false
    }

    /// Whether a binary message opens with an `ftyp` or `moov` box.
    private static func isInitSegment(_ data: Data) -> Bool {
        let type = data.dropFirst(4).prefix(4)
        return type.elementsEqual("ftyp".utf8) || type.elementsEqual("moov".utf8)
    }

    /// The next message, or nil when `deadline` passes first.
    private static func receive(
        from session: any MSEWebSocketSession,
        until deadline: ContinuousClock.Instant
    ) async throws -> MSEWireMessage? {
        try await withThrowingTaskGroup(of: MSEWireMessage?.self) { group in
            group.addTask { try await session.receive() }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }
}

// MARK: - Production RFC 6455 WebSocket session over VerifiedConnection / LoopbackTransport

private actor LoopbackMSEWebSocketSession: MSEWebSocketSession {
    /// Bounds hello plus upgrade, so a listener that never answers the upgrade cannot hang a tile.
    private static let openTimeout: Duration = .seconds(5)

    private let transport: any LoopbackTransport
    private let maximumMessageSize: Int
    private var readBuffer: Data
    private var closed = false
    private var fragmentedOpcode: UInt8?
    private var fragmentedPayload = Data()

    private init(transport: any LoopbackTransport, maximumMessageSize: Int, initial: Data) {
        self.transport = transport
        self.maximumMessageSize = maximumMessageSize
        self.readBuffer = initial
    }

    static func open(
        connection: VerifiedConnection,
        path: String,
        cookie: String?,
        maximumMessageSize: Int
    ) async throws -> LoopbackMSEWebSocketSession {
        let socket = LoopbackWebSocket(connection: connection)
        let upgraded = try await withThrowingTaskGroup(of: LoopbackWebSocket.Upgrade.self) { group in
            group.addTask { try await socket.upgrade(path: path, cookie: cookie) }
            group.addTask {
                try await Task.sleep(for: openTimeout)
                throw VerifiedConnectionError.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw VerifiedConnectionError.connectionClosed
            }
            return first
        }

        do {
            if upgraded.response.status == 403 {
                throw MSEUpgradeRefused()
            }
            try LoopbackWebSocket.validateUpgradeResponse(
                upgraded.response,
                wsKey: upgraded.wsKey,
                port: connection.port
            )
        } catch {
            await upgraded.transport.close()
            throw error
        }
        return LoopbackMSEWebSocketSession(
            transport: upgraded.transport,
            maximumMessageSize: maximumMessageSize,
            initial: upgraded.response.body
        )
    }

    func sendText(_ text: String) async throws {
        guard !closed else { throw VerifiedConnectionError.connectionClosed }
        try await sendFrame(opcode: 0x1, payload: Data(text.utf8))
    }

    func receive() async throws -> MSEWireMessage {
        while !closed {
            guard let frame = try await readNextFrame() else {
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
                    fragmentedPayload = Data()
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
                var code: UInt16?
                var reason = ""
                if frame.payload.count >= 2 {
                    let b = frame.payload.startIndex
                    code = (UInt16(frame.payload[b]) << 8) | UInt16(frame.payload[b + 1])
                    reason = String(decoding: frame.payload[(b + 2)...], as: UTF8.self)
                }
                closed = true
                try? await sendFrame(opcode: 0x8, payload: Data(frame.payload.prefix(2)))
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

    /// Always releases the socket, also after the peer closed first.
    func close() async {
        if !closed {
            closed = true
            try? await sendFrame(opcode: 0x8, payload: Data([0x03, 0xE8]))
        }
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
        let out = Data(readBuffer.prefix(count))
        readBuffer = Data(readBuffer.dropFirst(count))
        return out
    }

    private func readNextFrame() async throws -> RawWSFrame? {
        guard try await ensureBytes(2) else { return nil }
        let head = consume(2)
        let b0 = head[head.startIndex]
        let b1 = head[head.startIndex + 1]

        let fin = (b0 & 0x80) != 0
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        let len7 = UInt64(b1 & 0x7F)

        var payloadLen64 = len7
        if len7 >= 126 {
            let width = len7 == 126 ? 2 : 8
            guard try await ensureBytes(width) else { return nil }
            payloadLen64 = consume(width).reduce(0) { ($0 << 8) | UInt64($1) }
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
}
