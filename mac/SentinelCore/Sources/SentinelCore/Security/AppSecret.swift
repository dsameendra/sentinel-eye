import Foundation
import Security

/// Validation errors thrown when constructing an ``AppSecret`` from raw text.
public enum AppSecretError: Error, Equatable, Sendable {
    case tooShort
    case invalidAlphabet
}

/// Redacted wrapper for the shared Sentinel Eye app secret.
///
/// Intentionally does not conform to `Codable`, `Encodable`, or `Decodable`,
/// and redacts its value from `description`, `debugDescription`, and reflection.
public final class AppSecret: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private static let minLength = 32
    private static let generatedByteCount = 32

    private let _rawValue: String

    /// The underlying base64url secret string.
    public var rawValue: String {
        _rawValue
    }

    /// Validates and wraps a base64url secret string of at least 32 characters.
    public init(_ rawValue: String) throws {
        guard rawValue.count >= Self.minLength else {
            throw AppSecretError.tooShort
        }
        guard rawValue.utf8.allSatisfy(Self.isBase64URLByte) else {
            throw AppSecretError.invalidAlphabet
        }
        self._rawValue = rawValue
    }

    private init(unchecked rawValue: String) {
        self._rawValue = rawValue
    }

    /// Generates a new 32-byte random secret encoded as 43 unpadded base64url characters.
    public static func generate() -> AppSecret {
        var bytes = [UInt8](repeating: 0, count: generatedByteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, generatedByteCount, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        return AppSecret(unchecked: Self.encodeBase64URLUnpadded(Data(bytes)))
    }

    public var description: String {
        "<AppSecret redacted>"
    }

    public var debugDescription: String {
        "<AppSecret redacted>"
    }

    public var customMirror: Mirror {
        Mirror(self, children: EmptyCollection<Mirror.Child>())
    }

    static func isBase64URLByte(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) // A-Z
            || (byte >= 0x61 && byte <= 0x7A) // a-z
            || (byte >= 0x30 && byte <= 0x39) // 0-9
            || byte == 0x2D // -
            || byte == 0x5F // _
    }

    static func encodeBase64URLUnpadded(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
