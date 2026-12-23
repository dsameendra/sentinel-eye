import CryptoKit
import Foundation

/// The file a streamed response body is written to, hashed on the way.
final class DownloadFile: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private var hash = SHA256()
    private var count = 0

    init(_ url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        handle = try FileHandle(forWritingTo: url)
    }

    deinit { try? handle.close() }

    func append(_ data: Data) throws {
        try lock.withLock {
            try handle.write(contentsOf: data)
            hash.update(data: data)
            count += data.count
        }
    }

    func finish() throws -> (byteCount: Int, sha256: String) {
        try lock.withLock {
            try handle.close()
            return (count, ExportIntegrity.hex(hash.finalize()))
        }
    }
}
