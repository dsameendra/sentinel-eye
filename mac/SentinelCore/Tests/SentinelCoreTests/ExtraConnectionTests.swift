// Thumbnails and downloads open their own connections, each with its own short hello, and a download may then run for
// a very long time. A busy engine must not look like a stranger, a silent one must not hang a save, and a damaged
// download must not cost the user the file it was to replace.

import Foundation
import Testing
@testable import SentinelCore

/// One connection to a scripted server: a hello, then one answer, sent in pieces.
private final class ScriptedConnection: LoopbackTransport, @unchecked Sendable {
    struct Script: Sendable {
        var helloDelay: Duration = .zero
        var rightProof = true
        /// The answer to the request after the hello; after the last piece the server says nothing more.
        var pieces: [Data] = []
        var pieceDelay: Duration = .zero
    }

    let options: LoopbackTransportOptions
    private let script: Script
    private let secret: AppSecret
    private let lock = NSLock()
    private var inbox = Data()
    private var pieces: [Data] = []
    private var sends = 0
    private var ready = false

    init(options: LoopbackTransportOptions, script: Script, secret: AppSecret) {
        self.options = options
        self.script = script
        self.secret = secret
    }

    var state: LoopbackTransportState { lock.withLock { ready ? .ready : .cancelled } }
    var localEndpoint: HelloProof.Endpoint? { .init(host: "127.0.0.1", port: 50_000) }
    var remoteEndpoint: HelloProof.Endpoint? { .init(host: "127.0.0.1", port: 5) }

    func start() async throws { lock.withLock { ready = true } }
    func close() async { lock.withLock { ready = false } }

    func send(_ data: Data) async throws {
        let line = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")[0]
        let first = lock.withLock {
            sends += 1
            if sends > 1 { pieces = script.pieces }
            return sends == 1
        }
        guard first else { return }
        let target = String(line.split(separator: " ")[1])
        let nonce = URLComponents(string: target)?.queryItems?.first { $0.name == "n" }?.value ?? ""
        let proof = try HelloProof.compute(
            secret: script.rightProof ? secret : AppSecret.generate(), nonce: nonce, purpose: .http,
            server: remoteEndpoint!, client: localEndpoint!
        )
        let body = #"{"proof":"\#(proof)","purpose":"http"}"#
        lock.withLock {
            inbox = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
        }
    }

    func receive(maximumLength: Int) async throws -> Data {
        let (helloPending, answering) = lock.withLock { (sends == 1 && !inbox.isEmpty, sends > 1) }
        if helloPending { try await Task.sleep(for: script.helloDelay) }
        if answering, lock.withLock({ inbox.isEmpty }) {
            try await Task.sleep(for: script.pieceDelay)
            let next = lock.withLock { pieces.isEmpty ? nil : pieces.removeFirst() }
            guard let next else {
                try await Task.sleep(for: .seconds(60))
                return Data()
            }
            lock.withLock { inbox = next }
        }
        return lock.withLock {
            let chunk = Data(inbox.prefix(maximumLength))
            inbox.removeFirst(chunk.count)
            return chunk
        }
    }
}

private final class Server: @unchecked Sendable {
    let secret = AppSecret.generate()
    private let lock = NSLock()
    private var scripts: [ScriptedConnection.Script]
    private var count = 0

    /// Each new connection takes the next script; the last one repeats.
    init(_ scripts: ScriptedConnection.Script...) { self.scripts = scripts }

    var connections: Int { lock.withLock { count } }

    func connection(helloTimeout: Duration = .milliseconds(150)) -> VerifiedConnection {
        VerifiedConnection(port: 5, secret: secret, helloTimeout: helloTimeout, transportFactory: { _, _, options in
            let script = self.lock.withLock {
                self.count += 1
                return self.scripts.count > 1 ? self.scripts.removeFirst() : self.scripts[0]
            }
            return ScriptedConnection(options: options, script: script, secret: self.secret)
        })
    }
}

private func answer(_ body: String, length: Int? = nil) -> Data {
    Data("HTTP/1.1 200 OK\r\nContent-Length: \(length ?? body.utf8.count)\r\n\r\n\(body)".utf8)
}

private func scratchDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("extra-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite("Extra connections", .timeLimit(.minutes(1)))
struct ExtraConnectionTests {
    private let request = LoopbackHTTPRequest(path: "/api/export/x/download")

    @Test("a hello that comes too late is asked again on a new connection")
    func delayedHelloIsRetried() async throws {
        let server = Server(.init(helloDelay: .seconds(5)), .init(pieces: [answer("ok")]))
        let response = try await LoopbackHTTP(connection: server.connection()).sendOnOwnConnection(request)
        #expect(response.body == Data("ok".utf8))
        #expect(server.connections == 2)
    }

    @Test("a server that stays silent is unanswered after three hellos")
    func silenceStaysUnanswered() async {
        let server = Server(.init(helloDelay: .seconds(5)))
        let error = await #expect(throws: VerifiedConnectionError.self) {
            _ = try await LoopbackHTTP(connection: server.connection()).sendOnOwnConnection(request)
        }
        guard case .unanswered = error else { Issue.record("got \(String(describing: error))"); return }
        #expect(server.connections == 3)
    }

    @Test("a wrong proof is refused at once")
    func wrongProofIsNotRetried() async {
        let server = Server(.init(rightProof: false))
        let error = await #expect(throws: VerifiedConnectionError.self) {
            _ = try await LoopbackHTTP(connection: server.connection()).sendOnOwnConnection(request)
        }
        guard case .unverified = error else { Issue.record("got \(String(describing: error))"); return }
        #expect(server.connections == 1)
    }

    @Test("a download whose server goes quiet ends")
    func quietDownloadTimesOut() async throws {
        let folder = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try DownloadFile(folder.appendingPathComponent("part"))
        let server = Server(.init(pieces: [answer("abcd", length: 10)]))
        let http = LoopbackHTTP(connection: server.connection())
        await #expect(throws: VerifiedConnectionError.timeout) {
            _ = try await http.download(request, cookie: nil, to: file, idleTimeout: .milliseconds(200))
        }
    }

    @Test("a slow download that keeps moving outlasts the idle limit")
    func slowDownloadCompletes() async throws {
        let folder = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try DownloadFile(folder.appendingPathComponent("part"))
        let pieces = [answer("a", length: 8)] + "bcdefgh".map { Data(String($0).utf8) }
        let server = Server(.init(pieces: pieces, pieceDelay: .milliseconds(100)))
        let response = try await LoopbackHTTP(connection: server.connection())
            .download(request, cookie: nil, to: file, idleTimeout: .milliseconds(600))
        #expect(response.status == 200)
        #expect(try file.finish().byteCount == 8)
    }

    @Test("a download that doesn't read back leaves the file it was to replace")
    func damagedDownloadKeepsTheOldFile() async throws {
        let folder = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("evidence.zip")
        try Data("the old export".utf8).write(to: destination)
        let server = Server(.init(pieces: [answer("the new export")]))
        let downloader = ExportDownloader(
            client: SentinelCoreAPIClient(connection: server.connection()), cookie: nil,
            // The disk damages the copy, then the real check runs.
            verify: { url, digest in
                try Data("damaged".utf8).write(to: url)
                return try ExportIntegrity.matches(fileAt: url, sha256: digest)
            }
        )

        await #expect(throws: CocoaError.self) {
            _ = try await downloader.download(jobID: "x", to: destination)
        }
        #expect(try Data(contentsOf: destination) == Data("the old export".utf8))
    }
}
