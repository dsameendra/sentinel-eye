// U-92 M100 survivor tests:
// - M6: non-loopback host rejected before ownership check and transportFactory
// - M8: non-loopback or mismatched-port remoteEndpoint rejected even with matching v2 proof
// - M10: hello JSON "purpose" mismatch rejected even when v2 proof matches requested purpose
// - M11: verifyForRequest(purpose: .ws) after .http opens a fresh transport and sends p=ws hello

import Foundation
import Testing

@testable import SentinelCore

// MARK: - Helpers

private func m100ParseHelloQuery(from rawRequest: String) -> (nonce: String, purpose: String)? {
    guard let firstLine = rawRequest.split(separator: "\r\n").first else { return nil }
    let parts = firstLine.split(separator: " ")
    guard parts.count >= 2, parts[0] == "GET" else { return nil }
    let target = String(parts[1])
    guard let comps = URLComponents(string: "http://127.0.0.1" + target),
          comps.path == "/api/app/hello"
    else { return nil }
    let items = comps.queryItems ?? []
    guard let n = items.first(where: { $0.name == "n" })?.value,
          let p = items.first(where: { $0.name == "p" })?.value
    else { return nil }
    return (n, p)
}

private func m100HTTPResponse(status: Int = 200, reason: String = "OK", body: String) -> Data {
    let raw = "HTTP/1.1 \(status) \(reason)\r\n"
        + "Content-Type: application/json\r\n"
        + "Cache-Control: no-store\r\n"
        + "Content-Length: \(body.utf8.count)\r\n"
        + "\r\n"
        + body
    return Data(raw.utf8)
}

private func m100HelloResponse(
    secret: AppSecret,
    nonce: String,
    proofPurpose: HelloProof.Purpose,
    jsonPurpose: String,
    server: HelloProof.Endpoint,
    client: HelloProof.Endpoint
) -> Data {
    let proof = (try? HelloProof.compute(
        secret: secret,
        nonce: nonce,
        purpose: proofPurpose,
        server: server,
        client: client
    )) ?? ""
    let body = "{\"proof\":\"\(proof)\",\"purpose\":\"\(jsonPurpose)\"}"
    return m100HTTPResponse(body: body)
}

private final class M100CountingProcessTable: ProcessTableProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let records: [ListenerOwnerRecord]
    private var _callCount = 0

    init(records: [ListenerOwnerRecord]) {
        self.records = records
    }

    var callCount: Int {
        lock.withLock { _callCount }
    }

    func tcpListeners(onPort port: UInt16) throws -> [ListenerOwnerRecord] {
        lock.withLock { _callCount += 1 }
        return records
    }
}

private final class M100FakeTransport: LoopbackTransport, @unchecked Sendable {
    typealias Responder = @Sendable (_ rawRequest: String) -> Data

    private let lock = NSLock()
    let options: LoopbackTransportOptions
    let remoteEndpoint: HelloProof.Endpoint?
    let localEndpoint: HelloProof.Endpoint?
    private var _state: LoopbackTransportState = .setup
    private var _sent: [String] = []
    private var _responses: [Data] = []
    private var _closed = false
    private let responder: Responder

    init(
        options: LoopbackTransportOptions,
        remoteEndpoint: HelloProof.Endpoint?,
        localEndpoint: HelloProof.Endpoint?,
        responder: @escaping Responder
    ) {
        self.options = options
        self.remoteEndpoint = remoteEndpoint
        self.localEndpoint = localEndpoint
        self.responder = responder
    }

    var state: LoopbackTransportState {
        lock.withLock { _state }
    }

    var sentStrings: [String] {
        lock.withLock { _sent }
    }

    var isClosed: Bool {
        lock.withLock { _closed }
    }

    func start() async throws {
        lock.withLock { _state = .ready }
    }

    func send(_ data: Data) async throws {
        let isReady = lock.withLock { _state == .ready }
        guard isReady else {
            throw VerifiedConnectionError.invalidRequest("write before .ready")
        }
        let raw = String(decoding: data, as: UTF8.self)
        let response = responder(raw)
        lock.withLock {
            _sent.append(raw)
            _responses.append(response)
        }
    }

