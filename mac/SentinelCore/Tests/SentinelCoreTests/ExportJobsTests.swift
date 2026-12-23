// U-50: fail-first tests for the Exports tray, signing key, save/reveal/drag and integrity check
// (AC-511..AC-514, F-100..F-104, M-027, M-040, M-041). Wording vectors are those of tools/test_exportjobs.mjs.
// ExportIntegrity is a MUTATION-100 helper.
//
// Public API these tests require (mac/SentinelCore/Sources/SentinelCore/Exports/**):
//
//   public struct ExportJobDTO: Decodable, Equatable, Sendable, Identifiable {
//       // id, state, cameras, start_utc, end_utc, package, operator, position, percent, progress, error,
//       // size_bytes, created_utc, expires_utc; all but id and state optional
//       public let id: String, state: String, cameras: [String]?, operatorName: String?
//   }
//   public enum ExportJobsText {
//       public static let activeStates: Set<String>, footer: String, empty: String
//       public static func camerasText(_ job: ExportJobDTO) -> String
//       public static func rangeText(_ job: ExportJobDTO, offsetMinutes: Int?) -> String
//       public static func sizeText(_ bytes: Int?) -> String
//       public static func statusText(_ job: ExportJobDTO, now: Date) -> String
//       public static func sorted(_ jobs: [ExportJobDTO]) -> [ExportJobDTO]
//   }
//   public enum ExportJobAction: Equatable, Sendable { case download, cancel }
//   public enum ExportTray {
//       public static func isButtonVisible(_ jobs: [ExportJobDTO]) -> Bool
//       public static func inProgressCount(_ jobs: [ExportJobDTO]) -> Int
//       public static func action(for job: ExportJobDTO, now: Date) -> ExportJobAction?
//       public static func isDraggable(_ job: ExportJobDTO, now: Date) -> Bool
//       public static func pollInterval(_ jobs: [ExportJobDTO], windowVisible: Bool) -> Duration?
//       public static func cancelFailureMessage(_ error: APIError) -> String
//   }
//   public struct ExportNotice: Equatable, Sendable { public let message: String, isFailure: Bool, downloadJobID: String? }
//   public struct ExportAnnouncer: Sendable { public init(); public mutating func update(_ jobs: [ExportJobDTO]) -> [ExportNotice] }
//   public struct SigningKeyDTO: Decodable, Equatable, Sendable { public let publicKeyHex: String, fingerprint: String }
//   public enum SigningKeyText {
//       public static let copied: String
//       public static func lines(_ fingerprint: String) -> [String]
//       public static func placement(for principal: AppPrincipal) -> SettingsTab?
//   }
//   public enum ExportReveal: Equatable, Sendable { case available(URL), unavailable(String) }
//   public enum ExportSave {
//       public static func suggestedFileName(headers: [String: String], jobID: String, package: String?) -> String
//       public static func reveal(savedFile: URL?, internalExportsDirectory: URL?, fileExists: (URL) -> Bool) -> ExportReveal
//   }
//   public struct ExportDownload: Equatable, Sendable { public let byteCount: Int, sha256: String, suggestedFileName: String }
//   public struct ExportDownloader: Sendable {
//       public init(client: SentinelCoreAPIClient, cookie: String?)
//       // Streams GET /api/export/{id}/download into `destination` (atomically; no 64 MiB ceiling).
//       public func download(jobID: String, to destination: URL) async throws -> ExportDownload
//   }
//   public enum ExportIntegrity {
//       public static func sha256Hex(of data: Data) -> String
//       public static func sha256Hex(ofFileAt url: URL) throws -> String
//       public static func matches(fileAt url: URL, sha256 expected: String) throws -> Bool
//       public static func filesAreIdentical(_ first: URL, _ second: URL) throws -> Bool
//   }

import CryptoKit
import Foundation
import Testing
@testable import SentinelCore

