import CryptoKit
import Foundation

/// Derived go2rtc API and RTSP credentials for a given ``AppSecret``.
public struct Go2rtcCredentials: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let defaultUser = "sentinel"
    static let apiLabel = "sentinel-eye/go2rtc-api/v1"
    static let rtspLabel = "sentinel-eye/go2rtc-rtsp/v1"
    static let passwordLength = 43

    public let user: String
    public let apiPassword: String
    public let rtspPassword: String

    public init(user: String = Self.defaultUser, apiPassword: String, rtspPassword: String) {
        self.user = user
        self.apiPassword = apiPassword
        self.rtspPassword = rtspPassword
    }

    /// Derives go2rtc credentials using HMAC-SHA256 keyed with the ASCII bytes of `secret.rawValue`
    /// (not base64-decoded), matching `tools/vectors/go2rtc_creds.json`.
    public static func derive(secret: AppSecret) -> Go2rtcCredentials {
        let key = SymmetricKey(data: Data(secret.rawValue.utf8))
        return Go2rtcCredentials(
            user: defaultUser,
            apiPassword: derivePassword(key: key, label: apiLabel),
            rtspPassword: derivePassword(key: key, label: rtspLabel)
        )
    }

    public var description: String {
        "<Go2rtcCredentials user=\(user) apiPassword=<redacted> rtspPassword=<redacted>>"
    }

    public var debugDescription: String {
        description
    }

    public var customMirror: Mirror {
        Mirror(self, children: [("user", user)])
    }

    private static func derivePassword(key: SymmetricKey, label: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: key)
        let encoded = AppSecret.encodeBase64URLUnpadded(Data(mac))
        return String(encoded.prefix(passwordLength))
    }
}
