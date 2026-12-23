// A cancelled request is not a backend that failed its hello: screens cancel their loads all the time, and
// reading that as `.unanswered` would make the supervisor restart a healthy engine.

import Foundation
import Testing
@testable import SentinelCore

/// Never answers the hello. When the waiting task is cancelled it fails the way `failure` says, because the real
/// transport cancels the socket before the continuation and either can win.
private final class SilentTransport: LoopbackTransport, @unchecked Sendable {
    enum Failure: Sendable { case cancellation, connectionClosed }

    let options: LoopbackTransportOptions
    private let failure: Failure
    private let lock = NSLock()
    private var _state: LoopbackTransportState = .setup
    private var _receiving = false

    init(options: LoopbackTransportOptions, failure: Failure) {
        self.options = options
        self.failure = failure
    }

    var state: LoopbackTransportState { lock.withLock { _state } }
    var remoteEndpoint: HelloProof.Endpoint? { .init(host: "127.0.0.1", port: "8007") }
    var localEndpoint: HelloProof.Endpoint? { .init(host: "127.0.0.1", port: "54321") }
    var receiving: Bool { lock.withLock { _receiving } }

    func start() async throws { lock.withLock { _state = .ready } }
    func send(_: Data) async throws {}
    func close() async { lock.withLock { _state = .cancelled } }

    func receive(maximumLength _: Int) async throws -> Data {
        lock.withLock { _receiving = true }
        do {
            try await Task.sleep(for: .seconds(60))
        } catch {
            switch failure {
            case .cancellation: throw error
            case .connectionClosed: throw VerifiedConnectionError.connectionClosed
            }
        }
        return Data()
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var _transports: [SilentTransport] = []
    func add(_ t: SilentTransport) { lock.withLock { _transports.append(t) } }
    var transports: [SilentTransport] { lock.withLock { _transports } }
}

private func connection(
    _ failure: SilentTransport.Failure, box: Box, helloTimeout: Duration = .seconds(30)
) -> VerifiedConnection {
    VerifiedConnection(
        port: 8007, secret: AppSecret.generate(), helloTimeout: helloTimeout,
        transportFactory: { _, _, options in
            let transport = SilentTransport(options: options, failure: failure)
            box.add(transport)
            return transport
        }
    )
}

private func waitUntilReceiving(_ box: Box) async {
    for _ in 0 ..< 1_000 {
        if box.transports.last?.receiving == true { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite("VerifiedConnection cancellation", .timeLimit(.minutes(1)))
struct VerifiedConnectionCancellationTests {
    @Test("cancelling during the hello is a CancellationError, however the transport reports it", arguments: [
        SilentTransport.Failure.cancellation, .connectionClosed,
    ])
    private func cancelled(failure: SilentTransport.Failure) async {
        let box = Box()
        let target = connection(failure, box: box)
        let task = Task { try await target.verifyForRequest() }
        await waitUntilReceiving(box)
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(box.transports.last?.state == .cancelled)
    }

    @Test("a request cancelled before it starts opens nothing")
    func cancelledBeforeStart() async {
        let box = Box()
        let target = connection(.cancellation, box: box)
        let http = LoopbackHTTP(connection: target)
        let task = Task {
            try? await Task.sleep(for: .seconds(30))
            _ = try await http.send(LoopbackHTTPRequest(path: "/api/status"))
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(box.transports.isEmpty)
    }

    @Test("silence without cancellation is still an unanswered hello")
    func timeoutStaysUnanswered() async {
        let target = connection(.cancellation, box: Box(), helloTimeout: .milliseconds(50))
        do {
            _ = try await target.verifyForRequest()
            Issue.record("a silent listener must not verify")
        } catch let error as VerifiedConnectionError {
            #expect(error.failedToProveItself)
        } catch {
            Issue.record("unexpected \(error)")
        }
    }
}
