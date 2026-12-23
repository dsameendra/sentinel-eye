import Darwin
import Foundation
import Network

/// Lifecycle state of a ``LoopbackTransport``.
public enum LoopbackTransportState: Equatable, Sendable {
    case setup
    case waiting
    case ready
    case failed(String)
    case cancelled
}

/// Connection options enforced on loopback transports.
public struct LoopbackTransportOptions: Equatable, Sendable {
    public let preferNoProxies: Bool
    public let useTLS: Bool

    public init(preferNoProxies: Bool = true, useTLS: Bool = false) {
        self.preferNoProxies = preferNoProxies
        self.useTLS = useTLS
    }
}

/// Minimal byte-stream loopback transport abstraction so `VerifiedConnection`
/// can run against `Network.NWConnection` in production and deterministic fakes in tests.
public protocol LoopbackTransport: AnyObject, Sendable {
    var options: LoopbackTransportOptions { get }
    var state: LoopbackTransportState { get }
    var remoteEndpoint: HelloProof.Endpoint? { get }
    var localEndpoint: HelloProof.Endpoint? { get }
    func start() async throws
    func send(_ data: Data) async throws
    func receive(maximumLength: Int) async throws -> Data
    func close() async
}

/// Factory closure producing a new ``LoopbackTransport`` for a host, port, and options.
public typealias LoopbackTransportFactory = @Sendable (
    _ host: String,
    _ port: UInt16,
    _ options: LoopbackTransportOptions
) -> any LoopbackTransport

/// Errors thrown by ``VerifiedConnection``, ``LoopbackHTTP``, and ``LoopbackWebSocket``.
public enum VerifiedConnectionError: Error, Equatable, Sendable, CustomStringConvertible {
    case unverified(port: UInt16, reason: String)
    /// The owner of the port couldn't be told, also not on a second look. Nothing was sent.
    case ownerUnknown(port: UInt16, cause: UnknownOwner)
    /// The hello got no answer (refused, dropped or silent). No credential was written, so a fresh hello may
    /// be tried; an answer that does not verify is `.unverified`.
    case unanswered(port: UInt16, reason: String)
    case connectionClosed
    case invalidRequest(String)
    case timeout

    public var description: String {
        switch self {
        case let .unverified(port, _), let .unanswered(port, _):
            return "This isn't the Sentinel Eye video engine on port \(port)"
        case let .ownerUnknown(port, _):
            return "Can't tell which app is using port \(port)"
        case .connectionClosed:
            return "The connection to the Sentinel Eye video engine was closed"
        case let .invalidRequest(detail):
            return "Invalid loopback request: \(detail)"
        case .timeout:
            return "Timed out waiting for the Sentinel Eye video engine"
        }
    }
}

extension VerifiedConnectionError {
    /// Starts the `reason` of an `.unverified` thrown by the listener ownership check.
    static let ownershipRefusal = "ownership check failed: "

    /// Whether trying again cannot help: a listener that answered wrongly, or a request that is itself invalid.
    var isFinal: Bool {
        switch self {
        // AC-028, AC-029: a listener the ownership check refused was sent nothing, and the next one on the port may
        // be our restarted backend, so a client may look again. It still counts against the backend below.
        case let .unverified(_, reason): return !reason.hasPrefix(Self.ownershipRefusal)
        case .invalidRequest: return true
        case .unanswered, .ownerUnknown, .connectionClosed, .timeout: return false
        }
    }

    /// Whether whoever listens on the port failed to prove it is our engine (SEC-a2). Silence counts as well as a
    /// wrong answer: the port belongs to our own backend by then, and one that can't say hello is of no use.
    /// An owner that merely can't be read does not count.
    public var failedToProveItself: Bool {
        switch self {
        case .unverified, .unanswered: return true
        case .ownerUnknown, .connectionClosed, .invalidRequest, .timeout: return false
        }
    }
}

