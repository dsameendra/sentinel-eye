import Foundation

/// Tunables of `PlaybackSocket` (the tests use a short retry interval).
public struct PlaybackSocketConfiguration: Sendable {
    /// Wait between attempts while the handshake is refused (the server is not calibrated yet: wcplayer.js, 2 s).
    public var retryInterval: Duration
    /// Retries after the first attempt, so `1 + maxRetries` attempts in all (wcplayer.js `_notReady <= 30`).
    public var maxRetries: Int
    /// URLSession's default is 1 MiB; a 1080p keyframe is 40-250 KB and a slice can be bigger.
    public var maximumMessageSize: Int

    public init(retryInterval: Duration, maxRetries: Int, maximumMessageSize: Int) {
        self.retryInterval = retryInterval
        self.maxRetries = maxRetries
        self.maximumMessageSize = maximumMessageSize
    }

    public static let `default` = PlaybackSocketConfiguration(
        retryInterval: .seconds(2), maxRetries: 30, maximumMessageSize: 64 * 1024 * 1024)
}

public enum PlaybackEvent: Equatable, Sendable {
    /// 1-based, emitted before each connection attempt.
    case attempt(Int)
    /// A JSON text message.
    case note(PlaybackNote)
    /// A binary message that parsed as a frame.
    case frame(PlaybackFrame)
    /// The last event; the stream then ends.
    case finished(PlaybackCloseDisposition, closeCode: Int?)
}

/// One open playback session: its events, a way to talk to the server and a way to hang up.
public struct PlaybackConnection: Sendable {
    /// Ends after `.finished`. Dropping the stream closes the socket.
    public let events: AsyncStream<PlaybackEvent>
    /// Never blocks; commands leave in the order given.
    public let send: @Sendable (PlaybackCommand) -> Void
    public let close: @Sendable () -> Void

    public init(events: AsyncStream<PlaybackEvent>, send: @escaping @Sendable (PlaybackCommand) -> Void,
                close: @escaping @Sendable () -> Void) {
        self.events = events
        self.send = send
        self.close = close
    }
}

/// Opens one recorder session (`start` is ISO 8601, `speed` a nice speed).
public typealias PlaybackConnector = @Sendable (_ channel: String, _ start: String, _ speed: String) -> PlaybackConnection

/// One playback session on `/api/playback/ws` (PLAYBACK-WS-PROTOCOL.md). The app builds it on a
/// `VerifiedConnection`, so every upgrade is preceded by a hello on its own connection (AC-029, AC-030); the
/// `baseURL` form is a plain, unverified URLSession WebSocket that only tests can reach. Cancelling the stream (dropping the iteration) closes
/// the socket, which releases the recorder session.
public struct PlaybackSocket: Sendable {
    public let baseURL: URL
    public let sessionCookie: String?
    public let configuration: PlaybackSocketConfiguration
    private let connection: VerifiedConnection?

    /// Internal: it sends the cookie with no hello, so app code must not reach it.
    init(baseURL: URL, sessionCookie: String?, configuration: PlaybackSocketConfiguration = .default) {
        self.baseURL = baseURL
        self.sessionCookie = sessionCookie
        self.configuration = configuration
        self.connection = nil
    }

    public init(connection: VerifiedConnection, sessionCookie: String?,
                configuration: PlaybackSocketConfiguration = .default) {
        var origin = URLComponents()
        origin.scheme = "http"
        origin.host = connection.host.contains(":") && !connection.host.hasPrefix("[")
            ? "[\(connection.host)]" : connection.host
        origin.port = Int(connection.port)
        // The host is only ever a loopback literal; anything else makes `url(base:)` fail the session.
        self.baseURL = origin.url ?? URL(fileURLWithPath: "/")
        self.sessionCookie = sessionCookie
        self.configuration = configuration
        self.connection = connection
    }

    /// Pull-based: the next message is read from the socket only while fewer than `PlaybackSocket.maxUnconsumed`
    /// events wait for the consumer. A consumer that stops reading therefore stops `receive()`, TCP backs up and
    /// the server's auto-hold pauses the recorder feed instead of this process growing without bound (AC-431).
    public func open(channel: String, start: String, speed: String) -> AsyncStream<PlaybackEvent> {
        connect(channel: channel, start: start, speed: speed).events
    }

