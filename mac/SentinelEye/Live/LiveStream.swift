import Foundation
import Observation
import SentinelCore

/// One live tile's stream: ``MSEClient`` feeding ``FMP4Demuxer``. Observable state is on the main actor;
/// demuxing and the two sample callbacks run off it, so 16 tiles do not decode through the UI thread.
@MainActor
@Observable
public final class LiveStream {
    public enum State: Equatable, Sendable {
        case idle
        case connecting
        case connected(codecHeader: String?)
        case stalled
        case reconnecting(attempt: Int, delay: Duration)
        /// Terminal: the session is no longer valid (4401 or HTTP 401).
        case authRequired
        /// Terminal: the role may not watch this stream (4403).
        case forbidden
        /// Terminal: nothing retries until `start()` is called again.
        case failed(String)
        case stopped
    }

    public private(set) var state: State = .idle
    public private(set) var currentConfig: FMP4Config?
    /// The last `error` text go2rtc sent, or why the stream is terminal, for AC-305's bucket; cleared by the next
    /// init segment.
    public private(set) var lastError: String?

    private let client: MSEClient
    private let onConfig: @Sendable (FMP4Config) -> Void
    private let onSample: @Sendable (FMP4Sample) -> Void
    /// Kept after `stop()`, so the next run can wait for it to end.
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Bumped by `stop()`, so updates still in flight from an older run are ignored.
    private var run = 0

    /// `onConfig` and `onSample` are called in stream order, one at a time, off the main actor, also across
    /// `stop()` and `start()`. A new config precedes the samples it describes, and the first sample after it
    /// is a keyframe. The socket is read only as fast as they return. A call already in progress may finish
    /// just after `stop()`; none starts after it.
    public init(
        connection: VerifiedConnection,
        config: MSEClientConfig,
        opener: @escaping MSEWebSocketOpener = MSEClient.defaultOpener,
        onConfig: @escaping @Sendable (FMP4Config) -> Void,
        onSample: @escaping @Sendable (FMP4Sample) -> Void
    ) {
        let live = MSEClientConfig(
            streamName: config.streamName,
            cookie: config.cookie,
            stallTimeout: config.stallTimeout,
            startupTimeout: config.startupTimeout,
            maximumMessageSize: config.maximumMessageSize,
            reconnectOnNormalClose: true
        )
        self.client = MSEClient(connection: connection, config: live, opener: opener)
        self.onConfig = onConfig
        self.onSample = onSample
    }

    deinit {
        task?.cancel()
    }

    public func start() {
        let previous = task
        stop()
        currentConfig = nil
        lastError = nil
        state = .connecting

        let current = run
        let client = client
        let onConfig = onConfig
        let onSample = onSample
        task = Task.detached(priority: .userInitiated) { [weak self] in
            // The older run's callbacks must be over before this one delivers.
            await previous?.value
            var demuxer = FMP4Demuxer()
            // A demux error thrown here makes the client reconnect.
            await client.run { event in
                guard case let .fragment(data) = event else {
                    // Every new connection starts with its own init segment.
                    if case .reconnecting = event { demuxer = FMP4Demuxer() }
                    await self?.apply(event, run: current)
                    return
                }
                do {
                    for output in try demuxer.push(data) {
                        if Task.isCancelled { return }
                        switch output {
                        case let .config(config):
                            onConfig(config)
                            await self?.apply(config, run: current)
                        case let .sample(sample):
                            onSample(sample)
                        }
                    }
                } catch let FMP4DemuxError.unsupportedCodec(reason) {
                    // Reconnecting would bring the same codec again.
                    // "codecs not matched" is what `ErrorBucket` reads as a format problem.
                    await self?.fail("Unsupported video format (codecs not matched): \(reason)", run: current)
                }
            }
        }
    }

    /// Cancels the socket. Call when the tile disappears.
    public func stop() {
        run += 1
        task?.cancel()
        state = .stopped
    }

    private func apply(_ config: FMP4Config, run: Int) {
        guard run == self.run else { return }
        currentConfig = config
        lastError = nil
    }

    private func fail(_ message: String, run: Int) {
        guard run == self.run else { return }
        stop()
        state = .failed(message)
        lastError = message
    }

    private func apply(_ event: MSEClientEvent, run: Int) {
        guard run == self.run else { return }
        switch event {
        case let .connected(codecHeader):
            state = .connected(codecHeader: codecHeader)
        case let .serverError(message):
            lastError = message
        case .stalled:
            state = .stalled
        case let .closed(_, action):
            if action == .authRequired {
                state = .authRequired
                lastError = "The app session has ended"
            }
            if action == .forbidden {
                state = .forbidden
                lastError = "This account may not watch this camera"
            }
        case let .reconnecting(attempt, delay):
            state = .reconnecting(attempt: attempt, delay: delay)
        case let .failed(message):
            state = .failed(message)
            lastError = message
        case .fragment:
            break
        }
    }
}
