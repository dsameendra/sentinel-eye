// U-31 / AC-301 / AC-029 / AC-030 / AC-026 / W-005 / W-006:
// Fail-first tests for MSEClient (go2rtc MSE message protocol, 64 MiB message cap,
// close codes 1008/4401/4403, 2 s stall watchdog, exponential back-off 0.25/0.5/1.0/2.0 s,
// and reconnect requesting a fresh VerifiedConnection hello each time).
//
// Exact public Swift API contract expected in SentinelCore:
//
//   // mac/SentinelCore/Sources/SentinelCore/Live/MSEClient.swift
//   public enum MSEWireMessage: Equatable, Sendable {
//       case text(String)
//       case binary(Data)
//       case closed(code: UInt16?, reason: String)
//   }
//
//   public enum MSECloseAction: Equatable, Sendable {
//       case reconnect
//       case authRequired
//       case forbidden
//       case protocolError
//       case stopped
//   }
//
//   public enum MSEClientEvent: Equatable, Sendable {
//       case connected(codecHeader: String?)
//       case fragment(Data)
//       case serverError(String)
//       case stalled
//       case closed(code: UInt16?, action: MSECloseAction)
//       case reconnecting(attempt: Int, delay: Duration)
//       case failed(String)
//   }
//
//   public protocol MSEWebSocketSession: Sendable {
//       func sendText(_ text: String) async throws
//       func receive() async throws -> MSEWireMessage
//       func close() async
//   }
//
//   public typealias MSEWebSocketOpener = @Sendable (
//       _ connection: VerifiedConnection,
//       _ path: String,
//       _ cookie: String?
//   ) async throws -> any MSEWebSocketSession
//
//   public struct MSEClientConfig: Equatable, Sendable {
//       public let streamName: String
//       public let cookie: String?
//       public let stallTimeout: Duration
//       public let maximumMessageSize: Int
//       public init(
//           streamName: String,
//           cookie: String? = nil,
//           stallTimeout: Duration = MSEClient.defaultStallTimeout,
//           maximumMessageSize: Int = MSEClient.defaultMaximumMessageSize
//       )
//   }
//
//   public final class MSEClient: Sendable {
//       public static let mseCodecs: String = "avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0"
//       public static let initialMessage: String = "{\"type\":\"mse\",\"value\":\"avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0\"}"
//       public static let defaultMaximumMessageSize: Int = 64 * 1024 * 1024
//       public static let defaultStallTimeout: Duration = .seconds(2)
//       public static let backoffSchedule: [Double] = [0.25, 0.5, 1.0, 2.0]
//       public static func backoffDelay(attempt: Int) -> Duration
//       public static func classifyClose(code: UInt16?) -> MSECloseAction
//       public static func parseServerText(_ text: String) -> MSEClientEvent?
//       public init(
//           connection: VerifiedConnection,
//           config: MSEClientConfig,
//           opener: @escaping MSEWebSocketOpener = MSEClient.defaultOpener,
//           sleeper: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
//       )
//       public static func defaultOpener(
//           connection: VerifiedConnection,
//           path: String,
//           cookie: String?
//       ) async throws -> any MSEWebSocketSession
//       public func streamPath() -> String
//       public func events() -> AsyncStream<MSEClientEvent>
//       public func cancel()
//   }

import Foundation
import Testing
@testable import SentinelCore

// MARK: - Deterministic fakes (no network, no process env mutation)

private actor FakeMSESession: MSEWebSocketSession {
    var sentTexts: [String] = []
    private var incoming: [MSEWireMessage]
    private var closed = false
    private let delayBeforeNext: Duration?

    init(incoming: [MSEWireMessage], delayBeforeNext: Duration? = nil) {
        self.incoming = incoming
        self.delayBeforeNext = delayBeforeNext
    }

    func sendText(_ text: String) async throws {
        sentTexts.append(text)
    }

    func receive() async throws -> MSEWireMessage {
        if let delayBeforeNext {
            try await Task.sleep(for: delayBeforeNext)
        }
        if incoming.isEmpty {
            return .closed(code: 1000, reason: "eof")
        }
        return incoming.removeFirst()
    }

    func close() async {
        closed = true
    }

    func isClosed() -> Bool { closed }
    func recordedTexts() -> [String] { sentTexts }
}

private final class FakeHelloTransport: LoopbackTransport, @unchecked Sendable {
    let options: LoopbackTransportOptions
    private let lock = NSLock()
    private var _state: LoopbackTransportState = .setup
    let remoteEndpoint: HelloProof.Endpoint?
    let localEndpoint: HelloProof.Endpoint?
    private let secret: AppSecret
    private let onHello: @Sendable (String) -> Void
    private var responseBuffer = Data()
    private let spoofLocalEndpoint: Bool

    init(
        secret: AppSecret,
        options: LoopbackTransportOptions,
        remote: HelloProof.Endpoint,
        local: HelloProof.Endpoint,
        spoofLocalEndpoint: Bool = false,
        onHello: @escaping @Sendable (String) -> Void
    ) {
        self.secret = secret
        self.options = options
        self.remoteEndpoint = remote
        self.localEndpoint = local
        self.spoofLocalEndpoint = spoofLocalEndpoint
        self.onHello = onHello
    }