    func receive(maximumLength: Int) async throws -> Data {
        if let next = lock.withLock({ _responses.isEmpty ? nil : _responses.removeFirst() }) {
            return next
        }
        throw VerifiedConnectionError.connectionClosed
    }

    func close() async {
        lock.withLock {
            _closed = true
            _state = .cancelled
        }
    }
}

private final class M100TransportRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _transports: [M100FakeTransport] = []

    var transports: [M100FakeTransport] {
        lock.withLock { _transports }
    }

    func add(_ transport: M100FakeTransport) {
        lock.withLock { _transports.append(transport) }
    }
}

// MARK: - Tests

@Suite("VerifiedConnectionM100")
struct VerifiedConnectionM100Tests {
    private let port: UInt16 = 18007
    private let loopbackServer = HelloProof.Endpoint(host: "127.0.0.1", port: 18007)
    private let loopbackClient = HelloProof.Endpoint(host: "127.0.0.1", port: 51234)

    private var expectedErrorText: String {
        "This isn't the Sentinel Eye video engine on port \(port)"
    }

    @Test("M6: non-loopback host rejects before ownership check and transportFactory")
    func nonLoopbackHostRejectsBeforeFactoryAndOwnership() async {
        let secret = AppSecret.generate()
        let owner = ProcessIdentity(pid: 4242, startTime: Date(timeIntervalSince1970: 1_700_000_000))
        let table = M100CountingProcessTable(records: [.owned(owner)])
        let ownership = ListenerOwnership(provider: table)
        let recorder = M100TransportRecorder()

        let conn = VerifiedConnection(
            host: "203.0.113.10",
            port: port,
            secret: secret,
            expectedOwner: owner,
            ownership: ownership,
            transportFactory: { _, _, opts in
                let t = M100FakeTransport(
                    options: opts,
                    remoteEndpoint: HelloProof.Endpoint(host: "203.0.113.10", port: 18007),
                    localEndpoint: self.loopbackClient
                ) { _ in Data() }
                recorder.add(t)
                return t
            }
        )

        do {
            _ = try await conn.verifyForRequest(purpose: .http)
            Issue.record("expected non-loopback host to be rejected")
        } catch let err as VerifiedConnectionError {
            #expect(err.description == expectedErrorText)
        } catch {
            Issue.record("unexpected error type: \(error)")
        }

        #expect(recorder.transports.count == 0)
        #expect(table.callCount == 0)
    }

    @Test("M8: remoteEndpoint non-loopback or mismatched port rejects even with valid v2 proof")
    func mismatchedRemoteEndpointRejectsEvenWithValidProof() async {
        let secret = AppSecret.generate()
        let badRemotes: [(String, HelloProof.Endpoint)] = [
            ("non-loopback host", HelloProof.Endpoint(host: "203.0.113.10", port: Int(port))),
            ("mismatched port", HelloProof.Endpoint(host: "127.0.0.1", port: 19999)),
        ]

        for (label, remote) in badRemotes {
            let recorder = M100TransportRecorder()
            let conn = VerifiedConnection(
                host: "127.0.0.1",
                port: port,
                secret: secret,
                transportFactory: { _, _, opts in
                    let t = M100FakeTransport(
                        options: opts,
                        remoteEndpoint: remote,
                        localEndpoint: self.loopbackClient
                    ) { raw in
                        guard let (n, p) = m100ParseHelloQuery(from: raw),
                              let purpose = HelloProof.Purpose(rawValue: p)
                        else { return Data() }
                        // Compute a valid v2 proof matching the mismatched remote endpoint.
                        return m100HelloResponse(
                            secret: secret,
                            nonce: n,
                            proofPurpose: purpose,
                            jsonPurpose: purpose.rawValue,
                            server: remote,
                            client: self.loopbackClient
                        )
                    }
                    recorder.add(t)
                    return t
                }
            )

            do {
                _ = try await conn.verifyForRequest(purpose: .http)
                Issue.record("case '\(label)' unexpectedly succeeded")
            } catch let err as VerifiedConnectionError {
                #expect(err.description == expectedErrorText, "case '\(label)' error mismatch: \(err.description)")
            } catch {
                Issue.record("case '\(label)' threw unexpected error type: \(error)")
            }

            #expect(recorder.transports.count == 1, "case '\(label)' should have opened one transport")
            #expect(recorder.transports[0].isClosed, "case '\(label)' should close the rejected transport")
        }
    }