private func iso(_ string: String) -> Date { TimeFormat.parseISO8601(string)! }

private let now = iso("2026-11-15T10:00:00Z")

/// A job as GET /api/export sends it; the defaults are those of tools/test_exportjobs.mjs.
private func job(_ overrides: [String: Any?] = [:]) -> ExportJobDTO {
    var fields: [String: Any?] = [
        "id": "a1", "state": "queued", "cameras": ["Gate"], "start_utc": "2026-11-14T15:35:10+00:00",
        "end_utc": "2026-11-14T15:37:40+00:00", "package": "signed",
    ]
    for (key, value) in overrides { fields.updateValue(value, forKey: key) }
    let object = fields.compactMapValues { $0 }
    return try! JSONDecoder().decode(ExportJobDTO.self, from: JSONSerialization.data(withJSONObject: object))
}

// MARK: - Wording (tools/test_exportjobs.mjs)

@Suite("ExportJobs wording")
struct ExportJobsTextTests {
    @Test("queued, running and cancelling are the active states")
    func active() {
        #expect(ExportJobsText.activeStates == ["queued", "running", "cancelling"])
    }

    @Test("cameras")
    func cameras() {
        #expect(ExportJobsText.camerasText(job()) == "Gate")
        #expect(ExportJobsText.camerasText(job(["cameras": ["Gate", "Road"]])) == "Gate, Road")
        #expect(ExportJobsText.camerasText(job(["cameras": ["Gate", "Road", "Yard", "Back"]])) == "Gate, Road +2")
        #expect(ExportJobsText.camerasText(job(["cameras": nil])) == "Export")
        #expect(ExportJobsText.camerasText(job(["cameras": [String]()])) == "Export")
    }

    @Test("range in the recorder's clock")
    func range() {
        #expect(ExportJobsText.rangeText(job(), offsetMinutes: 330) == "14 Nov 21:05:10 – 21:07:40")
        #expect(ExportJobsText.rangeText(job(), offsetMinutes: 0) == "14 Nov 15:35:10 – 15:37:40")
        let midnight = job(["start_utc": "2026-11-14T18:25:00Z", "end_utc": "2026-11-14T18:35:00Z"])
        #expect(ExportJobsText.rangeText(midnight, offsetMinutes: 330) == "14 Nov 23:55:00 – 15 Nov 00:05:00")
        #expect(ExportJobsText.rangeText(job(["start_utc": "x"]), offsetMinutes: 0) == "")
    }

    @Test("an unknown recorder offset waits; the Mac's clock is never used (AC-232)")
    func rangeUnknownOffset() {
        #expect(ExportJobsText.rangeText(job(), offsetMinutes: nil) == TimeFormat.waitingPlaceholder)
    }

    @Test("sizes")
    func sizes() {
        #expect(ExportJobsText.sizeText(2048) == "2 KB")
        #expect(ExportJobsText.sizeText(100) == "1 KB")
        #expect(ExportJobsText.sizeText(5_767_168) == "5.5 MB")
        #expect(ExportJobsText.sizeText(250 * 1_048_576) == "250 MB")
        #expect(ExportJobsText.sizeText(2_684_354_560) == "2.5 GB")
        #expect(ExportJobsText.sizeText(nil) == "")
        #expect(ExportJobsText.sizeText(0) == "")
    }