/// Production ``LoopbackTransport`` backed by `Network.NWConnection` over plain TCP
/// with `preferNoProxies = true`.
public final class NWLoopbackTransport: LoopbackTransport, @unchecked Sendable {
    public let options: LoopbackTransportOptions
    private let host: String
    private let port: UInt16
    private let queue = DispatchQueue(label: "com.sentineleye.loopback-transport")
    private let lock = NSLock()
    private var _state: LoopbackTransportState = .setup
    private var connection: NWConnection?

    public init(host: String, port: UInt16, options: LoopbackTransportOptions = LoopbackTransportOptions()) {
        self.host = host
        self.port = port
        self.options = options
    }

    public var state: LoopbackTransportState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    public var remoteEndpoint: HelloProof.Endpoint? {
        guard let conn = currentConnection,
              let endpoint = conn.currentPath?.remoteEndpoint
        else {
            return nil
        }
        return Self.helloEndpoint(from: endpoint)
    }

    public var localEndpoint: HelloProof.Endpoint? {
        guard let conn = currentConnection,
              let endpoint = conn.currentPath?.localEndpoint
        else {
            return nil
        }
        return Self.helloEndpoint(from: endpoint)
    }

    private var currentConnection: NWConnection? {
        lock.lock()
        defer { lock.unlock() }
        return connection
    }

    private func setState(_ newState: LoopbackTransportState) {
        lock.lock()
        _state = newState
        lock.unlock()
    }

    public func start() async throws {
        guard !options.useTLS else {
            throw VerifiedConnectionError.invalidRequest("TLS is not supported on loopback transport")
        }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw VerifiedConnectionError.invalidRequest("invalid port \(port)")
        }

        let params = NWParameters.tcp
        params.preferNoProxies = options.preferNoProxies

        let nwHost = NWEndpoint.Host(host)
        let conn = NWConnection(host: nwHost, port: nwPort, using: params)

        lock.withLock {
            self.connection = conn
        }

        let gate = ContinuationGate<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                gate.setContinuation(cont)
                conn.stateUpdateHandler = { [weak self] st in
                    switch st {
                    case .setup:
                        self?.setState(.setup)
                    case .waiting, .preparing:
                        self?.setState(.waiting)
                    case .ready:
                        self?.setState(.ready)
                        gate.resume()
                    case let .failed(err):
                        self?.setState(.failed(err.localizedDescription))
                        gate.resume(throwing: err)
                    case .cancelled:
                        self?.setState(.cancelled)
                        gate.resume(throwing: VerifiedConnectionError.connectionClosed)
                    @unknown default:
                        break
                    }
                }
                conn.start(queue: queue)
            }
        } onCancel: { [weak self] in
            self?.setState(.cancelled)
            conn.cancel()
            gate.cancel()
        }
    }

    public func send(_ data: Data) async throws {
        guard let conn = currentConnection, state == .ready else {
            throw VerifiedConnectionError.connectionClosed
        }
        let gate = ContinuationGate<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                gate.setContinuation(cont)
                conn.send(content: data, completion: .contentProcessed { err in
                    if let err {
                        gate.resume(throwing: err)
                    } else {
                        gate.resume()
                    }
                })
            }
        } onCancel: { [weak self] in
            self?.setState(.cancelled)
            conn.cancel()
            gate.cancel()
        }
    }

    public func receive(maximumLength: Int) async throws -> Data {
        guard let conn = currentConnection, state == .ready else {
            throw VerifiedConnectionError.connectionClosed
        }
        let gate = ContinuationGate<Data>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                gate.setContinuation(cont)
                conn.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { content, _, isComplete, err in
                    if let err {
                        gate.resume(throwing: err)
                    } else if let content, !content.isEmpty {
                        gate.resume(returning: content)
                    } else if isComplete {
                        gate.resume(returning: Data())
                    } else {
                        gate.resume(returning: Data())
                    }
                }
            }
        } onCancel: { [weak self] in
            self?.setState(.cancelled)
            conn.cancel()
            gate.cancel()
        }
    }

    public func close() async {
        let conn: NWConnection? = lock.withLock {
            let old = connection
            connection = nil
            _state = .cancelled
            return old
        }
        conn?.cancel()
    }

    /// Extracts canonical IP host and port from raw `IPv4Address`/`IPv6Address` bytes.
    /// Never uses `.debugDescription` or string forms that could include zone IDs.
    private static func helloEndpoint(from endpoint: NWEndpoint) -> HelloProof.Endpoint? {
        guard case let .hostPort(host, port) = endpoint else {
            return nil
        }
        let portString = String(port.rawValue)
        switch host {
        case let .ipv4(v4):
            let bytes = [UInt8](v4.rawValue)
            guard bytes.count == 4 else { return nil }
            var addr = in_addr()
            memcpy(&addr, bytes, 4)
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard let ptr = inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) else {
                return nil
            }
            return HelloProof.Endpoint(host: String(cString: ptr), port: portString)
        case let .ipv6(v6):
            let bytes = [UInt8](v6.rawValue)
            guard bytes.count == 16 else { return nil }
            var addr = in6_addr()
            memcpy(&addr, bytes, 16)
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard let ptr = inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) else {
                return nil
            }
            return HelloProof.Endpoint(host: String(cString: ptr), port: portString)
        case .name:
            return nil
        @unknown default:
            return nil
        }
    }
}

