// A transport whose every read must bring something within a limit. A streamed download has no size or total time
// limit, so this is what ends one whose server has gone quiet.

import Foundation

final class IdleLimitedTransport: LoopbackTransport {
    private let base: any LoopbackTransport
    private let timeout: Duration

    init(_ base: any LoopbackTransport, timeout: Duration) {
        self.base = base
        self.timeout = timeout
    }

    var options: LoopbackTransportOptions { base.options }
    var state: LoopbackTransportState { base.state }
    var remoteEndpoint: HelloProof.Endpoint? { base.remoteEndpoint }
    var localEndpoint: HelloProof.Endpoint? { base.localEndpoint }
    func start() async throws { try await base.start() }
    func send(_ data: Data) async throws { try await base.send(data) }
    func close() async { await base.close() }

    func receive(maximumLength: Int) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { [base] in try await base.receive(maximumLength: maximumLength) }
            group.addTask { [timeout] in
                try await Task.sleep(for: timeout)
                throw VerifiedConnectionError.timeout
            }
            defer { group.cancelAll() }
            guard let data = try await group.next() else { throw VerifiedConnectionError.connectionClosed }
            return data
        }
    }
}