    @Test("status line")
    func status() {
        func text(_ overrides: [String: Any?]) -> String { ExportJobsText.statusText(job(overrides), now: now) }
        #expect(text(["position": 1]) == "Waiting — next in line")
        #expect(text(["position": 3]) == "Waiting — 2 ahead of it")
        #expect(text(["state": "running", "percent": 42, "progress": "0/2 cameras — exporting Gate"])
            == "42% · 0/2 cameras — exporting Gate")
        #expect(text(["state": "running", "progress": ""]) == "Exporting")
        #expect(text(["state": "cancelling"]) == "Cancelling…")
        #expect(text(["state": "cancelled"]) == "Cancelled")
        #expect(text(["state": "error", "error": "RuntimeError: The recorder stopped sending video"])
            == "RuntimeError: The recorder stopped sending video")
        #expect(text(["state": "error"]) == "Failed")
        #expect(text(["state": "interrupted", "error": "The server restarted before this export finished — export it again"])
            == "The server restarted before this export finished — export it again")
    }

    @Test("done: package, size and time left")
    func statusDone() {
        func text(_ overrides: [String: Any?]) -> String { ExportJobsText.statusText(job(overrides), now: now) }
        #expect(text(["state": "done", "size_bytes": 12 * 1_048_576, "expires_utc": "2026-11-15T11:30:00Z"])
            == "Signed package · 12 MB · kept 2 h more")
        #expect(text(["state": "done", "package": "plain", "size_bytes": 1_048_576, "expires_utc": "2026-11-15T10:20:00Z"])
            == "Clip · 1.0 MB · kept 20 min more")
        #expect(text(["state": "done", "expires_utc": "2026-11-15T09:00:00Z"]).hasSuffix("expired"))
    }

    @Test("running first, then the queue in order, then finished newest first")
    func order() {
        let jobs = [
            job(["id": "done-old", "state": "done", "created_utc": "2026-11-15T08:00:00Z"]),
            job(["id": "q2", "position": 2, "created_utc": "2026-11-15T09:50:00Z"]),
            job(["id": "err-new", "state": "error", "created_utc": "2026-11-15T09:00:00Z"]),
            job(["id": "q1", "position": 1, "created_utc": "2026-11-15T09:40:00Z"]),
            job(["id": "run", "state": "running", "created_utc": "2026-11-15T09:30:00Z"]),
        ]
        #expect(ExportJobsText.sorted(jobs).map(\.id) == ["run", "q1", "q2", "err-new", "done-old"])
    }

    @Test("footer and empty text")
    func copy() {
        #expect(ExportJobsText.footer == "Exports run one at a time and are kept for 2 hours.")
        #expect(ExportJobsText.empty == "No exports yet. Make one from Playback.")
    }

    @Test("the operator's name comes from the server's key")
    func operatorName() {
        #expect(job(["operator": "opal"]).operatorName == "opal")
        #expect(job().operatorName == nil)
    }
}

// MARK: - Tray behaviour (AC-511, F-100..F-102, exportsTray.js:15-65,576-597)

@Suite("ExportJobs tray")
struct ExportJobsTrayTests {
    private let later = "2026-11-15T11:00:00Z"

    @Test("button hidden with no jobs; badge counts the ones in progress")
    func button() {
        #expect(!ExportTray.isButtonVisible([]))
        let jobs = [job(["state": "done"]), job(["state": "running"]), job(), job(["state": "cancelling"]), job(["state": "error"])]
        #expect(ExportTray.isButtonVisible([jobs[0]]))
        #expect(ExportTray.inProgressCount(jobs) == 3)
        #expect(ExportTray.inProgressCount([jobs[0]]) == 0)
    }

    @Test("Download only when done and unexpired; Cancel only queued or running")
    func actions() {
        func action(_ overrides: [String: Any?]) -> ExportJobAction? { ExportTray.action(for: job(overrides), now: now) }
        #expect(action(["state": "done", "expires_utc": later]) == .download)
        #expect(action(["state": "done", "expires_utc": "2026-11-15T10:00:00Z"]) == nil)
        #expect(action(["state": "done", "expires_utc": "2026-11-15T09:00:00Z"]) == nil)
        #expect(action(["state": "done"]) == nil)
        #expect(action(["state": "queued"]) == .cancel)
        #expect(action(["state": "running"]) == .cancel)
        #expect(action(["state": "cancelling"]) == nil)
        #expect(action(["state": "cancelled"]) == nil)
        #expect(action(["state": "error", "expires_utc": later]) == nil)
        #expect(action(["state": "interrupted"]) == nil)
    }