    public func connect(channel: String, start: String, speed: String) -> PlaybackConnection {
        let pump = Pump(capacity: Self.maxUnconsumed, byteCapacity: Self.maxUnconsumedBytes)
        let outbox = Outbox()
        let task = Task {
            await run(channel: channel, start: start, speed: speed, pump: pump, outbox: outbox)
            pump.finish()
        }
        // Dropping the stream (or its iterator) releases the handle, which tears the socket down.
        let handle = Handle(pump: pump, task: task)
        return PlaybackConnection(
            events: AsyncStream(unfolding: { await handle.pump.next() }, onCancel: { handle.close() }),
            send: { outbox.put($0.jsonString) },
            close: { handle.close() })
    }

    public static let maxUnconsumed = 8
    /// And at most this many bytes of them: the next message is not read while this much waits (one message of any
    /// size still passes).
    static let maxUnconsumedBytes = 8 * 1024 * 1024
    static let handshakeTimeout: Duration = .seconds(10)
    static let pingInterval: Duration = .seconds(10)
    static let pongDeadline: Duration = .seconds(20)

    /// Commands waiting for the socket. They are sent only on a change of state, so a full box means a wedged
    /// socket, which the liveness watchdog ends.
    private final class Outbox: @unchecked Sendable {
        private static let capacity = 64
        private let lock = NSLock()
        private var queue: [String] = []
        private var waiter: CheckedContinuation<String?, Never>?

        func put(_ text: String) {
            let waiting: CheckedContinuation<String?, Never>? = lock.withLock {
                if let c = waiter { waiter = nil; return c }
                if queue.count < Self.capacity { queue.append(text) }
                return nil
            }
            waiting?.resume(returning: text)
        }

