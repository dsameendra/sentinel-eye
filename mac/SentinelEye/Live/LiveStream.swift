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
        /// Close 4401 / 4403. The stream keeps retrying; these hold until a connection succeeds.
        case authRequired
        case forbidden
        /// Terminal: nothing retries until `start()` is called again.
        case failed(String)
        case stopped
    }

    public private(set) var state: State = .idle
    public private(set) var currentConfig: FMP4Config?
    /// The last `error` text go2rtc sent, for AC-305's bucket; cleared by the next init segment.
    public private(set) var lastError: String?

    private let client: MSEClient
    private let onConfig: @Sendable (FMP4Config) -> Void
    private let onSample: @Sendable (FMP4Sample) -> Void
    private var task: Task<Void, Never>?
    /// Bumped by `stop()`, so updates still in flight from an older run are ignored.
    private var run = 0

    /// `onConfig` and `onSample` are called in stream order, one at a time, off the main actor. A new config
    /// precedes the samples it describes, and the first sample after it is a keyframe. A call already in
    /// progress may finish just after `stop()`.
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
        client.cancel()
    }

    public func start() {
        stop()
        currentConfig = nil
        lastError = nil
        state = .connecting

        let events = client.events()
        let current = run
        let onConfig = onConfig
        let onSample = onSample
        task = Task.detached(priority: .userInitiated) { [weak self] in
            var demuxer = FMP4Demuxer()
            for await event in events {
                if Task.isCancelled { return }
                guard case let .fragment(data) = event else {
                    // Every new connection starts with its own init segment.
                    if case .reconnecting = event { demuxer = FMP4Demuxer() }
                    await self?.apply(event, run: current)
                    continue
                }
                do {
                    for output in try demuxer.push(data) {
                        switch output {
                        case let .config(config):
                            onConfig(config)
                            await self?.apply(config, run: current)
                        case let .sample(sample):
                            onSample(sample)
                        }
                    }
                } catch {
                    await self?.fail("Failed to demux live stream: \(error)", run: current)
                    return
                }
            }
        }
    }

    /// Cancels the socket. Call when the tile disappears.
    public func stop() {
        run += 1
        task?.cancel()
        task = nil
        client.cancel()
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
            if action == .authRequired { state = .authRequired }
            if action == .forbidden { state = .forbidden }
        case let .reconnecting(attempt, delay):
            if state != .authRequired && state != .forbidden {
                state = .reconnecting(attempt: attempt, delay: delay)
            }
        case let .failed(message):
            state = .failed(message)
        case .fragment:
            break
        }
    }
}