    @Test("M10: JSON purpose mismatch rejects even when v2 proof matches requested purpose")
    func jsonPurposeMismatchRejectsEvenWithValidProof() async {
        let secret = AppSecret.generate()
        let cases: [(requested: HelloProof.Purpose, jsonPurpose: String)] = [
            (.http, "ws"),
            (.ws, "http"),
        ]

        for testCase in cases {
            let recorder = M100TransportRecorder()
            let conn = VerifiedConnection(
                host: "127.0.0.1",
                port: port,
                secret: secret,
                transportFactory: { _, _, opts in
                    let t = M100FakeTransport(
                        options: opts,
                        remoteEndpoint: self.loopbackServer,
                        localEndpoint: self.loopbackClient
                    ) { raw in
                        guard let (n, p) = m100ParseHelloQuery(from: raw),
                              let requestedPurpose = HelloProof.Purpose(rawValue: p)
                        else { return Data() }
                        // Proof is valid for the requested purpose so HelloProof.verify alone succeeds.
                        return m100HelloResponse(
                            secret: secret,
                            nonce: n,
                            proofPurpose: requestedPurpose,
                            jsonPurpose: testCase.jsonPurpose,
                            server: self.loopbackServer,
                            client: self.loopbackClient
                        )
                    }
                    recorder.add(t)
                    return t
                }
            )

            do {
                _ = try await conn.verifyForRequest(purpose: testCase.requested)
                Issue.record("expected purpose mismatch (\(testCase.requested.rawValue) vs \(testCase.jsonPurpose)) to fail")
            } catch let err as VerifiedConnectionError {
                #expect(err.description == expectedErrorText)
            } catch {
                Issue.record("unexpected error type: \(error)")
            }

            #expect(recorder.transports.count == 1)
            #expect(recorder.transports[0].isClosed)
        }
    }

    @Test("M11: verifyForRequest(purpose: .ws) after .http opens fresh transport and sends p=ws hello")
    func wsVerifyAfterHttpOpensFreshTransport() async throws {
        let secret = AppSecret.generate()
        let recorder = M100TransportRecorder()
        let conn = VerifiedConnection(
            host: "127.0.0.1",
            port: port,
            secret: secret,
            transportFactory: { _, _, opts in
                let t = M100FakeTransport(
                    options: opts,
                    remoteEndpoint: self.loopbackServer,
                    localEndpoint: self.loopbackClient
                ) { raw in
                    guard let (n, p) = m100ParseHelloQuery(from: raw),
                          let purpose = HelloProof.Purpose(rawValue: p)
                    else { return Data() }
                    return m100HelloResponse(
                        secret: secret,
                        nonce: n,
                        proofPurpose: purpose,
                        jsonPurpose: purpose.rawValue,
                        server: self.loopbackServer,
                        client: self.loopbackClient
                    )
                }
                recorder.add(t)
                return t
            }
        )

        let httpTransport = try await conn.verifyForRequest(purpose: .http)
        #expect(recorder.transports.count == 1)
        let firstHello = m100ParseHelloQuery(from: recorder.transports[0].sentStrings[0])
        #expect(firstHello?.purpose == "http")

        let wsTransport = try await conn.verifyForRequest(purpose: .ws)
        #expect(recorder.transports.count == 2)
        #expect(wsTransport !== httpTransport)

        let secondHello = m100ParseHelloQuery(from: recorder.transports[1].sentStrings[0])
        #expect(secondHello?.purpose == "ws")
        #expect(firstHello?.nonce != nil && secondHello?.nonce != nil && firstHello?.nonce != secondHello?.nonce)
    }
}
