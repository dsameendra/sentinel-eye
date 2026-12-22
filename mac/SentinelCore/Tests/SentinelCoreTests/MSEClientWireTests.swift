// U-31: implementer's tests for what the frozen fakes skip over: the production opener and its RFC 6455 framing
// (driven through a scripted LoopbackTransport), the reconnect rules, and demuxer edge cases. Synthetic bytes only.

import CryptoKit
import Foundation
import Testing
@testable import SentinelCore

let wireSecret = try! AppSecret("u31-wire-secret-0123456789abcdef012345678")

/// One server connection: answers the hello itself, then replays `script` after the Upgrade request.
final class WireTransport: LoopbackTransport, @unchecked Sendable {
    enum Step: Sendable {
        /// No answer to the hello, a closed connection instead of one, or a hello status other than 200.
        case silentHello, helloEOF, helloStatus(Int)
        /// Answers the hello 200 with a proof that does not verify.
        case badProof
        /// Accepts, then never completes the send of a frame with this first byte.
        case hungSend(UInt8)
        /// Bytes of the upgrade response; `frames` are appended to the same read as the 101 head.
        case accept(frames: Data)
        case status(Int)
        case badAccept
        case eofOnUpgrade
    }

    let options = LoopbackTransportOptions()
    let remoteEndpoint: HelloProof.Endpoint? = HelloProof.Endpoint(host: "127.0.0.1", port: "18996")
    let localEndpoint: HelloProof.Endpoint? = HelloProof.Endpoint(host: "127.0.0.1", port: "50999")
    private let lock = NSLock()
    private let step: Step
    private var _state = LoopbackTransportState.setup
    private var inbound = Data()
    private var eofWhenDrained = false
    private var _sent: [Data] = []

    init(_ step: Step) { self.step = step }

    var state: LoopbackTransportState { lock.withLock { _state } }
    var sent: [Data] { lock.withLock { _sent } }

    func start() async throws { lock.withLock { _state = .ready } }
    func close() async { lock.withLock { _state = .cancelled } }

    func send(_ data: Data) async throws {
        if case let .hungSend(first) = step, data.first == first { try await Task.sleep(for: .seconds(3600)) }
        try lock.withLock {
            guard _state == .ready else { throw VerifiedConnectionError.connectionClosed }
            _sent.append(data)
            let text = String(decoding: data, as: UTF8.self)
            if text.hasPrefix("GET /api/app/hello") {
                if case .silentHello = step { return }
                if case .helloEOF = step {
                    eofWhenDrained = true
                    return
                }
                if case let .helloStatus(code) = step {
                    inbound.append(Data("HTTP/1.1 \(code) Nope\r\nContent-Length: 0\r\n\r\n".utf8))
                    return
                }
                if case .badProof = step {
                    let body = "{\"proof\":\"\(String(repeating: "A", count: 43))\",\"purpose\":\"ws\"}"
                    inbound.append(Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8))
                    return
                }
                inbound.append(try Self.helloResponse(text, server: remoteEndpoint!, client: localEndpoint!))
            } else if text.hasPrefix("GET /ws") {
                let key = text.components(separatedBy: "\r\n")
                    .first { $0.hasPrefix("Sec-WebSocket-Key: ") }!
                    .dropFirst("Sec-WebSocket-Key: ".count)
                let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
                let accept = Data(digest).base64EncodedString()
                func head(_ value: String) -> Data {
                    Data(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                        + "Sec-WebSocket-Accept: \(value)\r\n\r\n").utf8)
                }
                switch step {
                case let .accept(frames):
                    inbound.append(head(accept) + frames)
                case .badAccept:
                    inbound.append(head("bm90LXRoZS1hY2NlcHQ="))
                case let .status(code):
                    inbound.append(Data("HTTP/1.1 \(code) Nope\r\nContent-Length: 0\r\n\r\n".utf8))
                case .eofOnUpgrade:
                    eofWhenDrained = true
                case .hungSend:
                    inbound.append(head(accept))
                case .silentHello, .helloEOF, .helloStatus, .badProof:
                    break
                }
            }
        }
    }

    func receive(maximumLength: Int) async throws -> Data {
        while true {
            let next: Data? = try lock.withLock {
                guard _state == .ready else { throw VerifiedConnectionError.connectionClosed }
                if !inbound.isEmpty {
                    let chunk = Data(inbound.prefix(maximumLength))
                    inbound = Data(inbound.dropFirst(chunk.count))
                    return chunk
                }
                return eofWhenDrained ? Data() : nil
            }
            if let next { return next }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func helloResponse(
        _ request: String,
        server: HelloProof.Endpoint,
        client: HelloProof.Endpoint
    ) throws -> Data {
        let target = request.split(separator: " ")[1]
        let items = URLComponents(string: "http://x" + target)!.queryItems!
        let nonce = items.first { $0.name == "n" }!.value!
        let purpose = items.first { $0.name == "p" }!.value!
        let proof = try HelloProof.compute(
            secret: wireSecret,
            nonce: nonce,
            purpose: HelloProof.Purpose(rawValue: purpose)!,
            server: server,
            client: client
        )
        let body = Data("{\"proof\":\"\(proof)\",\"purpose\":\"\(purpose)\"}".utf8)
        return Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
    }
}

/// Hands out the scripted transports in order; the last one repeats as a silent, open socket.
final class WireServer: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [WireTransport.Step]
    private var _transports: [WireTransport] = []

    init(_ steps: [WireTransport.Step]) { self.steps = steps }

    var transports: [WireTransport] { lock.withLock { _transports } }

    var connection: VerifiedConnection {
        // An answered hello must never time out on a slow machine; a silent one has to, without taking long.
        let silent = lock.withLock { steps.contains { if case .silentHello = $0 { true } else { false } } }
        return VerifiedConnection(port: 18996, secret: wireSecret, helloTimeout: .seconds(silent ? 5 : 30), transportFactory: { _, _, _ in
            self.lock.withLock {
                let step = self.steps.isEmpty ? .accept(frames: Data()) : self.steps.removeFirst()
                let transport = WireTransport(step)
                self._transports.append(transport)
                return transport
            }
        })
    }
}