    @Test("only a finished, unexpired row can be dragged")
    func drag() {
        #expect(ExportTray.isDraggable(job(["state": "done", "expires_utc": later]), now: now))
        #expect(!ExportTray.isDraggable(job(["state": "done", "expires_utc": "2026-11-15T09:00:00Z"]), now: now))
        #expect(!ExportTray.isDraggable(job(["state": "running", "expires_utc": later]), now: now))
    }

    @Test("poll every 2 s while active, else 30 s, not at all while hidden")
    func polling() {
        #expect(ExportTray.pollInterval([job(["state": "done"]), job(["state": "running"])], windowVisible: true) == .seconds(2))
        #expect(ExportTray.pollInterval([job()], windowVisible: true) == .seconds(2))
        #expect(ExportTray.pollInterval([job(["state": "cancelling"])], windowVisible: true) == .seconds(2))
        #expect(ExportTray.pollInterval([job(["state": "done"])], windowVisible: true) == .seconds(30))
        #expect(ExportTray.pollInterval([], windowVisible: true) == .seconds(30))
        #expect(ExportTray.pollInterval([job(["state": "running"])], windowVisible: false) == nil)
        #expect(ExportTray.pollInterval([], windowVisible: false) == nil)
    }

    @Test("cancel failures show the server's message")
    func cancelFailures() {
        let finished = "That export has already finished (done)"
        #expect(ExportTray.cancelFailureMessage(.httpError(status: 409, code: nil, detail: finished)) == finished)
        #expect(ExportTray.cancelFailureMessage(.notFound(detail: "No such export")) == "No such export")
    }

    @Test("the first poll never announces old jobs")
    func firstPoll() {
        var announcer = ExportAnnouncer()
        #expect(announcer.update([job(["state": "done"]), job(["id": "b", "state": "error"])]).isEmpty)
    }

    @Test("Export ready — <what>: once, and clicking downloads it")
    func ready() {
        var announcer = ExportAnnouncer()
        _ = announcer.update([job(["cameras": ["Gate", "Road", "Yard"]])])
        #expect(announcer.update([job(["state": "running", "cameras": ["Gate", "Road", "Yard"]])]).isEmpty)
        let done = job(["state": "done", "cameras": ["Gate", "Road", "Yard"]])
        #expect(announcer.update([done]) == [ExportNotice(message: "Export ready — Gate, Road +1", isFailure: false, downloadJobID: "a1")])
        #expect(announcer.update([done]).isEmpty)
    }

    @Test("Export failed — <what>; cancelled and interrupted are silent")
    func failed() {
        var announcer = ExportAnnouncer()
        _ = announcer.update([
            job(["state": "running"]), job(["id": "c", "state": "cancelling"]), job(["id": "i", "state": "running"]),
        ])
        let notices = announcer.update([
            job(["state": "error"]), job(["id": "c", "state": "cancelled"]), job(["id": "i", "state": "interrupted"]),
            job(["id": "new", "state": "done"]),
        ])
        #expect(notices == [ExportNotice(message: "Export failed — Gate", isFailure: true, downloadJobID: nil)])
    }
}

// MARK: - Signing key (AC-512, F-103)

@Suite("ExportJobs signing key")
struct ExportJobsSigningKeyTests {
    private let fingerprint = "21FE 31DF A154 A261 626B F854 046F D227 1B7B ED4B 6ABE 45AA 5887 7EF4 7F97 21B9"

