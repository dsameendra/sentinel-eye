// U-50 (AC-513): the Swift half of tools/mac_it_export_integrity.py. It downloads finished exports from a real
// backend (scratch data, synthetic video) with the app's own client. The Python script sets the environment,
// compares what was written with the server's files and fails if this did not run. Without the environment the
// test is skipped.

import Foundation
import Testing
@testable import SentinelCore

private let environment = ProcessInfo.processInfo.environment

@Suite("ExportJobs integration")
struct ExportJobsIntegrationTests {
    @Test("download every job with the app's client", .enabled(if: environment["SENTINEL_IT_EXPORT_PORT"] != nil))
    func download() async throws {
        let port = try #require(environment["SENTINEL_IT_EXPORT_PORT"].flatMap(UInt16.init))
        let secret = try AppSecret(try #require(environment["SENTINEL_IT_EXPORT_SECRET"]))
        let output = URL(fileURLWithPath: try #require(environment["SENTINEL_IT_EXPORT_OUT"]), isDirectory: true)
        let jobs = try #require(environment["SENTINEL_IT_EXPORT_JOBS"]).split(separator: ",").map(String.init)

        let client = SentinelCoreAPIClient(connection: VerifiedConnection(port: port, secret: secret, helloTimeout: .seconds(10)))
        let downloader = ExportDownloader(client: client, cookie: nil)
        var report: [String: [String: String]] = [:]
        for job in jobs {
            let file = output.appendingPathComponent("\(job).download")
            let result = try await downloader.download(jobID: job, to: file)
            #expect(try ExportIntegrity.matches(fileAt: file, sha256: result.sha256))
            report[job] = [
                "sha256": result.sha256, "bytes": String(result.byteCount), "name": result.suggestedFileName,
            ]
        }
        try JSONSerialization.data(withJSONObject: report).write(to: output.appendingPathComponent("result.json"))
    }
}
