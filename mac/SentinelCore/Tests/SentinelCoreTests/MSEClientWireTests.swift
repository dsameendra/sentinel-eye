// U-31: implementer's tests for what the frozen fakes skip over: the production opener and its RFC 6455 framing
// (driven through a scripted LoopbackTransport), the reconnect rules, and demuxer edge cases. Synthetic bytes only.

import CryptoKit
import Foundation
import Testing
@testable import SentinelCore

private let wireSecret = try! AppSecret("u31-wire-secret-0123456789abcdef012345678")

/// One server connection: answers the hello itself, then replays `script` after the Upgrade request.
private final class ScriptedTransport: LoopbackTransport, @unchecked Sendable {
    enum Step: Sendable {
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
        try lock.withLock {
            guard _state == .ready else { throw VerifiedConnectionError.connectionClosed }
            _sent.append(data)
            let text = String(decoding: data, as: UTF8.self)
            if text.hasPrefix("GET /api/app/hello") {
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
private final class Server: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [ScriptedTransport.Step]
    private var _transports: [ScriptedTransport] = []

    init(_ steps: [ScriptedTransport.Step]) { self.steps = steps }

    var transports: [ScriptedTransport] { lock.withLock { _transports } }

    var connection: VerifiedConnection {
        VerifiedConnection(port: 18996, secret: wireSecret, transportFactory: { _, _, _ in
            self.lock.withLock {
                let step = self.steps.isEmpty ? .accept(frames: Data()) : self.steps.removeFirst()
                let transport = ScriptedTransport(step)
                self._transports.append(transport)
                return transport
            }
        })
    }
}

private func frame(_ opcode: UInt8, _ payload: Data, fin: Bool = true) -> Data {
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

private func closeFrame(_ code: UInt16) -> Data {
    frame(0x8, Data([UInt8(code >> 8), UInt8(code & 0xFF)]))
}

/// Collects events until the `reconnects`th `.reconnecting`, or until the stream ends.
private func collect(_ client: MSEClient, reconnects: Int = 1) async -> [MSEClientEvent] {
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

private func client(
    _ server: Server,
    stall: Duration = .seconds(5),
    reconnectOnNormalClose: Bool = false
) -> MSEClient {
    MSEClient(
        connection: server.connection,
        config: MSEClientConfig(
            streamName: "t1_sub",
            cookie: "abc",
            stallTimeout: stall,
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
        let frames = frame(0x1, Data("{\"type\":\"mse\",\"value\":\"video/mp4\"}".utf8))
            + frame(0x2, Data([1, 2]), fin: false)
            + frame(0x9, Data("hi".utf8))
            + frame(0x0, Data([3]), fin: false)
            + frame(0x0, Data([4, 5]))
            + frame(0x2, big)
            + closeFrame(4401)
        let server = Server([.accept(frames: frames)])
        let events = await collect(client(server))

        #expect(events == [
            .connected(codecHeader: "video/mp4"),
            .fragment(Data([1, 2, 3, 4, 5])),
            .fragment(big),
            .closed(code: 4401, action: .authRequired),
            .reconnecting(attempt: 0, delay: .milliseconds(250)),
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

    @Test("403, EOF on upgrade and close 1008/4403/1006 reconnect, each with a new hello", arguments: [
        ScriptedTransport.Step.status(403),
        .eofOnUpgrade,
        .accept(frames: closeFrame(1008)),
        .accept(frames: closeFrame(4403)),
        .accept(frames: Data()),
    ])
    private func reconnects(step: ScriptedTransport.Step) async {
        let server = Server([step, step])
        let events = await collect(client(server, stall: .milliseconds(60)), reconnects: 2)

        #expect(!events.contains { if case .failed = $0 { true } else { false } })
        #expect(events.last == .reconnecting(attempt: 1, delay: .milliseconds(500)))
        #expect(server.transports.count >= 2)
        #expect(server.transports.prefix(2).allSatisfy {
            String(decoding: $0.sent[0], as: UTF8.self).hasPrefix("GET /api/app/hello") && $0.state == .cancelled
        })
    }

    @Test("a wrong accept key or a redirect is terminal", arguments: [
        ScriptedTransport.Step.badAccept,
        .status(302),
    ])
    private func terminal(step: ScriptedTransport.Step) async {
        let server = Server([step])
        let events = await collect(client(server))

        #expect(events.count == 1)
        #expect(events.contains { if case .failed = $0 { true } else { false } })
        #expect(server.transports.count == 1)
        #expect(server.transports[0].state == .cancelled)
    }

    @Test("close 1000 reconnects only when asked to")
    func normalClose() async {
        let ending = await collect(client(Server([.accept(frames: closeFrame(1000))])))
        #expect(ending == [.closed(code: 1000, action: .stopped)])

        let live = await collect(client(Server([.accept(frames: closeFrame(1000))]), reconnectOnNormalClose: true))
        #expect(live == [
            .closed(code: 1000, action: .stopped),
            .reconnecting(attempt: 0, delay: .milliseconds(250)),
        ])
    }

    @Test("text neither postpones the stall watchdog nor resets the back-off")
    func textIsNotData() async {
        let errorThenClose = frame(0x1, Data("{\"type\":\"error\",\"value\":\"no\"}".utf8)) + closeFrame(1006)
        let server = Server([.accept(frames: errorThenClose), .accept(frames: errorThenClose)])
        let events = await collect(client(server), reconnects: 2)
        #expect(events.last == .reconnecting(attempt: 1, delay: .milliseconds(500)))

        let chatty = MSEClient(
            connection: Server([]).connection,
            config: MSEClientConfig(streamName: "t1_sub", stallTimeout: .milliseconds(150)),
            opener: { _, _, _ in ChattySession() },
            sleeper: { _ in }
        )
        let stalled = await collect(chatty)
        #expect(stalled.contains(.stalled))
    }

    @Test("cancel() closes the socket and the same client can stream again")
    func cancelThenRestart() async throws {
        let server = Server([])
        let live = client(server)
        let first = Task { for await _ in live.events() {} }
        while server.transports.first.map({ $0.sent.count < 3 }) ?? true {
            try await Task.sleep(for: .milliseconds(5))
        }
        live.cancel()
        await first.value
        #expect(server.transports[0].state == .cancelled)

        let second = Task { await collect(live) }
        while server.transports.count < 2 || server.transports[1].sent.count < 3 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(server.transports[1].state == .ready)
        live.cancel()
        _ = await second.value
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

// MARK: - Demuxer edges

private func be32(_ v: UInt32) -> Data {
    Data([UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
}

private func box(_ type: String, _ payload: Data) -> Data {
    be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
}

/// A `moov` with one `avc1` entry; `level` varies the config record.
private func moov(level: UInt8 = 0x29) -> Data {
    var entry = Data(count: 78)
    entry[25] = 64
    entry[27] = 48
    entry.append(box("avcC", Data([1, 0x64, 0, level, 0xFF, 0xE0, 0])))
    let stsd = box("stsd", be32(0) + be32(1) + box("avc1", entry))
    let mdhd = box("mdhd", be32(0) + be32(0) + be32(0) + be32(90_000) + be32(0) + be32(0))
    let mdia = box("mdia", mdhd + box("minf", box("stbl", stsd)))
    return box("moov", box("trak", mdia))
}

private func fragment(tfhd: Data, truns: [Data], payload: Data) -> Data {
    let traf = box("traf", box("tfhd", tfhd) + truns.reduce(Data()) { $0 + box("trun", $1) })
    return box("moof", traf) + box("mdat", payload)
}

/// `tfhd` with default sample size and flags.
private func tfhd(size: UInt32, flags: UInt32 = 0) -> Data {
    be32(0x02_0030) + be32(1) + be32(size) + be32(flags)
}

private func samples(_ events: [FMP4Event]) -> [Data] {
    events.compactMap { if case let .sample(s) = $0 { s.data } else { nil } }
}

@Suite("FMP4: demuxer edges (AC-302c, AC-302f)")
struct FMP4DemuxerEdgeTests {
    @Test("a trun without data_offset continues after the previous run")
    func runsAreContiguous() throws {
        var demux = FMP4Demuxer()
        _ = try demux.push(moov())
        let one = be32(0) + be32(1)
        let events = try demux.push(fragment(tfhd: tfhd(size: 2), truns: [one, one], payload: Data([1, 2, 3, 4])))
        #expect(samples(events) == [Data([1, 2]), Data([3, 4])])
    }

    @Test("an empty sample is rejected, so sample_count alone cannot size the output")
    func emptySample() throws {
        var demux = FMP4Demuxer()
        _ = try demux.push(moov())
        #expect(throws: FMP4DemuxError.malformedBox("empty sample")) {
            _ = try demux.push(fragment(tfhd: tfhd(size: 0), truns: [be32(0) + be32(.max)], payload: Data([1])))
        }
    }

    @Test("an absolute base_data_offset is rejected")
    func baseDataOffset() throws {
        var demux = FMP4Demuxer()
        _ = try demux.push(moov())
        let header = be32(0x00_0001) + be32(1) + be32(0) + be32(0)
        #expect(throws: FMP4DemuxError.malformedBox("tfhd base_data_offset is not supported")) {
            _ = try demux.push(fragment(tfhd: header, truns: [be32(0) + be32(1)], payload: Data([1])))
        }
    }

    @Test("a changed moov needs a new keyframe; a repeated one does not")
    func newConfigRegates() throws {
        var demux = FMP4Demuxer()
        let run = [be32(0) + be32(1)]
        let key = fragment(tfhd: tfhd(size: 1), truns: run, payload: Data([1]))
        let delta = fragment(tfhd: tfhd(size: 1, flags: 0x0001_0000), truns: run, payload: Data([2]))

        _ = try demux.push(moov())
        #expect(samples(try demux.push(key + delta)) == [Data([1]), Data([2])])
        _ = try demux.push(moov())
        #expect(samples(try demux.push(delta)) == [Data([2])])
        _ = try demux.push(moov(level: 0x2A))
        #expect(samples(try demux.push(delta)).isEmpty)
        #expect(samples(try demux.push(key + delta)) == [Data([1]), Data([2])])
    }
}
