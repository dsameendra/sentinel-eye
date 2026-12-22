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

/// An upgrade status that is an answer about the stream or the backend, not a failed verification.
private struct MSEUpgradeRefused: Error {
    let status: Int
}

/// A one-slot handoff behind ``MSEClient/events()``: `send` returns only when the consumer comes back for
/// the next event, so a slow consumer stops the socket reads instead of filling memory.
private actor EventHandoff {
    private var offered: MSEClientEvent?
    private var taken = false
    private var sender: CheckedContinuation<Void, Never>?
    private var receiver: CheckedContinuation<MSEClientEvent?, Never>?
    private var stopped = false
    private var finished = false

    func send(_ event: MSEClientEvent) async {
        if stopped { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            sender = done
            if let receiver {
                self.receiver = nil
                taken = true
                receiver.resume(returning: event)
            } else {
                offered = event
            }
        }
    }

    func next() async -> MSEClientEvent? {
        if taken {
            taken = false
            sender?.resume()
            sender = nil
        }
        if let event = offered {
            offered = nil
            taken = true
            return event
        }
        if finished { return nil }
        return await withCheckedContinuation { receiver = $0 }
    }

    /// Drops anything still to be delivered and releases a waiting producer, which then closes the socket.
    func stop() {
        stopped = true
        offered = nil
        sender?.resume()
        sender = nil
    }

    /// Ends the stream, once the producer has closed the socket.
    func finish() {
        finished = true
        stop()
        receiver?.resume(returning: nil)
        receiver = nil
    }
}

/// Cancels the producer when the stream that holds it is dropped (an unfolding stream reports no termination).
private final class CancelOnDeinit: Sendable {
    private let task: Task<Void, Never>

    init(_ task: Task<Void, Never>) { self.task = task }

    deinit { task.cancel() }
}

/// fMP4/MSE live WebSocket client speaking go2rtc's MSE protocol over ``VerifiedConnection``.
public final class MSEClient: Sendable {
    public static let mseCodecs: String = "avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0"
    public static let initialMessage: String = "{\"type\":\"mse\",\"value\":\"avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0\"}"
    public static let defaultMaximumMessageSize: Int = 64 * 1024 * 1024
    public static let defaultStallTimeout: Duration = .seconds(2)
    /// AC-304's reconnect time.
    public static let defaultStartupTimeout: Duration = .seconds(12)
    public static let backoffSchedule: [Double] = [0.25, 0.5, 1.0, 2.0]
    /// For the two writes nothing else bounds: the first message and the close frame.
    static let sendTimeout: Duration = .seconds(2)

