// U-40 review, fix round 1: unusable server times, a time source that is not a calibration, a restarting backend
// behind the ownership check, a pong that cannot be sent, and the byte bound of the unconsumed queue. The socket
// runs on a verified connection over an in-memory transport.
import CryptoKit
import Foundation
import Testing

@testable import SentinelCore

private let secret = AppSecret.generate()
private let server = HelloProof.Endpoint(host: "127.0.0.1", port: 18041)
private let client = HelloProof.Endpoint(host: "127.0.0.1", port: 54041)
private let started = Date(timeIntervalSince1970: 1_700_000_000)

/// What the fake backend does after the upgrade, and what it saw.
private final class Backend: @unchecked Sendable {
    private let lock = NSLock()
    var messages: [Data] = []        // server frames, in order
    var wrongProof = false
    var helloSilent = false
    var pongHangs = false
    private var _hellos = 0
    private var _sent = 0
    private var _served = 0
    var hellos: Int { lock.withLock { _hellos } }
    /// Bytes the app wrote, and bytes it read of the server's frames.
    var sent: Int { lock.withLock { _sent } }
    var served: Int { lock.withLock { _served } }
    func hello() { lock.withLock { _hellos += 1 } }
    func wrote(_ n: Int) { lock.withLock { _sent += n } }
    func read(_ n: Int) { lock.withLock { _served += n } }
}

private final class Wire: LoopbackTransport, @unchecked Sendable {
    let options: LoopbackTransportOptions
    let remoteEndpoint: HelloProof.Endpoint? = server
    let localEndpoint: HelloProof.Endpoint? = client
    private let backend: Backend
    private let lock = NSLock()
    private var chunks: [(data: Data, isMessage: Bool)] = []
    private var _state: LoopbackTransportState = .setup
    private var upgraded = false

    init(options: LoopbackTransportOptions, backend: Backend) {
        self.options = options
        self.backend = backend
    }

    var state: LoopbackTransportState { lock.withLock { _state } }
    func start() async throws { lock.withLock { _state = .ready } }
    func close() async { lock.withLock { _state = .cancelled } }

    func send(_ data: Data) async throws {
        backend.wrote(data.count)
        if lock.withLock({ upgraded }) {
            // a masked pong: opcode 0xA
            if backend.pongHangs && data.first == 0x8A { try await Task.sleep(for: .seconds(600)) }
            return
        }
        let request = String(decoding: data, as: UTF8.self)
        if request.hasPrefix("GET /api/app/hello") {
            backend.hello()
            if backend.helloSilent { return }
            let query = request.split(separator: " ")[1]
            let items = URLComponents(string: String(query))?.queryItems ?? []
            let nonce = items.first { $0.name == "n" }?.value ?? ""
            var proof = try HelloProof.compute(secret: secret, nonce: nonce, purpose: .ws, server: server, client: client)
            if backend.wrongProof { proof = String(proof.reversed()) }
            let body = "{\"proof\":\"\(proof)\",\"purpose\":\"ws\"}"
            queue("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        } else {
            let key = request.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("sec-websocket-key:") }?
                .split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces) ?? ""
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
                .base64EncodedString()
            queue("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                  + "Sec-WebSocket-Accept: \(accept)\r\n\r\n")
            lock.withLock {
                upgraded = true
                chunks += backend.messages.map { ($0, true) }
            }
        }
    }

    private func queue(_ text: String) { lock.withLock { chunks.append((Data(text.utf8), false)) } }

    func receive(maximumLength: Int) async throws -> Data {
        while state == .ready {
            let next: Data? = lock.withLock {
                guard !chunks.isEmpty else { return nil }
                let head = chunks[0]
                let part = Data(head.data.prefix(maximumLength))
                if part.count == head.data.count {
                    chunks.removeFirst()
                } else {
                    chunks[0].data = Data(head.data.dropFirst(part.count))
                }
                if head.isMessage { backend.read(part.count) }
                return part
            }
            if let next { return next }
            try await Task.sleep(for: .milliseconds(10))
        }
        return Data()
    }
}

private func connection(_ backend: Backend) -> VerifiedConnection {
    VerifiedConnection(port: 18041, secret: secret) { _, _, options in Wire(options: options, backend: backend) }
}

