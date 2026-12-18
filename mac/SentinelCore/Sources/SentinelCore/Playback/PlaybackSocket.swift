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

/// One playback session on `/api/playback/ws` (PLAYBACK-WS-PROTOCOL.md). Transport: a plain URLSession WebSocket
/// (U-92 replaces it with the hardened one). Cancelling the stream (dropping the iteration) closes the socket, which
/// releases the recorder session.
public struct PlaybackSocket: Sendable {
    public let baseURL: URL
    public let sessionCookie: String?
    public let configuration: PlaybackSocketConfiguration

    public init(baseURL: URL, sessionCookie: String?, configuration: PlaybackSocketConfiguration = .default) {
        self.baseURL = baseURL
        self.sessionCookie = sessionCookie
        self.configuration = configuration
    }

    public func open(channel: String, start: String, speed: String) -> AsyncStream<PlaybackEvent> {
        AsyncStream { continuation in
            let task = Task {
                await run(channel: channel, start: start, speed: speed, continuation: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - one open() = up to 1 + maxRetries attempts

    private func run(channel: String, start: String, speed: String,
                     continuation: AsyncStream<PlaybackEvent>.Continuation) async {
        guard let url = Self.url(base: baseURL, channel: channel, start: start, speed: speed) else {
            continuation.yield(.finished(.failed, closeCode: nil))
            return
        }
        var attempt = 0
        while !Task.isCancelled {
            attempt += 1
            continuation.yield(.attempt(attempt))
            let result = await connectOnce(url: url, continuation: continuation)
            guard !Task.isCancelled else { return }
            let disposition = CloseCodePolicy.disposition(closeCode: result.closeCode, receivedSegment: result.receivedSegment)
            if disposition == .retry {
                if attempt > configuration.maxRetries {
                    continuation.yield(.finished(.cannotOpen, closeCode: nil))
                    return
                }
                do { try await Task.sleep(for: configuration.retryInterval) } catch { return }
                continue
            }
            continuation.yield(.finished(disposition, closeCode: result.closeCode))
            return
        }
    }

    private struct Outcome {
        var closeCode: Int?
        var receivedSegment: Bool
    }

    private func connectOnce(url: URL, continuation: AsyncStream<PlaybackEvent>.Continuation) async -> Outcome {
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
        var received = false
        await withTaskCancellationHandler {
            while !Task.isCancelled {
                let message: URLSessionWebSocketTask.Message
                do { message = try await socket.receive() } catch { break }
                switch message {
                case .string(let text):
                    guard let note = PlaybackNote.parse(text) else { continue }
                    switch note {
                    case .playing, .segment: received = true
                    default: break
                    }
                    continuation.yield(.note(note))
                case .data(let data):
                    guard let frame = PlaybackFrameParser.parse(data) else { continue }
                    received = true
                    continuation.yield(.frame(frame))
                @unknown default:
                    continue
                }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
        // The close code arrives through the delegate (didCloseWith), or the task completes without one (a refused
        // handshake). Wait for whichever comes first, bounded so a lost callback cannot hang the stream.
        await watcher.finished(timeout: .seconds(5))
        var code = watcher.closeCode
        if code == nil, socket.closeCode != .invalid { code = socket.closeCode.rawValue }
        return Outcome(closeCode: code, receivedSegment: received)
    }

    // MARK: - close code

    /// Records the close code of one socket and signals when the socket is over (closed, or failed to open).
    private final class CloseWatcher: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var code: Int?
        private var done = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        var closeCode: Int? { lock.withLock { code } }

        private func finish(code newCode: Int?) {
            let ws: [CheckedContinuation<Void, Never>] = lock.withLock {
                if let newCode { code = newCode }
                done = true
                defer { waiters = [] }
                return waiters
            }
            ws.forEach { $0.resume() }
        }

        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            finish(code: closeCode == .invalid ? nil : closeCode.rawValue)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish(code: nil)
        }

        /// Returns once the socket is over or `timeout` passed, whichever is first.
        func finished(timeout: Duration) async {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [self] in
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        let already: Bool = lock.withLock {
                            if done { return true }
                            waiters.append(c)
                            return false
                        }
                        if already { c.resume() }
                    }
                }
                group.addTask { [self] in
                    try? await Task.sleep(for: timeout)
                    finish(code: nil)   // timed out: release the waiter above so the group can end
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