    var state: LoopbackTransportState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    func start() async throws {
        lock.withLock { _state = .ready }
    }

    func send(_ data: Data) async throws {
        let text = String(decoding: data, as: UTF8.self)
        guard let firstLine = text.split(separator: "\r\n").first,
              let pathPart = firstLine.split(separator: " ").dropFirst().first,
              let comps = URLComponents(string: "http://127.0.0.1" + String(pathPart)),
              let nonce = comps.queryItems?.first(where: { $0.name == "n" })?.value,
              let purposeRaw = comps.queryItems?.first(where: { $0.name == "p" })?.value,
              let purpose = HelloProof.Purpose(rawValue: purposeRaw),
              let remote = remoteEndpoint,
              let local = localEndpoint
        else {
            responseBuffer = Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n".utf8)
            return
        }
        onHello(nonce)
        let proofClient = spoofLocalEndpoint
            ? HelloProof.Endpoint(host: local.host, port: "59999")
            : local
        let proof = try HelloProof.compute(
            secret: secret,
            nonce: nonce,
            purpose: purpose,
            server: remote,
            client: proofClient
        )
        let body = Data("{\"proof\":\"\(proof)\",\"purpose\":\"\(purposeRaw)\"}".utf8)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
        responseBuffer = Data(head.utf8) + body
    }

    func receive(maximumLength: Int) async throws -> Data {
        guard !responseBuffer.isEmpty else { return Data() }
        let chunk = responseBuffer.prefix(maximumLength)
        responseBuffer.removeFirst(chunk.count)
        return Data(chunk)
    }

    func close() async {
        lock.withLock { _state = .cancelled }
    }
}

private actor CounterBox {
    var count = 0
    var nonces: [String] = []
    var sleeps: [Duration] = []
    var nextLocalPort: UInt16 = 50_000

    func recordNonce(_ n: String) {
        count += 1
        nonces.append(n)
    }

    func recordSleep(_ d: Duration) {
        sleeps.append(d)
    }

    func allocatePort() -> UInt16 {
        let p = nextLocalPort
        nextLocalPort += 1
        return p
    }
}

// MARK: - Protocol & policy tests

@Suite("MSEClient: Protocol, Caps, Close Policy & Back-off (AC-301)")
struct MSEClientTests {
    private static let testSecret = try! AppSecret("u31-test-secret-0123456789abcdef0123456789A")

    @Test("exact first message string and never webrtc/*")
    func exactInitialMessage() {
        let expected = "{\"type\":\"mse\",\"value\":\"avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0\"}"
        #expect(MSEClient.mseCodecs == "avc1.640029,avc1.64002A,avc1.640033,hvc1.1.6.L153.B0")
        #expect(MSEClient.initialMessage == expected)
        #expect(!MSEClient.initialMessage.contains("webrtc"))
        #expect(MSEClient.defaultMaximumMessageSize >= 64 * 1024 * 1024)
        #expect(MSEClient.defaultStallTimeout == .seconds(2))
    }

    @Test("exponential back-off schedule is 0.25, 0.5, 1.0, then 2.0 s")
    func backoffSchedule() {
        #expect(MSEClient.backoffSchedule == [0.25, 0.5, 1.0, 2.0])
        #expect(MSEClient.backoffDelay(attempt: 0) == .milliseconds(250))
        #expect(MSEClient.backoffDelay(attempt: 1) == .milliseconds(500))
        #expect(MSEClient.backoffDelay(attempt: 2) == .seconds(1))
        #expect(MSEClient.backoffDelay(attempt: 3) == .seconds(2))
        #expect(MSEClient.backoffDelay(attempt: 10) == .seconds(2))
    }

    @Test("close code classification for 1008, 4401, 4403, 1000, and abnormal close")
    func closeCodeClassification() {
        #expect(MSEClient.classifyClose(code: 4401) == .authRequired)
        #expect(MSEClient.classifyClose(code: 4403) == .forbidden)
        #expect(MSEClient.classifyClose(code: 1008) == .protocolError)
        #expect(MSEClient.classifyClose(code: 1000) == .stopped)
        #expect(MSEClient.classifyClose(code: 1006) == .reconnect)
        #expect(MSEClient.classifyClose(code: nil) == .reconnect)
    }

    @Test("parseServerText handles mse codec header and error messages")
    func parseServerText() {
        let codecMsg = "{\"type\":\"mse\",\"value\":\"video/mp4; codecs=\\\"avc1.640029\\\"\"}"
        #expect(MSEClient.parseServerText(codecMsg) == .connected(codecHeader: "video/mp4; codecs=\"avc1.640029\""))

        let errMsg = "{\"type\":\"error\",\"value\":\"stream not found\"}"
        #expect(MSEClient.parseServerText(errMsg) == .serverError("stream not found"))
    }