    @Test("decodes and shows the fingerprint four groups to a line")
    func lines() throws {
        let body = #"{"public_key_hex":"d75a","fingerprint":"\#(fingerprint)"}"#
        let key = try JSONDecoder().decode(SigningKeyDTO.self, from: Data(body.utf8))
        #expect(key.publicKeyHex == "d75a")
        #expect(key.fingerprint == fingerprint)
        #expect(SigningKeyText.lines(fingerprint) == [
            "21FE 31DF A154 A261", "626B F854 046F D227", "1B7B ED4B 6ABE 45AA", "5887 7EF4 7F97 21B9",
        ])
        #expect(SigningKeyText.copied == "Copied")
    }

    @Test("Settings > Status for an admin, This device for an operator, nothing for a viewer")
    func placement() {
        func tab(_ role: UserRole) -> SettingsTab? {
            SigningKeyText.placement(for: AppPrincipal(role: role, sessionKind: .person))
        }
        #expect(tab(.admin) == .status)
        #expect(tab(.operatorRole) == .thisDevice)
        #expect(tab(.viewer) == nil)
    }
}

// MARK: - Save and Show in Finder (AC-514, M-027, M-040)

@Suite("ExportJobs save and reveal")
struct ExportJobsSaveTests {
    private func name(_ disposition: String?, package: String? = "signed") -> String {
        ExportSave.suggestedFileName(
            headers: disposition.map { ["content-disposition": $0] } ?? [:], jobID: "a1b2", package: package
        )
    }

    @Test("the server's file name")
    func serverName() {
        #expect(name(#"attachment; filename="export_a1b2.zip""#) == "export_a1b2.zip")
        #expect(name("attachment; filename*=utf-8''Front%20Gate.zip") == "Front Gate.zip")
        #expect(ExportSave.suggestedFileName(
            headers: ["Content-Disposition": #"attachment; filename="x.zip""#], jobID: "a1b2", package: "signed"
        ) == "x.zip")
    }

    @Test("a name can never leave the folder or hide", arguments: [
        #"attachment; filename="../../.ssh/authorized_keys""#,
        #"attachment; filename="/etc/passwd""#,
        #"attachment; filename="..""#,
        #"attachment; filename="""#,
        "attachment; filename*=utf-8''..%2F..%2Fevil.zip",
        "attachment; filename*=utf-8''.hidden",
    ])
    func hostileNames(disposition: String) {
        let result = name(disposition)
        #expect(!result.isEmpty)
        #expect(!result.contains("/"))
        #expect(!result.hasPrefix("."))
    }

    @Test("without a header a signed package is still a .zip named for its job")
    func fallback() {
        #expect(name(nil).hasSuffix(".zip"))
        #expect(name(nil).contains("a1b2"))
        #expect(name(nil, package: "plain").contains("a1b2"))
    }

    private let saved = URL(fileURLWithPath: "/Users/x/Downloads/export.zip")
    private let internalDir = URL(fileURLWithPath: "/Users/x/Library/Application Support/SentinelEye/exports")

    @Test("Show in Finder: only after saving, only while the file exists")
    func reveal() {
        func state(_ url: URL?, exists: Bool) -> ExportReveal {
            ExportSave.reveal(savedFile: url, internalExportsDirectory: internalDir) { _ in exists }
        }
        #expect(state(nil, exists: true) == .unavailable("Save it first"))
        #expect(state(saved, exists: false) == .unavailable("The file was moved or deleted"))
        #expect(state(saved, exists: true) == .available(saved))
    }

    @Test("the internal exports folder is never revealed")
    func neverTheInternalFolder() {
        func state(_ path: String) -> ExportReveal {
            ExportSave.reveal(savedFile: URL(fileURLWithPath: path), internalExportsDirectory: internalDir) { _ in true }
        }
        #expect(state(internalDir.path + "/a1.zip") == .unavailable("Save it first"))
        #expect(state(internalDir.path) == .unavailable("Save it first"))
        #expect(state(internalDir.path + "/job/../a1.zip") == .unavailable("Save it first"))
        let sibling = internalDir.path + "-kept/a1.zip"
        #expect(state(sibling) == .available(URL(fileURLWithPath: sibling)))
    }
}

// MARK: - Download through the app's client (AC-513, AC-514)

