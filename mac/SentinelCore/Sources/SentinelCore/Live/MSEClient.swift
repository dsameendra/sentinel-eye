import Foundation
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
        // The framing is shared with the playback socket (LoopbackWebSocketSession.swift). Hello plus upgrade get
        // 5 s, so a listener that never answers cannot hang a tile.
        do {
            return try await LoopbackWebSocketSession.open(
                connection: connection,
                path: path,
                cookie: cookie,
                maximumMessageSize: openerMaximumMessageSize ?? defaultMaximumMessageSize,
                timeout: .seconds(5)
            )
        } catch let rejected as WebSocketUpgradeRejected {
            if [401, 403, 500, 503].contains(rejected.status) {
                throw MSEUpgradeRefused(status: rejected.status)
            }
            throw rejected.underlying
        }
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
    static func withDeadline<T: Sendable>(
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