        /// The next command, or nil when the calling task is cancelled.
        func next() async -> String? {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
                    enum Step { case value(String), end, wait }
                    let step: Step = lock.withLock {
                        if Task.isCancelled { return .end }
                        if !queue.isEmpty { return .value(queue.removeFirst()) }
                        waiter = c
                        return .wait
                    }
                    switch step {
                    case .value(let text): c.resume(returning: text)
                    case .end: c.resume(returning: nil)
                    case .wait: break
                    }
                }
            } onCancel: {
                let c: CheckedContinuation<String?, Never>? = lock.withLock { defer { waiter = nil }; return waiter }
                c?.resume(returning: nil)
            }
        }
    }

    private final class Handle: @unchecked Sendable {
        let pump: Pump
        let task: Task<Void, Never>
        init(pump: Pump, task: Task<Void, Never>) { self.pump = pump; self.task = task }
        func close() { pump.abort(); task.cancel() }
        deinit { close() }
    }

    /// A bounded hand-over between the socket reader and the consumer.
    private final class Pump: @unchecked Sendable {
        private let lock = NSLock()
        private let capacity: Int
        private let byteCapacity: Int
        private var buffer: [(event: PlaybackEvent, bytes: Int)] = []
        private var bytes = 0
        private var ended = false      // no more events will be pushed
        private var aborted = false    // the consumer is gone
        private var consumer: CheckedContinuation<PlaybackEvent?, Never>?
        private var producer: CheckedContinuation<Void, Never>?

        init(capacity: Int, byteCapacity: Int) {
            self.capacity = capacity
            self.byteCapacity = byteCapacity
        }

        /// Lock held. An empty buffer (0 bytes) takes one more message, however large.
        private var hasSpace: Bool { buffer.count < capacity && bytes < byteCapacity }

        /// `bytes`: what the message took on the wire.
        func push(_ event: PlaybackEvent, bytes size: Int = 0) {
            let waiting: CheckedContinuation<PlaybackEvent?, Never>? = lock.withLock {
                if aborted { return nil }
                if let c = consumer { consumer = nil; return c }
                buffer.append((event, size))
                bytes += size
                return nil
            }
            waiting?.resume(returning: event)
        }

        func finish() {
            let c: CheckedContinuation<PlaybackEvent?, Never>? = lock.withLock {
                ended = true
                defer { consumer = nil }
                return buffer.isEmpty ? consumer : nil
            }
            c?.resume(returning: nil)
        }

        func abort() {
            let (c, p): (CheckedContinuation<PlaybackEvent?, Never>?, CheckedContinuation<Void, Never>?) = lock.withLock {
                aborted = true
                buffer.removeAll()
                bytes = 0
                defer { consumer = nil; producer = nil }
                return (consumer, producer)
            }
            c?.resume(returning: nil)
            p?.resume()
        }

        /// False once the consumer is gone. Otherwise returns when there is room for one more event.
        func waitForSpace() async -> Bool {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let now: Bool = lock.withLock {
                    if aborted || hasSpace { return true }
                    producer = c
                    return false
                }
                if now { c.resume() }
            }
            return lock.withLock { !aborted }
        }

        func next() async -> PlaybackEvent? {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<PlaybackEvent?, Never>) in
                    enum Step { case value(PlaybackEvent, CheckedContinuation<Void, Never>?), end, wait }
                    let step: Step = lock.withLock {
                        if aborted { return .end }
                        if !buffer.isEmpty {
                            let e = buffer.removeFirst()
                            bytes -= e.bytes
                            let p = hasSpace ? producer : nil
                            if p != nil { producer = nil }
                            return .value(e.event, p)
                        }
                        if ended { return .end }
                        consumer = c
                        return .wait
                    }
                    switch step {
                    case .value(let e, let p): p?.resume(); c.resume(returning: e)
                    case .end: c.resume(returning: nil)
                    case .wait: break
                    }
                }
            } onCancel: {
                let c: CheckedContinuation<PlaybackEvent?, Never>? = lock.withLock { defer { consumer = nil }; return consumer }
                c?.resume(returning: nil)
            }
        }
    }

    // MARK: - one open() = up to 1 + maxRetries attempts

    private func run(channel: String, start: String, speed: String, pump: Pump, outbox: Outbox) async {
        guard let url = Self.url(base: baseURL, channel: channel, start: start, speed: speed) else {
            pump.push(.finished(.failed, closeCode: nil))
            return
        }
        var attempt = 0
        while !Task.isCancelled {
            attempt += 1
            pump.push(.attempt(attempt))
            let result = if let connection {
                await connectVerified(connection, url: url, pump: pump, outbox: outbox)
            } else {
                await connectOnce(url: url, pump: pump, outbox: outbox)
            }
            guard !Task.isCancelled else { return }
            if result.livenessFailed || result.impostor {
                pump.push(.finished(.failed, closeCode: nil))
                return
            }
            let disposition = CloseCodePolicy.disposition(closeCode: result.closeCode, receivedSegment: result.receivedSegment)
            if disposition == .retry {
                if attempt > configuration.maxRetries {
                    pump.push(.finished(.cannotOpen, closeCode: nil))
                    return
                }
                do { try await Task.sleep(for: configuration.retryInterval) } catch { return }
                continue
            }
            pump.push(.finished(disposition, closeCode: result.closeCode))
            return
        }
    }

    private struct Outcome {
        var closeCode: Int?
        var receivedSegment: Bool
        var livenessFailed = false
        /// The listener answered the hello and failed it: a hard failure, never retried (AC-029).
        var impostor = false
    }

    /// State shared by the reader and the watchdog of one attempt.
    private final class AttemptState: @unchecked Sendable {
        private let lock = NSLock()
        private var _received = false
        private var _failed = false
        private var _closeCode: Int?
        var received: Bool { get { lock.withLock { _received } } set { lock.withLock { _received = newValue } } }
        var livenessFailed: Bool { get { lock.withLock { _failed } } set { lock.withLock { _failed = newValue } } }
        var closeCode: Int? { get { lock.withLock { _closeCode } } set { lock.withLock { _closeCode = newValue } } }
        let liveness = SocketLiveness()
    }

    private static func deliver(text: String, to pump: Pump, state: AttemptState) {
        guard let note = PlaybackNote.parse(text) else { return }
        switch note {
        case .playing, .segment: state.received = true
        default: break
        }
        pump.push(.note(note), bytes: text.utf8.count)
    }

    private static func deliver(data: Data, to pump: Pump, state: AttemptState) {
        guard let frame = PlaybackFrameParser.parse(data) else { return }
        state.received = true
        pump.push(.frame(frame), bytes: data.count)
    }

    /// A ping every `pingInterval`; returns true when one stays unanswered for `pongDeadline` of waiting, false
    /// when cancelled. A held feed sends no media, so the pong, not traffic, is the proof of life. `ping` must
    /// not block: a send stuck behind a full socket must not stop the watch.
    private static func watch(_ liveness: SocketLiveness, ping: @Sendable () -> Void) async -> Bool {
        let clock = ContinuousClock()
        var nextPing = clock.now + pingInterval
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return false }
            if liveness.isDead(after: pongDeadline) { return true }
            if clock.now >= nextPing {
                nextPing = clock.now + pingInterval
                liveness.pinged()
                ping()
            }
        }
        return false
    }

    // MARK: - one attempt over the verified connection

    private func connectVerified(_ connection: VerifiedConnection, url: URL, pump: Pump,
                                 outbox: Outbox) async -> Outcome {
        let state = AttemptState()
        let socket: LoopbackWebSocketSession
        do {
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return Outcome(closeCode: nil, receivedSegment: false)
            }
            socket = try await LoopbackWebSocketSession.open(
                connection: connection,
                path: parts.percentEncodedPath + "?" + (parts.percentEncodedQuery ?? ""),
                cookie: sessionCookie,
                maximumMessageSize: configuration.maximumMessageSize,
                timeout: Self.handshakeTimeout,
                liveness: state.liveness)
        } catch {
            // Only the hello can end the retries here: a wrong answer to it is never retried (AC-029). A rejected
            // upgrade (403 before accept, W-008), no answer at all, or a listener that is gone or not yet the
            // recorded backend (a restart; nothing was sent) is tried again.
            return Outcome(closeCode: nil, receivedSegment: false,
                           impostor: (error as? VerifiedConnectionError)?.isFinal ?? false)
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    // Only read while the consumer keeps up (AC-431).
                    guard await pump.waitForSpace() else { return }
                    let message: MSEWireMessage
                    do {
                        message = try await socket.receive()
                    } catch VerifiedConnectionError.invalidRequest {
                        state.closeCode = 1009   // over maximumMessageSize: failed, not a finished feed
                        return
                    } catch {
                        return
                    }
                    switch message {
                    case .text(let text): Self.deliver(text: text, to: pump, state: state)
                    case .binary(let data): Self.deliver(data: data, to: pump, state: state)
                    case .closed(let code, _):
                        state.closeCode = code.map(Int.init)
                        return
                    }
                }
            }
            group.addTask {
                // A failed send is left to the reader, which sees why the socket ended.
                while let text = await outbox.next() { try? await socket.sendText(text) }
            }
            group.addTask {
                if await Self.watch(state.liveness, ping: { Task { try? await socket.ping() } }) {
                    state.livenessFailed = true
                    await socket.abort()
                }
            }
            await group.next()
            group.cancelAll()
            await group.waitForAll()
        }
        await socket.close()
        return Outcome(closeCode: state.closeCode, receivedSegment: state.received,
                       livenessFailed: state.livenessFailed)
    }

    // MARK: - one attempt over URLSession

    private func connectOnce(url: URL, pump: Pump, outbox: Outbox) async -> Outcome {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false   // the cookie below is sent as given, nothing else is added
        config.urlCache = nil
        let watcher = CloseWatcher()
        let session = URLSession(configuration: config, delegate: watcher, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)   // no Origin: the server refuses a mismatched one
        if let cookie = sessionCookie, !cookie.isEmpty { request.setValue("se_session=\(cookie)", forHTTPHeaderField: "Cookie") }
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = configuration.maximumMessageSize
        socket.resume()
        let state = AttemptState()
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    while !Task.isCancelled {
                        // Only read while the consumer keeps up (AC-431).
                        guard await pump.waitForSpace() else { break }
                        let message: URLSessionWebSocketTask.Message
                        state.liveness.willRead()
                        do { message = try await socket.receive() } catch { break }
                        state.liveness.didRead()
                        switch message {
                        case .string(let text): Self.deliver(text: text, to: pump, state: state)
                        case .data(let data): Self.deliver(data: data, to: pump, state: state)
                        @unknown default: continue
                        }
                    }
                }
                group.addTask {
                    // Handshake: the upgrade must complete in handshakeTimeout (a listener that accepts and never answers).
                    guard await watcher.waitOpened(timeout: Self.handshakeTimeout) else {
                        if !Task.isCancelled && !watcher.isOver { socket.cancel(with: .goingAway, reason: nil) }
                        return
                    }
                    let sender = Task {
                        while let text = await outbox.next() { try? await socket.send(.string(text)) }
                    }
                    defer { sender.cancel() }
                    let dead = await Self.watch(state.liveness, ping: {
                        socket.sendPing { error in if error == nil { state.liveness.ponged() } }
                    })
                    if dead {
                        state.livenessFailed = true
                        socket.cancel(with: .goingAway, reason: nil)
                    }
                }
                await group.next()
                group.cancelAll()
                await group.waitForAll()
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
        // The close code arrives through the delegate (didCloseWith), or the task completes without one (a refused
        // handshake). Wait for whichever comes first, bounded so a lost callback cannot hang the stream.
        await watcher.finished(timeout: .seconds(5))
        var code = watcher.closeCode
        if code == nil, socket.closeCode != .invalid { code = socket.closeCode.rawValue }
        return Outcome(closeCode: code, receivedSegment: state.received, livenessFailed: state.livenessFailed)
    }

    // MARK: - close code

    /// Records the close code of one socket and signals when it opened and when it is over (closed, or failed to
    /// open). Refuses every redirect: the cookie must never travel to another origin (AC-432).
    private final class CloseWatcher: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var code: Int?
        private var opened = false
        private var done = false
        private var openWaiters: [CheckedContinuation<Bool, Never>] = []
        private var doneWaiters: [CheckedContinuation<Void, Never>] = []

        var closeCode: Int? { lock.withLock { code } }
        var isOver: Bool { lock.withLock { done } }

        private func finish(code newCode: Int?) {
            let (o, d): ([CheckedContinuation<Bool, Never>], [CheckedContinuation<Void, Never>]) = lock.withLock {
                if let newCode { code = newCode }
                done = true
                defer { openWaiters = []; doneWaiters = [] }
                return (openWaiters, doneWaiters)
            }
            o.forEach { $0.resume(returning: false) }
            d.forEach { $0.resume() }
        }

        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
            let o: [CheckedContinuation<Bool, Never>] = lock.withLock {
                opened = true
                defer { openWaiters = [] }
                return openWaiters
            }
            o.forEach { $0.resume(returning: true) }
        }

        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            finish(code: closeCode == .invalid ? nil : closeCode.rawValue)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish(code: nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)   // not followed: the 3xx answer ends the attempt
        }

        /// True once the upgrade completed; false when it did not within `timeout` or the socket ended first.
        func waitOpened(timeout: Duration) async -> Bool {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask { [self] in
                    await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                        let state: Bool? = lock.withLock {
                            if opened { return true }
                            if done { return false }
                            openWaiters.append(c)
                            return nil
                        }
                        if let state { c.resume(returning: state) }
                    }
                }
                group.addTask { [self] in
                    try? await Task.sleep(for: timeout)
                    let o: [CheckedContinuation<Bool, Never>] = lock.withLock { defer { openWaiters = [] }; return openWaiters }
                    o.forEach { $0.resume(returning: false) }
                    return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
        }

        /// Returns once the socket is over or `timeout` passed, whichever is first.
        func finished(timeout: Duration) async {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [self] in
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        let already: Bool = lock.withLock {
                            if done { return true }
                            doneWaiters.append(c)
                            return false
                        }
                        if already { c.resume() }
                    }
                }
                group.addTask { [self] in
                    try? await Task.sleep(for: timeout)
                    let d: [CheckedContinuation<Void, Never>] = lock.withLock { defer { doneWaiters = [] }; return doneWaiters }
                    d.forEach { $0.resume() }
                }
                await group.next()
                group.cancelAll()
            }
        }
    }

    // MARK: - URL

    /// `ws(s)://host:port/api/playback/ws?channel=&start=&speed=`. Query values are percent-encoded strictly:
    /// URLComponents leaves "+" alone and the server would read it as a space.
    static func url(base: URL, channel: String, start: String, speed: String) -> URL? {
        guard var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        switch c.scheme?.lowercased() {
        case "http", "ws": c.scheme = "ws"
        case "https", "wss": c.scheme = "wss"
        default: return nil
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        c.path = "/api/playback/ws"
        c.percentEncodedQuery = "channel=\(enc(channel))&start=\(enc(start))&speed=\(enc(speed))"
        return c.url
    }
}