func wireFrame(_ opcode: UInt8, _ payload: Data, fin: Bool = true) -> Data {
    var out = Data([(fin ? 0x80 : 0) | opcode])
    if payload.count < 126 {
        out.append(UInt8(payload.count))
    } else if payload.count <= 0xFFFF {
        out.append(contentsOf: [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
    } else {
        out.append(127)
        for shift in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8((UInt64(payload.count) >> shift) & 0xFF))
        }
    }
    out.append(payload)
    return out
}

func wireClose(_ code: UInt16) -> Data {
    wireFrame(0x8, Data([UInt8(code >> 8), UInt8(code & 0xFF)]))
}

/// Collects events until the `reconnects`th `.reconnecting`, or until the stream ends.
func wireCollect(_ client: MSEClient, reconnects: Int = 1) async -> [MSEClientEvent] {
    var events: [MSEClientEvent] = []
    var seen = 0
    for await event in client.events() {
        events.append(event)
        if case .reconnecting = event {
            seen += 1
            if seen == reconnects { break }
        }
    }
    return events
}

func wireClient(
    _ server: WireServer,
    stall: Duration = .seconds(5),
    reconnectOnNormalClose: Bool = false
) -> MSEClient {
    MSEClient(
        connection: server.connection,
        config: MSEClientConfig(
            streamName: "t1_sub",
            cookie: "abc",
            stallTimeout: stall,
            startupTimeout: stall,
            reconnectOnNormalClose: reconnectOnNormalClose
        ),
        sleeper: { _ in }
    )
}