private func socket(_ connection: VerifiedConnection, retries: Int = 30) -> PlaybackSocket {
    PlaybackSocket(connection: connection, sessionCookie: "cookie", configuration: PlaybackSocketConfiguration(
        retryInterval: .milliseconds(10), maxRetries: retries, maximumMessageSize: 64 * 1024 * 1024))
}

private let segmentNote = wireFrame(0x1, Data("""
    {"type":"segment","codec":"h264","time_source":"calibration","approx":false,"display_from":100,"first_utc":100}
    """.utf8))

private func media(_ time: Double, bytes: Int) -> Data {
    var message = Data([1])
    withUnsafeBytes(of: time.bitPattern.bigEndian) { message.append(contentsOf: $0) }
    message.append(Data(count: bytes))
    return wireFrame(0x2, message)
}

private func close(_ code: UInt16) -> Data { wireFrame(0x8, Data([UInt8(code >> 8), UInt8(code & 0xFF)])) }

private func finished(_ events: AsyncStream<PlaybackEvent>) async -> (PlaybackCloseDisposition, attempts: Int)? {
    var attempts = 0
    for await event in events {
        if case .attempt(let n) = event { attempts = n }
        if case .finished(let disposition, _) = event { return (disposition, attempts) }
    }
    return nil
}

/// The listeners on the port, one answer per check (the last repeats).
private final class Listeners: ProcessTableProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [[ListenerOwnerRecord]]
    init(_ answers: [[ListenerOwnerRecord]]) { self.answers = answers }
    func tcpListeners(onPort port: UInt16) throws -> [ListenerOwnerRecord] {
        lock.withLock { answers.count > 1 ? answers.removeFirst() : answers[0] }
    }
}

private final class Owner: @unchecked Sendable {
    private let lock = NSLock()
    private var owners: [ProcessIdentity?]
    init(_ owners: [ProcessIdentity?]) { self.owners = owners }
    func next() -> ProcessIdentity? { lock.withLock { owners.count > 1 ? owners.removeFirst() : owners[0] } }
}

private func restartable(_ backend: Backend, listeners: [[ListenerOwnerRecord]], owners: [ProcessIdentity?])
    -> VerifiedConnection {
    let owner = Owner(owners)
    return VerifiedConnection(
        port: 18041, secret: secret, ownership: ListenerOwnership(provider: Listeners(listeners)),
        currentOwner: { owner.next() }, ownershipRecheckDelay: .milliseconds(1)
    ) { _, _, options in Wire(options: options, backend: backend) }
}

private let old = ProcessIdentity(pid: 10, startTime: started)
private let new = ProcessIdentity(pid: 11, startTime: started + 5)

@Suite("Playback review regressions: times and labels")
struct PlaybackTimeBoundRegressionTests {
    @Test("a time far outside any recording is refused where it is parsed", arguments: [1e300, -1e300, 1e11, -1e11])
    func unusableTimes(value: Double) {
        var message = Data([1])
        withUnsafeBytes(of: value.bitPattern.bigEndian) { message.append(contentsOf: $0) }
        #expect(PlaybackFrameParser.parse(message + Data([0, 0, 0, 1])) == nil)
        for field in ["display_from", "first_utc"] {
            var fields = ["display_from": "100", "first_utc": "100"]
            fields[field] = String(value)
            let note = "{\"type\":\"segment\",\"codec\":\"h264\",\"time_source\":\"calibration\","
                + "\"display_from\":\(fields["display_from"]!),\"first_utc\":\(fields["first_utc"]!)}"
            #expect(PlaybackNote.parse(note) == nil, "\(field)")
        }
    }

    @Test("an unknown time source is approximate even without approx")
    func unknownSource() throws {
        let segment = PlaybackSegment(codec: "h264", timeSource: "guess", approx: false, displayFrom: 100,
                                      firstUTC: 100, boundS: nil)
        let label = try #require(TimeLabel(frameTime: 100, segment: segment, utcOffsetMinutes: 0))
        #expect(label.isApproximate)
        #expect(label.text == "≈ 00:01:40")
    }
}

@Suite("Playback review regressions: the verified socket")
struct PlaybackSocketRestartRegressionTests {
    @Test("no listener during a restart is retried, and nothing is sent until there is one")
    func noListener() async throws {
        let backend = Backend()
        backend.messages = [segmentNote, close(1000)]
        // three looks an attempt: two attempts find nothing at all
        let conn = restartable(backend, listeners: Array(repeating: [], count: 6) + [[.owned(old)]], owners: [old])
        let end = try #require(await finished(socket(conn).open(channel: "c", start: "s", speed: "1")))
        #expect(end.0 == .feedEnded)
        #expect(end.attempts == 3)
        #expect(backend.hellos == 1)
    }

