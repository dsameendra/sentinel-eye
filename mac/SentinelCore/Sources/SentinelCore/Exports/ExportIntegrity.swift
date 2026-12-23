// Proof that a saved package is the server's, byte for byte (AC-513). Every comparison is of whole contents, and a
// file that can't be read is an error, never a verdict.

import CryptoKit
import Foundation

public enum ExportIntegrity {
    public static func sha256Hex(of data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        // A directory opens like a file.
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
            hash.update(data: chunk)
            return true
        }) {}
        return hex(hash.finalize())
    }

    public static func matches(fileAt url: URL, sha256 expected: String) throws -> Bool {
        try sha256Hex(ofFileAt: url) == expected.lowercased()
    }

    public static func filesAreIdentical(_ first: URL, _ second: URL) throws -> Bool {
        try sha256Hex(ofFileAt: first) == sha256Hex(ofFileAt: second)
    }

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