@Suite("MSEClient: wire (AC-301, AC-029)")
struct MSEClientWireTests {
    @Test("leftover bytes, fragments with a ping between, a 20 MB frame and a close, after a hello")
    func framing() async {
        let big = Data(repeating: 0x7E, count: 20 * 1024 * 1024)
        let frames = wireFrame(0x1, Data("{\"type\":\"mse\",\"value\":\"video/mp4\"}".utf8))
            + wireFrame(0x2, Data([1, 2]), fin: false)
            + wireFrame(0x9, Data("hi".utf8))
            + wireFrame(0x0, Data([3]), fin: false)
            + wireFrame(0x0, Data([4, 5]))
            + wireFrame(0x2, big)
            + wireClose(4401)
        let server = WireServer([.accept(frames: frames)])
        let events = await wireCollect(wireClient(server, stall: .seconds(60)))

        #expect(events == [
            .connected(codecHeader: "video/mp4"),
            .fragment(Data([1, 2, 3, 4, 5])),
            .fragment(big),
            .closed(code: 4401, action: .authRequired),
        ])

        let transport = server.transports[0]
        let requests = transport.sent.map { String(decoding: $0, as: UTF8.self) }
        #expect(requests[0].hasPrefix("GET /api/app/hello"))
        #expect(!requests[0].contains("X-Sentinel-App") && !requests[0].contains("Cookie"))
        #expect(requests[1].hasPrefix("GET /ws?src=t1_sub"))
        #expect(requests[1].contains("X-Sentinel-App: \(wireSecret.rawValue)"))
        #expect(requests[1].contains("Cookie: se_session=abc"))
        // Initial message, pong, close reply: all client frames are masked.
        let opcodes = transport.sent.dropFirst(2).map { $0[$0.startIndex] & 0x0F }
        #expect(opcodes == [0x1, 0xA, 0x8])
        #expect(transport.sent.dropFirst(2).allSatisfy { $0[$0.startIndex + 1] & 0x80 != 0 })
        #expect(transport.state == .cancelled)
    }

    @Test("500, 503, EOF on upgrade and close 1008 reconnect, each with a new hello", arguments: [
        WireTransport.Step.status(500),
        .status(503),
        .eofOnUpgrade,
        .accept(frames: wireClose(1008)),
        .accept(frames: Data()),
    ])
    private func reconnects(step: WireTransport.Step) async {
        let server = WireServer([step, step])
        let events = await wireCollect(wireClient(server, stall: .milliseconds(60)), reconnects: 2)

        #expect(!events.contains { if case .failed = $0 { true } else { false } })
        #expect(events.last == .reconnecting(attempt: 1, delay: .milliseconds(500)))
        #expect(server.transports.count >= 2)
        #expect(server.transports.prefix(2).allSatisfy {
            String(decoding: $0.sent[0], as: UTF8.self).hasPrefix("GET /api/app/hello") && $0.state == .cancelled
        })
    }

    @Test("a wrong accept key or a redirect is terminal", arguments: [
        WireTransport.Step.badAccept,
        .status(302),
    ])
    private func terminal(step: WireTransport.Step) async {
        let server = WireServer([step])
        let events = await wireCollect(wireClient(server))

        #expect(events.count == 1)
        #expect(events.contains { if case .failed = $0 { true } else { false } })
        #expect(server.transports.count == 1)
        #expect(server.transports[0].state == .cancelled)
    }

    @Test("close 1000 reconnects only when asked to")
    func normalClose() async {
        let ending = await wireCollect(wireClient(WireServer([.accept(frames: wireClose(1000))])))
        #expect(ending == [.closed(code: 1000, action: .stopped)])

        let live = await wireCollect(wireClient(WireServer([.accept(frames: wireClose(1000))]), reconnectOnNormalClose: true))
        #expect(live == [
            .closed(code: 1000, action: .stopped),
            .reconnecting(attempt: 0, delay: .milliseconds(250)),
        ])
    }

    @Test("text neither postpones the stall watchdog nor resets the back-off")
    func textIsNotData() async {
        let errorThenClose = wireFrame(0x1, Data("{\"type\":\"error\",\"value\":\"no\"}".utf8)) + wireClose(1006)
        let server = WireServer([.accept(frames: errorThenClose), .accept(frames: errorThenClose)])
        let events = await wireCollect(wireClient(server), reconnects: 2)
        #expect(events.last == .reconnecting(attempt: 1, delay: .milliseconds(500)))

        let chatty = MSEClient(
            connection: WireServer([]).connection,
            config: MSEClientConfig(streamName: "t1_sub", startupTimeout: .milliseconds(150)),
            opener: { _, _, _ in ChattySession() },
            sleeper: { _ in }
        )
        let stalled = await wireCollect(chatty)
        #expect(stalled.contains(.stalled))
    }

    @Test("cancel() closes the socket and the same client can stream again")
    func cancelThenRestart() async throws {
        let server = WireServer([])
        let live = wireClient(server, stall: .seconds(60))
        let first = Task { for await _ in live.events() {} }
        while server.transports.first.map({ $0.sent.count < 3 }) ?? true {
            try await Task.sleep(for: .milliseconds(5))
        }
        live.cancel()
        await first.value
        #expect(server.transports[0].state == .cancelled)

        let second = Task { await wireCollect(live) }
        while server.transports.count < 2 || server.transports[1].sent.count < 3 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(server.transports[1].state == .ready)
        live.cancel()
        _ = await second.value
    }
}

/// Delivers each message after its delay, then stays open and silent.
private actor TimedSession: MSEWebSocketSession {
    private var script: [(Int, MSEWireMessage)]

    init(_ script: [(Int, MSEWireMessage)]) { self.script = script }

    func sendText(_ text: String) async throws {}

    func receive() async throws -> MSEWireMessage {
        guard !script.isEmpty else {
            try await Task.sleep(for: .seconds(60))
            return .closed(code: 1000, reason: "")
        }
        let (delay, message) = script.removeFirst()
        try await Task.sleep(for: .milliseconds(delay))
        return message
    }

    func close() async {}
}

