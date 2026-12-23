// `GET /api/export/{id}/download` written straight to a file (AC-513): an export can run to two hours, far past
// what a buffered response may hold.

import Foundation

public struct ExportDownload: Equatable, Sendable {
    public let byteCount: Int
    public let sha256: String
    public let suggestedFileName: String

    public init(byteCount: Int, sha256: String, suggestedFileName: String) {
        self.byteCount = byteCount
        self.sha256 = sha256
        self.suggestedFileName = suggestedFileName
    }
}

public struct ExportDownloader: Sendable {
    private let client: SentinelCoreAPIClient
    private let cookie: String?

    public init(client: SentinelCoreAPIClient, cookie: String?) {
        self.client = client
        self.cookie = cookie
    }

    /// `destination` is replaced only by a complete download.
    public func download(jobID: String, to destination: URL) async throws -> ExportDownload {
        // Built away from the destination, on the same volume, so nothing half-written shows up beside it.
        let files = FileManager.default
        let scratch = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true
        )
        defer { try? files.removeItem(at: scratch) }
        let partial = scratch.appendingPathComponent("download")
        let file = try DownloadFile(partial)
        let response = try await client.download(
            .exportJobDownload, pathParameters: ["job_id": jobID], cookie: cookie, to: file
        )
        let (byteCount, sha256) = try file.finish()
        // rename(2) replaces an existing file in one step.
        guard rename(partial.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return ExportDownload(
            byteCount: byteCount,
            sha256: sha256,
            suggestedFileName: ExportSave.suggestedFileName(headers: response.headers, jobID: jobID, package: nil)
        )
    }
}