    @Test("sends exact MSE initial message and delivers 250 KB and 20 MB binary fragments intact")
    func deliversLargeFragments() async {
        let frag250KB = Data(repeating: 0x42, count: 250 * 1024)
        let frag20MB = Data(repeating: 0x7E, count: 20 * 1024 * 1024)
        let session = FakeMSESession(incoming: [
            .text("{\"type\":\"mse\",\"value\":\"video/mp4; codecs=\\\"avc1.640029\\\"\"}"),
            .binary(frag250KB),
            .binary(frag20MB),
            .closed(code: 1000, reason: "done"),
        ])

        let conn = VerifiedConnection(
            port: 18999,
            secret: Self.testSecret,
            transportFactory: { _, port, options in
                FakeHelloTransport(
                    secret: Self.testSecret,
                    options: options,
                    remote: HelloProof.Endpoint(host: "127.0.0.1", port: String(port)),
                    local: HelloProof.Endpoint(host: "127.0.0.1", port: "50123"),
                    onHello: { _ in }
                )
            }
        )

        let client = MSEClient(
            connection: conn,
            config: MSEClientConfig(streamName: "c1_sub"),
            opener: { _, path, _ in
                #expect(path == "/ws?src=c1_sub")
                return session
            }
        )

        var received: [Data] = []
        var sawConnected = false
        for await event in client.events() {
            switch event {
            case .connected:
                sawConnected = true
            case let .fragment(d):
                received.append(d)
            case .closed(code: 1000, action: .stopped):
                break
            default:
                break
            }
        }

        let sent = await session.recordedTexts()
        #expect(sent == [MSEClient.initialMessage])
        #expect(sawConnected)
        #expect(received.count == 2)
        #expect(received[0].count == 250 * 1024)
        #expect(received[1].count == 20 * 1024 * 1024)
        #expect(received[0] == frag250KB)
        #expect(received[1] == frag20MB)
    }

    @Test("2 s stall watchdog triggers .stalled and reconnects with a fresh hello each time (AC-029)")
    func stallWatchdogAndFreshHelloOnReconnect() async {
        let counter = CounterBox()
        let attemptBox = CounterBox()

        let conn = VerifiedConnection(
            port: 18998,
            secret: Self.testSecret,
            transportFactory: { _, port, options in
                FakeHelloTransport(
                    secret: Self.testSecret,
                    options: options,
                    remote: HelloProof.Endpoint(host: "127.0.0.1", port: String(port)),
                    local: HelloProof.Endpoint(host: "127.0.0.1", port: "50444"),
                    onHello: { nonce in
                        Task { await counter.recordNonce(nonce) }
                    }
                )
            }
        )

        let client = MSEClient(
            connection: conn,
            config: MSEClientConfig(streamName: "t1_sub", stallTimeout: .milliseconds(80), startupTimeout: .milliseconds(80)),
            opener: { c, _, _ in
                _ = try await c.verifyForRequest(purpose: .ws)
                let idx = await attemptBox.count
                await attemptBox.recordNonce("attempt-\(idx)")
                if idx == 0 {
                    // Stall longer than stallTimeout
                    return FakeMSESession(incoming: [], delayBeforeNext: .seconds(5))
                }
                return FakeMSESession(incoming: [.closed(code: 1000, reason: "ok")])
            },
            sleeper: { d in
                await counter.recordSleep(d)
            }
        )

        var sawStalled = false
        var reconnectDelays: [Duration] = []
        for await event in client.events() {
            switch event {
            case .stalled:
                sawStalled = true
            case let .reconnecting(_, delay):
                reconnectDelays.append(delay)
            default:
                break
            }
        }

        let helloCount = await counter.count
        let nonces = await counter.nonces
        #expect(sawStalled)
        #expect(reconnectDelays == [.milliseconds(250)])
        #expect(helloCount == 2)
        #expect(Set(nonces).count == 2)
    }

    @Test("relay with mismatched endpoint fails hello and emits .failed without opening session (AC-026)")
    func relayRefusedBeforeSessionOpen() async {
        let openerCalls = CounterBox()
        let conn = VerifiedConnection(
            port: 18997,
            secret: Self.testSecret,
            transportFactory: { _, port, options in
                FakeHelloTransport(
                    secret: Self.testSecret,
                    options: options,
                    remote: HelloProof.Endpoint(host: "127.0.0.1", port: String(port)),
                    local: HelloProof.Endpoint(host: "127.0.0.1", port: "50222"),
                    spoofLocalEndpoint: true,
                    onHello: { _ in }
                )
            }
        )

        let client = MSEClient(
            connection: conn,
            config: MSEClientConfig(streamName: "t1_sub"),
            opener: { c, _, _ in
                _ = try await c.verifyForRequest(purpose: .ws)
                await openerCalls.recordNonce("opened")
                return FakeMSESession(incoming: [])
            }
        )

        var sawFailed = false
        for await event in client.events() {
            if case .failed = event {
                sawFailed = true
            }
        }

        #expect(sawFailed)
        let opened = await openerCalls.count
        #expect(opened == 0)
    }
}
