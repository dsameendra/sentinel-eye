// Second step of sign-in: app/auth_api.py `TotpLoginReq` wants the challenge from step one plus `code`, which holds
// either the 6 digits or a recovery code. Both types redact themselves.

import Foundation

public struct TwoFactorChallenge: Equatable, Sendable, CustomStringConvertible, CustomReflectable {
    public let rawValue: String

    /// Nil unless the login answer asks for a second factor and carries a usable challenge.
    public static func parse(_ data: Data) -> TwoFactorChallenge? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["totp_required"] as? Bool == true,
              let challenge = json["challenge"] as? String, !challenge.isEmpty
        else {
            return nil
        }
        return TwoFactorChallenge(rawValue: challenge)
    }

    public var description: String { "TwoFactorChallenge(<redacted>)" }
    public var customMirror: Mirror { Mirror(self, children: ["rawValue": "<redacted>"], displayStyle: .struct) }
}

public struct TwoFactorLoginBody: Encodable, Sendable, CustomStringConvertible, CustomReflectable {
    private let challenge: String
    private let code: String

    public init(challenge: TwoFactorChallenge, code: String) {
        self.challenge = challenge.rawValue
        self.code = code.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var description: String { "TwoFactorLoginBody(<redacted>)" }
    public var customMirror: Mirror { Mirror(self, children: ["code": "<redacted>"], displayStyle: .struct) }
}