    @Test("a respawned backend is accepted once its pid is the recorded one")
    func newPid() async throws {
        let backend = Backend()
        backend.messages = [segmentNote, close(1000)]
        let conn = restartable(backend, listeners: [[.owned(new)]], owners: [old, old, new])
        let end = try #require(await finished(socket(conn).open(channel: "c", start: "s", speed: "1")))
        #expect(end.0 == .feedEnded)
        #expect(end.attempts == 3)
        #expect(backend.hellos == 1)
    }

    @Test("with no recorded backend every attempt is refused before a byte is sent")
    func noOwner() async throws {
        let backend = Backend()
        let conn = restartable(backend, listeners: [[.owned(old)]], owners: [nil])
        let end = try #require(await finished(socket(conn, retries: 2).open(channel: "c", start: "s", speed: "1")))
        #expect(end.0 == .cannotOpen)
        #expect(end.attempts == 3)
        #expect(backend.sent == 0)
    }

    @Test("another process on the port counts against the backend, is sent nothing and is not final")
    func foreignOwner() async throws {
        let backend = Backend()
        let conn = VerifiedConnection(
            port: 18041, secret: secret, expectedOwner: old,
            ownership: ListenerOwnership(provider: Listeners([[.owned(new)]]))
        ) { _, _, options in Wire(options: options, backend: backend) }
        let error = try #require(await #expect(throws: VerifiedConnectionError.self) {
            _ = try await conn.verifyForRequest()
        })
        #expect(error.failedToProveItself)
        #expect(!error.isFinal)
        #expect(backend.sent == 0)
    }

    @Test("cancelling while the hello is unanswered is a cancellation, not a failed proof", .timeLimit(.minutes(1)))
    func cancelledHello() async throws {
        let backend = Backend()
        backend.helloSilent = true
        let conn = VerifiedConnection(port: 18041, secret: secret, helloTimeout: .seconds(30)) { _, _, options in
            Wire(options: options, backend: backend)
        }
        let task = Task { _ = try await conn.verifyForRequest() }
        while backend.hellos == 0 { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("a proof that does not verify is still final")
    func wrongProof() async throws {
        let backend = Backend()
        backend.wrongProof = true
        let end = try #require(await finished(socket(connection(backend)).open(channel: "c", start: "s", speed: "1")))
        #expect(end.0 == .failed)
        #expect(end.attempts == 1)
        #expect(backend.hellos == 1)
    }

    @Test("a pong that cannot be written ends the socket", .timeLimit(.minutes(1)))
    func pongDeadline() async throws {
        let backend = Backend()
        backend.pongHangs = true
        backend.messages = [segmentNote, wireFrame(0x9, Data())]
        let clock = ContinuousClock()
        let from = clock.now
        let end = try #require(await finished(socket(connection(backend)).open(channel: "c", start: "s", speed: "1")))
        #expect(end.0 == .feedEnded)
        #expect(clock.now - from < .seconds(15))
    }

    @Test("a consumer that stalls stops the reading by bytes, not only by count", .timeLimit(.minutes(1)))
    func byteBound() async throws {
        let backend = Backend()
        let size = 3 << 20
        backend.messages = (0..<10).map { media(100 + Double($0), bytes: size) } + [close(1000)]
        let stream = socket(connection(backend)).open(channel: "c", start: "s", speed: "1")
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()   // .attempt
        try await Task.sleep(for: .seconds(1))
        // 3 messages pass the 8 MiB mark; a count of 8 would have let 24 MiB in
        #expect(backend.served < 4 * size + 4096, "read \(backend.served >> 20) MiB")
        var frames = 0
        while let event = await iterator.next() {
            if case .frame = event { frames += 1 }
        }
        #expect(frames == 10)
    }

    @Test("one message larger than the byte bound still passes", .timeLimit(.minutes(1)))
    func oversized() async throws {
        let backend = Backend()
        backend.messages = [media(100, bytes: 9 << 20), media(101, bytes: 16), close(1000)]
        var frames = 0
        for await event in socket(connection(backend)).open(channel: "c", start: "s", speed: "1") {
            if case .frame = event { frames += 1 }
        }
        #expect(frames == 2)
    }
}
