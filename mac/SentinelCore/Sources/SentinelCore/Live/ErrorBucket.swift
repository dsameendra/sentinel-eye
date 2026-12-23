// What a tile that is not live says (AC-305, AC-323, F-165). go2rtc's errors are internals that can hold addresses
// and credentials, so everyone sees one of four plain lines; only an admin also gets the raw text, redacted.

public enum ErrorBucket: Equatable, Sendable {
    case connecting, format, unreachable, rejected

    /// Case-insensitive, first match wins (web/js/tile.js).
    public init(_ error: String?) {
        let text = (error ?? "").lowercased()
        func mentions(_ words: [String]) -> Bool { words.contains { text.contains($0) } }
        if mentions(["codecs not matched", "h265", "hevc", "hvc1"]) {
            self = .format
        } else if mentions(["timeout", "timed out", "unreachable", "refused", "no route", "network"]) {
            self = .unreachable
        } else if mentions(["auth", "401", "unauthorized"]) {
            self = .rejected
        } else {
            self = .connecting
        }
    }

    public var message: String {
        switch self {
        case .connecting: "Connecting…"
        case .format: "This Mac can't play this camera's video format"
        case .unreachable: "Can't reach the camera — retrying"
        case .rejected: "The recorder rejected the login"
        }
    }
}

public struct TileVeil: Equatable, Sendable {
    /// The visible line.
    public let message: String
    public let tooltip: String?
    public let accessibilityValue: String
    /// What Status and diagnostics may show for this tile.
    public let diagnostic: String
    /// Something is still being tried, so the tile may show a spinner.
    public let showsProgress: Bool

    /// nil when the tile is live. `role` is `me.role`; anything other than exactly "admin" is non-admin.
    /// `terminal`: nothing will retry this stream, so the veil must neither spin nor say "retrying" or "Connecting".
    public static func make(status: TileStatus, error: String?, role: String?, recorderHost: String?,
                            terminal: Bool = false) -> TileVeil? {
        guard status != .live else { return nil }
        let bucket = ErrorBucket(error)
        let message: String = if terminal {
            bucket == .format || bucket == .rejected ? bucket.message : "No signal"
        } else {
            status == .off ? "No signal — retrying" : bucket.message
        }
        let raw = role == "admin"
            ? error.flatMap { $0.isEmpty ? nil : ErrorRedactor.redact($0, recorderHost: recorderHost) }
            : nil
        let notResponding = status == .off && !terminal ? "The camera is not responding — retrying" : nil
        return TileVeil(message: message, tooltip: raw ?? notResponding, accessibilityValue: message,
                        diagnostic: raw ?? message, showsProgress: status == .wait && !terminal)
    }
}
