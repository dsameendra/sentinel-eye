import Foundation
import Observation
import SentinelCore

/// App-target live stream coordinator wrapping ``MSEClient`` and ``FMP4Demuxer``
/// to emit decoded-ready ``FMP4Config`` and ``FMP4Sample`` events for the renderer.
@MainActor
@Observable
public final class LiveStream {
    public enum State: Equatable, Sendable {
        case idle
        case connecting
        case connected(codecHeader: String?)
        case stalled
        case reconnecting(attempt: Int, delay: Duration)
        case authRequired
        case forbidden
        case failed(String)
        case stopped
    }

    public private(set) var state: State = .idle
    public private(set) var currentConfig: FMP4Config?

    public var onConfig: ((FMP4Config) -> Void)?
    public var onSample: ((FMP4Sample) -> Void)?

    private let client: MSEClient
    private var demuxer = FMP4Demuxer()
    private var task: Task<Void, Never>?

    public init(
        connection: VerifiedConnection,
        config: MSEClientConfig,
        opener: @escaping MSEWebSocketOpener = MSEClient.defaultOpener
    ) {
        self.client = MSEClient(connection: connection, config: config, opener: opener)
    }

    public init(client: MSEClient) {
        self.client = client
    }

    public func start() {
        stop()
        demuxer.reset()
        currentConfig = nil
        state = .connecting

        let stream = client.events()
        task = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                self.handle(event)
            }
            if let self, !Task.isCancelled, self.state == .connecting || self.state == .stalled {
                self.state = .stopped
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
        client.cancel()
        demuxer.reset()
        state = .stopped
    }

    private func handle(_ event: MSEClientEvent) {
        switch event {
        case let .connected(codecHeader):
            state = .connected(codecHeader: codecHeader)
        case let .fragment(data):
            do {
                let demuxEvents = try demuxer.push(data)
                for demuxEvent in demuxEvents {
                    switch demuxEvent {
                    case let .config(config):
                        currentConfig = config
                        onConfig?(config)
                    case let .sample(sample):
                        onSample?(sample)
                    }
                }
            } catch {
                demuxer.reset()
                state = .failed("Failed to demux live stream: \(error)")
                client.cancel()
            }
        case let .serverError(message):
            state = .failed(message)
        case .stalled:
            state = .stalled
        case let .closed(_, action):
            switch action {
            case .authRequired:
                state = .authRequired
            case .forbidden:
                state = .forbidden
            case .protocolError:
                state = .failed("Video stream protocol error")
            case .stopped:
                state = .stopped
            case .reconnect:
                break
            }
        case let .reconnecting(attempt, delay):
            demuxer.reset()
            state = .reconnecting(attempt: attempt, delay: delay)
        case let .failed(message):
            state = .failed(message)
        }
    }
}