private func patternByte(_ i: Int) -> UInt8 { UInt8(truncatingIfNeeded: i &* 31 &+ (i >> 8)) }

/// Answers the hello proof, then one canned download, handing it out in pieces like a socket does. `generated`
/// bytes of pattern follow the canned response and are made only when asked for: other suites measure this
/// process's memory, so a large download must not be held here.
private final class DownloadTransport: LoopbackTransport, @unchecked Sendable {
    let options: LoopbackTransportOptions
    private let secret: AppSecret
    private let response: Data
    private let generated: Int
    private let lock = NSLock()
    private var pending = Data()
    private var offset = 0
    private var tail = 0
    private var tailOffset = 0
    private var _state: LoopbackTransportState = .setup
    private var _requests: [String] = []

    init(options: LoopbackTransportOptions, secret: AppSecret, response: Data, generated: Int) {
        self.options = options
        self.secret = secret
        self.response = response
        self.generated = generated
    }

    var state: LoopbackTransportState { lock.withLock { _state } }
    var remoteEndpoint: HelloProof.Endpoint? { .init(host: "127.0.0.1", port: "8007") }
    var localEndpoint: HelloProof.Endpoint? { .init(host: "127.0.0.1", port: "54321") }
    var requests: [String] { lock.withLock { _requests } }

    func start() async throws { lock.withLock { _state = .ready } }
    func close() async { lock.withLock { _state = .cancelled } }

    func send(_ data: Data) async throws {
        let raw = String(decoding: data, as: UTF8.self)
        let isHello = raw.hasPrefix("GET /api/app/hello?")
        let reply = isHello ? hello(raw) : response
        lock.withLock {
            _requests.append(raw)
            pending = reply
            offset = 0
            tail = isHello ? 0 : generated
            tailOffset = 0
        }
    }

    func receive(maximumLength: Int) async throws -> Data {
        lock.withLock {
            let count = min(maximumLength, 32 * 1024, pending.count - offset)
            if count > 0 {
                let start = pending.startIndex + offset
                offset += count
                return pending.subdata(in: start ..< start + count)
            }
            let more = min(maximumLength, 32 * 1024, tail - tailOffset)
            guard more > 0 else { return Data() }
            let first = tailOffset
            tailOffset += more
            return Data((first ..< first + more).map(patternByte))
        }
    }