private final class ContinuationGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var finished = false
    private var pendingCancel = false

    func setContinuation(_ cont: CheckedContinuation<T, Error>) {
        let shouldCancelImmediately: Bool = lock.withLock {
            if finished || pendingCancel {
                finished = true
                return true
            }
            continuation = cont
            return false
        }
        if shouldCancelImmediately {
            cont.resume(throwing: CancellationError())
        }
    }

    func resume(returning value: T) {
        let cont: CheckedContinuation<T, Error>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        let cont: CheckedContinuation<T, Error>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(throwing: error)
    }

    func cancel() {
        let cont: CheckedContinuation<T, Error>? = lock.withLock {
            pendingCancel = true
            guard !finished else { return nil }
            finished = true
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(throwing: CancellationError())
    }
}

extension ContinuationGate where T == Void {
    func resume() {
        resume(returning: ())
    }
}

/// Manages a channel-bound, mutually verified loopback TCP connection to the
/// Sentinel Eye backend before any credentialed HTTP or WebSocket traffic is written.
public final class VerifiedConnection: Sendable {
    public let port: UInt16
    public let secret: AppSecret
    public let host: String
    public let helloTimeout: Duration
    public let expectedOwner: ProcessIdentity?
    public let ownership: ListenerOwnership?
    /// Set by the restart-aware init; `expectedOwner` is then unused.
    private let currentOwner: (@Sendable () -> ProcessIdentity?)?
    private let ownershipRecheckDelay: Duration
    private static let ownershipLooks = 3
    private let transportFactory: LoopbackTransportFactory
    private let state = State()

    private actor State {
        var activeTransport: (any LoopbackTransport)?
        var verifiedPurpose: HelloProof.Purpose?
        private var busy = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func acquire() async {
            if !busy {
                busy = true
                return
            }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                waiters.append(cont)
            }
        }

        func release() {
            if waiters.isEmpty {
                busy = false
            } else {
                let next = waiters.removeFirst()
                next.resume()
            }
        }

        func getReusable(purpose: HelloProof.Purpose) -> (any LoopbackTransport)? {
            guard purpose == .http,
                  let t = activeTransport,
                  verifiedPurpose == .http,
                  t.state == .ready
            else {
                return nil
            }
            return t
        }

        func takeActive() -> (any LoopbackTransport)? {
            let old = activeTransport
            activeTransport = nil
            verifiedPurpose = nil
            return old
        }

        func setActive(_ transport: any LoopbackTransport, purpose: HelloProof.Purpose) -> (any LoopbackTransport)? {
            let displaced = (activeTransport === transport) ? nil : activeTransport
            activeTransport = transport
            verifiedPurpose = purpose
            return displaced
        }