    /// The configured limit, for ``defaultOpener``: an opener's signature does not carry it.
    @TaskLocal private static var openerMaximumMessageSize: Int?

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
            maximumMessageSize: openerMaximumMessageSize ?? defaultMaximumMessageSize
        )
    }

    public func streamPath() -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = config.streamName.addingPercentEncoding(withAllowedCharacters: allowed) ?? config.streamName
        return "/ws?src=\(encoded)"
    }

    /// Ends the current ``events()`` stream and closes its socket.
    public func cancel() {
        runner.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    /// ``run(_:)`` as a stream. The socket is read only as fast as the stream is consumed. One stream at a
    /// time: a second call ends the first.
    public func events() -> AsyncStream<MSEClientEvent> {
        let handoff = EventHandoff()
        let task = Task { [weak self] in
            await withTaskCancellationHandler {
                await self?.run { await handoff.send($0) }
                await handoff.finish()
            } onCancel: {
                Task { await handoff.stop() }
            }
        }
        runner.withLock { current in
            current?.cancel()
            current = task
        }
        let lease = CancelOnDeinit(task)
        return AsyncStream(unfolding: {
            _ = lease
            return await handoff.next()
        }, onCancel: {
            task.cancel()
        })
    }

    /// Connects in the caller's task and keeps reconnecting, each time with a fresh hello, until that task is
    /// cancelled or the answer is final: a failed proof, a 4401 or 4403 or an HTTP 401/403 (and, without
    /// `reconnectOnNormalClose`, a 1000).
    ///
    /// The next socket read waits until `deliver` returns. If it throws, the connection's data is rejected:
    /// the socket is closed and reopened with back-off.
    public func run(_ deliver: (MSEClientEvent) async throws -> Void) async {
        var attempt = 0
        while !Task.isCancelled {
            do {
                let session = try await Self.$openerMaximumMessageSize.withValue(config.maximumMessageSize) {
                    try await opener(connection, streamPath(), config.cookie)
                }
                let again: Bool
                do {
                    again = try await serve(session, attempt: &attempt, deliver)
                } catch {
                    again = true
                }
                await session.close()
                guard again else { return }
            } catch let refused as MSEUpgradeRefused {
                if refused.status == 401 {
                    try? await deliver(.closed(code: 4401, action: .authRequired))
                    return
                }
                if refused.status == 403 {
                    try? await deliver(.failed("The video engine refused this stream (HTTP 403)"))
                    return
                }
            } catch let error as VerifiedConnectionError {
                // A wrong answer is never retried (AC-029). No answer at all is, with a new hello.
                if error.isFinal {
                    if !Task.isCancelled { try? await deliver(.failed(error.description)) }
                    return
                }
            } catch {
                // A transport error after a good hello: the next attempt proves the listener again.
            }

            if Task.isCancelled { return }
            let delay = Self.backoffDelay(attempt: attempt)
            try? await deliver(.reconnecting(attempt: attempt, delay: delay))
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
        _ deliver: (MSEClientEvent) async throws -> Void
    ) async throws -> Bool {
        do {
            try await Self.withDeadline(Self.sendTimeout) { try await session.sendText(Self.initialMessage) }
        } catch {
            return true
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
                return true
            }
            guard let message else {
                try await deliver(.stalled)
                return true
            }
            let received = clock.now
            switch message {
            case let .text(text):
                if let event = Self.parseServerText(text) {
                    try await deliver(event)
                }
            case let .binary(data):
                guard data.count <= config.maximumMessageSize else {
                    try await deliver(.closed(code: 1009, action: .protocolError))
                    return true
                }
                try await deliver(.fragment(data))
                if hasMedia || !Self.isInitSegment(data) {
                    hasMedia = true
                    // Only media the consumer accepted resets the back-off.
                    attempt = 0
                    deadline = clock.now + config.stallTimeout
                    continue
                }
            case let .closed(code, _):
                let action = Self.classifyClose(code: code)
                try await deliver(.closed(code: code, action: action))
                if action == .authRequired || action == .forbidden { return false }
                return action != .stopped || config.reconnectOnNormalClose
            }
            // The time the consumer took is not silence from the camera.
            deadline += received.duration(to: clock.now)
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

    /// Runs `operation`, cancelling it and throwing `.timeout` after `limit`.
    fileprivate static func withDeadline<T: Sendable>(
        _ limit: Duration,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: limit)
                throw VerifiedConnectionError.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw VerifiedConnectionError.connectionClosed
            }
            return first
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
        let upgraded = try await MSEClient.withDeadline(openTimeout) {
            try await socket.upgrade(path: path, cookie: cookie)
        }

        do {
            let status = upgraded.response.status
            if [401, 403, 500, 503].contains(status) {
                throw MSEUpgradeRefused(status: status)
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
            // RFC 6455 5.4 and 5.5: control frames are short and whole; a message's frames are not interleaved.
            if frame.opcode >= 0x8, !frame.fin || frame.payload.count > 125 {
                return await reject(1002, "fragmented or oversized control frame")
            }
            if frame.opcode == 0x1 || frame.opcode == 0x2, fragmentedOpcode != nil {
                return await reject(1002, "new data frame inside a fragmented message")
            }

            switch frame.opcode {
            case 0x0: // continuation
                guard let baseOpcode = fragmentedOpcode else {
                    return await reject(1002, "unexpected continuation frame")
                }
                guard fragmentedPayload.count + frame.payload.count <= maximumMessageSize else {
                    return await reject(1009, "message too large")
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
                await sendClose(Data(frame.payload.prefix(2)))
                return .closed(code: code, reason: reason)
            case 0x9: // ping
                try await sendFrame(opcode: 0xA, payload: frame.payload)
            case 0xA: // pong
                continue
            default:
                return await reject(1002, "unsupported opcode \(frame.opcode)")
            }
        }
        return .closed(code: 1000, reason: "closed")
    }

    /// Always releases the socket, also after the peer closed first.
    func close() async {
        if !closed {
            await sendClose(Data([0x03, 0xE8]))
        }
        await transport.close()
    }

    /// Ends the session over a protocol violation.
    private func reject(_ code: UInt16, _ reason: String) async -> MSEWireMessage {
        await sendClose(Data([UInt8(code >> 8), UInt8(code & 0xFF)]))
        return .closed(code: code, reason: reason)
    }

    private func sendClose(_ payload: Data) async {
        closed = true
        try? await MSEClient.withDeadline(MSEClient.sendTimeout) {
            try await self.sendFrame(opcode: 0x8, payload: payload)
        }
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