    private func hello(_ raw: String) -> Data {
        let target = raw.split(separator: " ")[1]
        let items = URLComponents(string: "http://127.0.0.1\(target)")?.queryItems ?? []
        let nonce = items.first { $0.name == "n" }?.value ?? ""
        let proof = (try? HelloProof.compute(
            secret: secret, nonce: nonce, purpose: .http, server: remoteEndpoint!, client: localEndpoint!
        )) ?? ""
        return httpResponse(200, body: Data(#"{"proof":"\#(proof)","purpose":"http"}"#.utf8))
    }
}

private func httpResponse(_ status: Int, headers: [String: String] = [:], body: Data, claimedLength: Int? = nil) -> Data {
    var head = "HTTP/1.1 \(status) X\r\n"
    for (key, value) in headers { head += "\(key): \(value)\r\n" }
    head += "Content-Length: \(claimedLength ?? body.count)\r\n\r\n"
    var data = Data(head.utf8)
    data.append(body)
    return data
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [DownloadTransport] = []
    func add(_ t: DownloadTransport) { lock.withLock { transports.append(t) } }
    var requests: [String] { lock.withLock { transports }.flatMap(\.requests) }
}

private func downloader(
    response: Data, generated: Int = 0, recorder: Recorder = Recorder(), cookie: String? = nil
) -> ExportDownloader {
    let secret = AppSecret.generate()
    let connection = VerifiedConnection(
        host: "127.0.0.1", port: 8007, secret: secret, helloTimeout: .seconds(2),
        transportFactory: { _, _, options in
            let transport = DownloadTransport(options: options, secret: secret, response: response, generated: generated)
            recorder.add(transport)
            return transport
        }
    )
    return ExportDownloader(client: SentinelCoreAPIClient(connection: connection), cookie: cookie)
}

private func pattern(_ count: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Void in
        for i in 0 ..< count { buffer[i] = patternByte(i) }
    }
    return data
}

private func scratchDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("se-export-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func contents(_ directory: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
}

private func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

/// Read in pieces (see DownloadTransport on memory).
private func shaOfFile(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hash = SHA256()
    while try autoreleasepool(invoking: { () throws -> Bool in
        guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
        hash.update(data: chunk)
        return true
    }) {}
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

@Suite("ExportJobs download", .serialized)
struct ExportJobsDownloadTests {
    private let disposition = ["Content-Disposition": #"attachment; filename="export_a1.zip""#]

    @Test("the saved file is the server's bytes, fetched with the session")
    func identical() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = pattern(300_000)
        let recorder = Recorder()
        let file = directory.appendingPathComponent("saved.zip")
        let result = try await downloader(
            response: httpResponse(200, headers: disposition, body: body), recorder: recorder, cookie: "se_session=abc"
        ).download(jobID: "a1", to: file)

        #expect(try Data(contentsOf: file) == body)
        #expect(result.byteCount == body.count)
        #expect(result.sha256 == sha(body))
        #expect(result.suggestedFileName == "export_a1.zip")
        #expect(contents(directory) == ["saved.zip"])
        let request = try #require(recorder.requests.first { $0.hasPrefix("GET /api/export/") })
        #expect(request.hasPrefix("GET /api/export/a1/download HTTP/1.1\r\n"))
        #expect(request.contains("se_session=abc"))
    }

    @Test("a package over 64 MiB downloads (an export can run to two hours)")
    func large() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let count = 65 * 1024 * 1024
        var expected = SHA256()
        for start in stride(from: 0, to: count, by: 1 << 20) {
            expected.update(data: Data((start ..< min(start + (1 << 20), count)).map(patternByte)))
        }
        let digest = expected.finalize().map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent("big.zip")
        let head = httpResponse(200, body: Data(), claimedLength: count)
        let result = try await downloader(response: head, generated: count).download(jobID: "a1", to: file)
        #expect(result.byteCount == count)
        #expect(result.sha256 == digest)
        #expect(try shaOfFile(file) == digest)
    }

    @Test("success replaces the file the save panel pointed at")
    func replaces() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("saved.zip")
        try Data("old".utf8).write(to: file)
        _ = try await downloader(response: httpResponse(200, body: Data("new".utf8))).download(jobID: "a1", to: file)
        #expect(try Data(contentsOf: file) == Data("new".utf8))
        #expect(contents(directory) == ["saved.zip"])
    }

    @Test("an expired export: the server's error, and nothing written or lost")
    func notFound() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("saved.zip")
        try Data("old".utf8).write(to: file)
        let response = httpResponse(404, body: Data(#"{"detail":"Export not ready or expired"}"#.utf8))
        await #expect(throws: APIError.notFound(detail: "Export not ready or expired")) {
            _ = try await downloader(response: response).download(jobID: "a1", to: file)
        }
        #expect(try Data(contentsOf: file) == Data("old".utf8))
        #expect(contents(directory) == ["saved.zip"])
    }

    @Test("a cut-off download is an error and leaves no partial file")
    func truncated() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("saved.zip")
        let response = httpResponse(200, body: pattern(100_000), claimedLength: 200_000)
        await #expect(throws: (any Error).self) {
            _ = try await downloader(response: response).download(jobID: "a1", to: file)
        }
        #expect(contents(directory) == [])
    }
}

// MARK: - Integrity comparison (MUTATION-100)