        func clearIfMatching(_ transport: any LoopbackTransport) {
            if activeTransport === transport {
                activeTransport = nil
                verifiedPurpose = nil
            }
        }
    }

    public init(
        host: String = "127.0.0.1",
        port: UInt16,
        secret: AppSecret,
        helloTimeout: Duration = .seconds(1),
        expectedOwner: ProcessIdentity? = nil,
        ownership: ListenerOwnership? = nil,
        ownershipRecheckDelay: Duration = .milliseconds(300),
        transportFactory: @escaping LoopbackTransportFactory = VerifiedConnection.defaultTransportFactory
    ) {
        self.host = host
        self.port = port
        self.secret = secret
        self.helloTimeout = helloTimeout
        self.expectedOwner = expectedOwner
        self.ownership = ownership
        self.ownershipRecheckDelay = ownershipRecheckDelay
        self.currentOwner = nil
        self.transportFactory = transportFactory
    }

    /// For a backend that can restart: `currentOwner` (the process the supervisor last spawned) is read before
    /// every check, so a new pid is accepted once it is recorded. nil refuses the connection.
    public init(
        host: String = "127.0.0.1",
        port: UInt16,
        secret: AppSecret,
        helloTimeout: Duration = .seconds(1),
        ownership: ListenerOwnership,
        currentOwner: @escaping @Sendable () -> ProcessIdentity?,
        ownershipRecheckDelay: Duration = .milliseconds(300),
        transportFactory: @escaping LoopbackTransportFactory = VerifiedConnection.defaultTransportFactory
    ) {
        self.host = host
        self.port = port
        self.secret = secret
        self.helloTimeout = helloTimeout
        self.expectedOwner = nil
        self.ownership = ownership
        self.currentOwner = currentOwner
        self.ownershipRecheckDelay = ownershipRecheckDelay
        self.transportFactory = transportFactory
    }

    public static func defaultTransportFactory(
        host: String,
        port: UInt16,
        options: LoopbackTransportOptions
    ) -> any LoopbackTransport {
        NWLoopbackTransport(host: host, port: port, options: options)
    }

    /// Returns true only for canonical loopback IP literals (`127.0.0.1`, `::1`, or `[::1]`).
    static func isLoopbackHost(_ raw: String) -> Bool {
        guard !raw.isEmpty else { return false }
        for b in raw.utf8 where b <= 0x20 || b == 0x7F {
            return false
        }
        let unbracketed: String
        if raw.hasPrefix("[") && raw.hasSuffix("]") {
            unbracketed = String(raw.dropFirst().dropLast())
            guard unbracketed == "::1" else { return false }
        } else {
            unbracketed = raw
        }
        if unbracketed == "127.0.0.1" || unbracketed == "::1" {
            return true
        }
        return false
    }

    static func hostHeaderValue(host: String, port: UInt16) -> String {
        let bare: String
        if host.hasPrefix("[") && host.hasSuffix("]") {
            bare = String(host.dropFirst().dropLast())
        } else {
            bare = host
        }
        if bare.contains(":") {
            return "[\(bare)]:\(port)"
        }
        return "\(bare):\(port)"
    }

    /// Acquires the exclusive HTTP serialization lease, verifies/reuses the HTTP transport,
    /// runs `body`, and releases the lease on both normal and error paths.
    func withHTTPLease<T: Sendable>(
        _ body: (any LoopbackTransport) async throws -> T
    ) async throws -> T {
        await state.acquire()
        do {
            try Task.checkCancellation()
            let transport = try await verifyForRequestLocked(purpose: .http)
            let result = try await body(transport)
            await state.release()
            return result
        } catch {
            await state.release()
            throw error
        }
    }

    /// Opens and verifies an independent WebSocket transport without displacing or
    /// closing any active HTTP keep-alive transport.
    func verifyIndependentWebSocketTransport() async throws -> any LoopbackTransport {
        try await verifyHostAndOwnership()
        return try await openAndVerifyFreshTransport(purpose: .ws)
    }

    /// A verified HTTP transport outside the keep-alive one, for a long transfer. The caller closes it.
    ///
    /// These are opened many at a time, and a busy engine can miss the short hello limit. Nothing was written when a
    /// hello goes unanswered, so it is asked again; a wrong answer is not.
    func verifyIndependentHTTPTransport() async throws -> any LoopbackTransport {
        for attempt in 1 ..< Self.extraHelloAttempts {
            try await verifyHostAndOwnership()
            do {
                return try await openAndVerifyFreshTransport(purpose: .http)
            } catch VerifiedConnectionError.unanswered {
                try await Task.sleep(for: .milliseconds(200 * attempt))
            }
        }
        try await verifyHostAndOwnership()
        return try await openAndVerifyFreshTransport(purpose: .http)
    }

    /// Returns a verified, `.ready` loopback transport for the requested purpose.
    ///
    /// - Always runs loopback-host check and `ownership.verify(port:expected:)` when configured.
    /// - Reuses an already-verified `.ready` connection for HTTP keep-alive.
    /// - Always opens a fresh connection and performs a fresh `p=ws` hello for WebSocket upgrades.
    /// - Closes the transport on any hello failure without writing any credential bytes, and throws
    ///   `.unverified` for a wrong answer or `.unanswered` for none.
    public func verifyForRequest(purpose: HelloProof.Purpose = .http) async throws -> any LoopbackTransport {
        await state.acquire()
        do {
            let transport = try await verifyForRequestLocked(purpose: purpose)
            await state.release()
            return transport
        } catch {
            await state.release()
            throw error
        }
    }

    private static let extraHelloAttempts = 3

    /// One slow `lsof` on a loaded Mac is not an attack, so an unknown owner gets another look before it is refused.
    /// Every refusal happens before anything is sent.
    private func verifyHostAndOwnership() async throws {
        guard Self.isLoopbackHost(host) else {
            throw VerifiedConnectionError.unverified(port: port, reason: "non-loopback host")
        }
        guard let ownership, currentOwner != nil || expectedOwner != nil else { return }
        for look in 1 ... Self.ownershipLooks {
            do {
                // read on every look: a restarted backend is accepted once the supervisor has recorded it
                guard let owner = currentOwner.map({ $0() }) ?? expectedOwner else {
                    // no recorded backend process: refuse, never skip the check
                    throw ListenerOwnershipError.unknown(port: port, cause: .noListener)
                }
                try ownership.verify(port: port, expected: owner)
                return
            } catch let ListenerOwnershipError.unknown(_, cause) {
                guard look < Self.ownershipLooks else {
                    throw VerifiedConnectionError.ownerUnknown(port: port, cause: cause)
                }
                try await Task.sleep(for: ownershipRecheckDelay)
            } catch {
                throw VerifiedConnectionError.unverified(port: port, reason: "\(VerifiedConnectionError.ownershipRefusal)\(error)")
            }
        }
    }

    private func openAndVerifyFreshTransport(purpose: HelloProof.Purpose) async throws -> any LoopbackTransport {
        let options = LoopbackTransportOptions(preferNoProxies: true, useTLS: false)
        let transport = transportFactory(host, port, options)

        guard transport.options.preferNoProxies && !transport.options.useTLS else {
            await transport.close()
            throw VerifiedConnectionError.unverified(port: port, reason: "invalid transport options")
        }

        do {
            try await withHelloTimeout {
                try await self.performHello(on: transport, purpose: purpose)
            }
        } catch let err as VerifiedConnectionError {
            await transport.close()
            try Self.rethrowCancellation(err)
            switch err {
            case .unverified, .unanswered, .ownerUnknown:
                throw err
            case .invalidRequest:
                throw VerifiedConnectionError.unverified(port: port, reason: err.description)
            case .connectionClosed, .timeout:
                throw VerifiedConnectionError.unanswered(port: port, reason: err.description)
            }
        } catch {
            await transport.close()
            try Self.rethrowCancellation(error)
            throw VerifiedConnectionError.unanswered(port: port, reason: String(describing: error))
        }

        return transport
    }

    /// A caller that gave up is not a listener that failed its hello. The cancelled socket can surface as almost any
    /// error, so the task is asked too. A wrong answer stays a wrong answer.
    private static func rethrowCancellation(_ error: any Error) throws {
        if error is CancellationError { throw CancellationError() }
        if case .unverified? = error as? VerifiedConnectionError { return }
        try Task.checkCancellation()
    }

    private func verifyForRequestLocked(purpose: HelloProof.Purpose) async throws -> any LoopbackTransport {
        try await verifyHostAndOwnership()

        if let reusable = await state.getReusable(purpose: purpose) {
            return reusable
        }

        if let old = await state.takeActive() {
            await old.close()
        }

        let transport = try await openAndVerifyFreshTransport(purpose: purpose)

        if let displaced = await state.setActive(transport, purpose: purpose) {
            await displaced.close()
        }
        return transport
    }

    /// Closes the currently held transport (if any) so the next request opens a new
    /// connection and performs a fresh hello handshake.
    public func close() async {
        if let old = await state.takeActive() {
            await old.close()
        }
    }

    /// Invalidates a transport after a read/write failure so the next request re-verifies.
    func invalidate(_ transport: any LoopbackTransport) async {
        await state.clearIfMatching(transport)
        await transport.close()
    }

    private func withHelloTimeout(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        let timeout = helloTimeout
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw VerifiedConnectionError.unanswered(port: self.port, reason: "timed out")
            }
            guard try await group.next() != nil else {
                group.cancelAll()
                throw VerifiedConnectionError.unverified(port: self.port, reason: "hello task ended unexpectedly")
            }
            group.cancelAll()
        }
    }

    private func performHello(on transport: any LoopbackTransport, purpose: HelloProof.Purpose) async throws {
        try await transport.start()
        try Task.checkCancellation() // a cancelled socket is "not ready", which must not read as a wrong listener
        guard transport.state == .ready else {
            throw VerifiedConnectionError.unverified(port: port, reason: "transport not ready")
        }

        let nonce = HelloProof.generateNonce()
        let hostHeader = Self.hostHeaderValue(host: host, port: port)
        let rawHello =
            "GET /api/app/hello?n=\(nonce)&p=\(purpose.rawValue) HTTP/1.1\r\n" +
            "Host: \(hostHeader)\r\n" +
            "Connection: keep-alive\r\n" +
            "\r\n"

        try await transport.send(Data(rawHello.utf8))
        let response = try await HTTPWireParser.readResponse(
            from: transport,
            port: port,
            maxBodyBytes: 16 * 1024
        )

        guard response.status == 200 else {
            throw VerifiedConnectionError.unverified(port: port, reason: "unexpected hello status \(response.status)")
        }

        guard let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              let proof = json["proof"] as? String,
              let returnedPurpose = json["purpose"] as? String
        else {
            throw VerifiedConnectionError.unverified(port: port, reason: "malformed hello JSON")
        }

        guard returnedPurpose == purpose.rawValue else {
            throw VerifiedConnectionError.unverified(port: port, reason: "hello purpose mismatch")
        }

        try Task.checkCancellation() // a cancelled socket has no endpoints either
        guard let remote = transport.remoteEndpoint, let local = transport.localEndpoint else {
            throw VerifiedConnectionError.unverified(port: port, reason: "missing connection endpoint")
        }

        guard Self.isLoopbackHost(remote.host), remote.port == String(port) else {
            throw VerifiedConnectionError.unverified(port: port, reason: "remote endpoint mismatch")
        }

        let verified = HelloProof.verify(
            secret: secret,
            nonce: nonce,
            purpose: purpose,
            server: remote,
            client: local,
            proof: proof
        )
        guard verified else {
            throw VerifiedConnectionError.unverified(port: port, reason: "invalid hello proof")
        }
    }
}