private actor Sessions {
    private var scripts: [[(Int, MSEWireMessage)]]

    init(_ scripts: [[(Int, MSEWireMessage)]]) { self.scripts = scripts }

    func next() -> TimedSession { TimedSession(scripts.isEmpty ? [] : scripts.removeFirst()) }
}

/// The start of an init segment and of a media fragment, as far as the watchdog looks.
private let initMessage = MSEWireMessage.binary(Data([0, 0, 0, 8]) + Data("ftyp".utf8))
private let moovMessage = MSEWireMessage.binary(Data([0, 0, 0, 8]) + Data("moov".utf8))
private let mediaMessage = MSEWireMessage.binary(Data([0, 0, 0, 8]) + Data("moof".utf8))
private let done = MSEWireMessage.closed(code: 1000, reason: "")

private func timed(
    _ scripts: [[(Int, MSEWireMessage)]],
    stall: Duration,
    startup: Duration
) -> MSEClient {
    let sessions = Sessions(scripts)
    return MSEClient(
        connection: WireServer([]).connection,
        config: MSEClientConfig(streamName: "t1_sub", stallTimeout: stall, startupTimeout: startup),
        opener: { _, _, _ in await sessions.next() },
        sleeper: { _ in }
    )
}

@Suite("MSEClient: stall and startup deadlines (AC-301)")
struct MSEClientDeadlineTests {
    @Test("defaults are 2 s once media flows and 12 s to the first media")
    func defaults() {
        let config = MSEClientConfig(streamName: "t1_sub")
        #expect(config.stallTimeout == .seconds(2))
        #expect(config.startupTimeout == .seconds(12))
    }

    @Test("a wait for the first keyframe longer than the stall timeout is not a stall", arguments: [
        initMessage, moovMessage,
    ])
    func keyframeWait(opening: MSEWireMessage) async {
        let live = timed([[(0, opening), (3000, mediaMessage), (0, done)]], stall: .seconds(2), startup: .seconds(30))
        let events = await wireCollect(live)
        #expect(!events.contains(.stalled))
        #expect(events.last == .closed(code: 1000, action: .stopped))
    }

    @Test("silence after media stalls at the stall timeout, and an init then counts as data")
    func stallAfterMedia() async {
        let clock = ContinuousClock()
        let start = clock.now
        let live = timed(
            [[(0, initMessage), (0, mediaMessage), (2000, moovMessage), (2000, mediaMessage)]],
            stall: .seconds(3),
            startup: .seconds(30)
        )
        let events = await wireCollect(live)
        #expect(events.filter { $0 == .stalled }.count == 1)
        #expect(events.count == 6)  // four fragments, the stall, the reconnect
        #expect(start.duration(to: clock.now) < .seconds(25))  // not the startup deadline
    }

    @Test("neither the init segment nor text moves the startup deadline")
    func startupDeadline() async {
        let text = MSEWireMessage.text("{\"type\":\"mse\",\"value\":\"x\"}")
        let clock = ContinuousClock()
        let start = clock.now
        let live = timed([[(3500, initMessage), (500, text), (7500, mediaMessage)]], stall: .milliseconds(50), startup: .seconds(5))
        let events = await wireCollect(live)
        let elapsed = start.duration(to: clock.now)
        #expect(events.contains(.stalled))
        // Moved by the init segment it would be 3.55 s or 8.5 s, by the text 9 s.
        #expect(elapsed >= .seconds(5) && elapsed < .seconds(8))
    }

    @Test("a reconnect gets the startup deadline again")
    func reconnectStartsUnarmed() async {
        let live = timed(
            [[(0, mediaMessage)], [(0, initMessage), (3000, mediaMessage), (0, done)]],
            stall: .seconds(2),
            startup: .seconds(30)
        )
        let events = await wireCollect(live, reconnects: 2)
        #expect(events.filter { $0 == .stalled }.count == 1)
        #expect(events.last == .closed(code: 1000, action: .stopped))
    }
}

private struct ChattySession: MSEWebSocketSession {
    func sendText(_ text: String) async throws {}
    func receive() async throws -> MSEWireMessage {
        try await Task.sleep(for: .milliseconds(20))
        return .text("{\"type\":\"mse\",\"value\":\"x\"}")
    }
    func close() async {}
}