@Suite("ExportJobs integrity")
struct ExportJobsIntegrityTests {
    private func write(_ data: Data, _ name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    @Test("known digests")
    func vectors() {
        #expect(ExportIntegrity.sha256Hex(of: Data("abc".utf8))
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(ExportIntegrity.sha256Hex(of: Data())
            == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test("a file's digest is that of all its bytes, at any size", arguments: [
        0, 1, 4_095, 4_096, 4_097, 65_535, 65_536, 65_537, 1_048_575, 1_048_576, 1_048_577, 3_145_735,
    ])
    func fileDigest(size: Int) throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = pattern(size)
        let file = try write(data, "f", in: directory)
        #expect(try ExportIntegrity.sha256Hex(ofFileAt: file) == sha(data))
    }

    @Test("matches: the whole digest, either case, nothing less")
    func matches() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = pattern(10_000)
        let file = try write(data, "f", in: directory)
        let good = sha(data)
        #expect(try ExportIntegrity.matches(fileAt: file, sha256: good))
        #expect(try ExportIntegrity.matches(fileAt: file, sha256: good.uppercased()))
        let lastFlipped = String(good.dropLast()) + (good.hasSuffix("0") ? "1" : "0")
        let firstFlipped = (good.hasPrefix("0") ? "1" : "0") + String(good.dropFirst())
        for wrong in [lastFlipped, firstFlipped, String(good.dropLast()), String(good.prefix(8)), "", good + "0", good + " "] {
            #expect(try !ExportIntegrity.matches(fileAt: file, sha256: wrong), "accepted \(wrong)")
        }
    }

    @Test("identical files are identical")
    func same() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = pattern(2_097_153)
        let a = try write(data, "a", in: directory)
        let b = try write(data, "b", in: directory)
        #expect(try ExportIntegrity.filesAreIdentical(a, b))
        #expect(try ExportIntegrity.filesAreIdentical(a, a))
        let e1 = try write(Data(), "e1", in: directory)
        let e2 = try write(Data(), "e2", in: directory)
        #expect(try ExportIntegrity.filesAreIdentical(e1, e2))
    }

    @Test("one byte anywhere, or one byte more or less, is a difference", arguments: [0, 65_536, 1_048_576, 2_097_152])
    func differences(position: Int) throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = pattern(2_097_153)
        let a = try write(data, "a", in: directory)
        var flipped = data
        flipped[position] ^= 1
        let b = try write(flipped, "b", in: directory)
        #expect(try !ExportIntegrity.filesAreIdentical(a, b))
        #expect(try !ExportIntegrity.filesAreIdentical(b, a))
        let shorter = try write(data.prefix(position), "c", in: directory)
        #expect(try !ExportIntegrity.filesAreIdentical(a, shorter))
        #expect(try !ExportIntegrity.filesAreIdentical(shorter, a))
        let longer = try write(data + Data([0]), "d", in: directory)
        #expect(try !ExportIntegrity.filesAreIdentical(a, longer))
        #expect(try !ExportIntegrity.filesAreIdentical(longer, a))
    }

    @Test("a file that cannot be read is an error, never a verdict")
    func unreadable() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try write(Data("x".utf8), "f", in: directory)
        let empty = try write(Data(), "empty", in: directory)
        let missing = directory.appendingPathComponent("gone")
        let other = directory.appendingPathComponent("gone2")
        #expect(throws: (any Error).self) { _ = try ExportIntegrity.sha256Hex(ofFileAt: missing) }
        #expect(throws: (any Error).self) { _ = try ExportIntegrity.sha256Hex(ofFileAt: directory) }
        #expect(throws: (any Error).self) { _ = try ExportIntegrity.matches(fileAt: missing, sha256: sha(Data())) }
        for (a, b) in [(file, missing), (missing, file), (missing, missing), (missing, other), (empty, missing), (missing, empty),
                       (directory, directory), (empty, directory)]
        {
            #expect(throws: (any Error).self) { _ = try ExportIntegrity.filesAreIdentical(a, b) }
        }
    }
}
