// U-32 / AC-305, AC-323, F-165, P-010: veil message buckets, error redaction and the non-admin rule.
//
// Public API the implementer must build:
//
// `mac/SentinelCore/Sources/SentinelCore/Live/ErrorBucket.swift`
//
//   public enum ErrorBucket: Equatable, Sendable {
//       case connecting, format, unreachable, rejected
//       public init(_ error: String?)     // case-insensitive; checked in the order format, unreachable, rejected
//       public var message: String
//   }
//
//   public struct TileVeil: Equatable, Sendable {
//       public let message: String             // the visible line
//       public let tooltip: String?
//       public let accessibilityValue: String
//       public let diagnostic: String          // what Status/diagnostics may show for this tile
//       /// nil when status is live. `role` is `me.role`; anything other than exactly "admin" is non-admin.
//       public static func make(status: TileStatus, error: String?, role: String?, recorderHost: String?) -> TileVeil?
//   }
//
// Non-admin: message, accessibilityValue and diagnostic are the bucketed text ("No signal — retrying" when off);
// the tooltip is nil or that same text when waiting and the generic "not responding" line when off.
// Admin: same message; tooltip and diagnostic are the redacted raw error (diagnostic falls back to the message).
//
// `mac/SentinelCore/Sources/SentinelCore/Live/ErrorRedactor.swift`
//
//   public enum ErrorRedactor {
//       /// IPv4/IPv6 literals -> "<address>", URL userinfo -> "<credentials>@", a host equal to `recorderHost`
//       /// (case-insensitive) -> "<recorder>". A nil or empty `recorderHost` matches nothing.
//       public static func redact(_ text: String, recorderHost: String?) -> String
//   }

import Testing
@testable import SentinelCore

private let connecting = "Connecting…"
private let cannotPlay = "This Mac can't play this camera's video format"
private let unreachable = "Can't reach the camera — retrying"
private let rejected = "The recorder rejected the login"
private let noSignal = "No signal — retrying"
private let notResponding = "The camera is not responding — retrying"

/// AC-323's table plus the shapes a go2rtc/ffmpeg error can take. `secrets` must not survive redaction.
private let leaky: [(error: String, secrets: [String])] = [
    ("dial tcp 192.168.1.10:554: i/o timeout", ["192.168", "1.10"]),
    ("rtsp://admin:hunter2@10.0.0.5:554/x 401", ["hunter2", "admin:", "10.0.0.5"]),
    ("EHOSTUNREACH fe80::1%en0", ["fe80", "::1"]),
    ("auth failed for admin", ["admin:"]),
    ("streams: rtsp://admin:p@ss:w0rd@10.0.0.5/Streaming/101 refused", ["w0rd", "p@ss", "ss:", "admin:", "10.0.0.5"]),
    ("rtsp://operator1@nvr.lan:554/x: network is down", ["operator1", "nvr.lan"]),
    ("dial tcp: lookup NVR.LAN: no such host", ["NVR.LAN", "nvr.lan"]),
    ("connect (10.20.30.40), then [2001:db8::7]:554 refused", ["10.20", "30.40", "2001", "db8"]),
    ("peer 2001:0db8:0000:0000:0000:ff00:0042:8329 timeout", ["2001", "0db8", "ff00", "8329"]),
    ("mapped ::ffff:192.168.1.5 unreachable", ["192.168", "1.5", "ffff"]),
    ("Get \"http://user:s3cret@[fe80::2%25en0]:80/ISAPI\": timed out", ["s3cret", "user:", "fe80"]),
]
private let recorder = "nvr.lan"

@Suite("ErrorBucket: the four veil messages (AC-305)")
struct ErrorBucketTests {
    @Test("messages")
    func messages() {
        #expect(ErrorBucket.connecting.message == connecting)
        #expect(ErrorBucket.format.message == cannotPlay)
        #expect(ErrorBucket.unreachable.message == unreachable)
        #expect(ErrorBucket.rejected.message == rejected)
    }

    @Test("no error is Connecting")
    func noError() {
        #expect(ErrorBucket(nil) == .connecting)
        #expect(ErrorBucket("") == .connecting)
    }

    @Test("format keywords", arguments: [
        "webrtc/offer: streams: codecs not matched: video:H265 => video:H264",
        "codecs not matched", "unsupported h265", "bad HEVC profile", "sample entry hvc1", "H265 is not supported",
    ])
    func format(error: String) {
        #expect(ErrorBucket(error) == .format)
    }

    @Test("network keywords", arguments: [
        "i/o timeout", "request timed out", "host unreachable", "connect: connection refused",
        "no route to host", "network is down", "Connection Refused", "Timeout",
    ])
    func network(error: String) {
        #expect(ErrorBucket(error) == .unreachable)
    }

    @Test("login keywords", arguments: ["auth failed for admin", "RTSP 401", "401 Unauthorized", "unauthorized"])
    func login(error: String) {
        #expect(ErrorBucket(error) == .rejected)
    }

    @Test("anything else is Connecting", arguments: ["EOF", "exit status 1", "stream not found", "404 Not Found"])
    func other(error: String) {
        #expect(ErrorBucket(error) == .connecting)
    }

    @Test("the first matching rule wins, in the order of AC-305")
    func precedence() {
        #expect(ErrorBucket("codecs not matched after timeout") == .format)
        #expect(ErrorBucket("hevc unauthorized") == .format)
        #expect(ErrorBucket("auth request timeout") == .unreachable)
    }
}

@Suite("ErrorBucket redaction: ErrorRedactor (AC-323)")
struct ErrorBucketRedactorTests {
    private func redact(_ text: String, host: String? = recorder) -> String {
        ErrorRedactor.redact(text, recorderHost: host)
    }

    @Test("exact replacements keep the rest of the line")
    func exact() {
        #expect(redact("dial tcp 192.168.1.10:554: i/o timeout") == "dial tcp <address>:554: i/o timeout")
        #expect(redact("rtsp://admin:hunter2@10.0.0.5:554/x 401") == "rtsp://<credentials>@<address>:554/x 401")
        #expect(redact("http://viewer@nvr.lan/x") == "http://<credentials>@<recorder>/x")
        #expect(redact("lookup NVR.LAN: no such host") == "lookup <recorder>: no such host")
        #expect(redact("a 10.0.0.1 b 10.0.0.2.") == "a <address> b <address>.")
    }

    @Test("IPv6 literals become <address>")
    func ipv6() {
        let zoned = redact("EHOSTUNREACH fe80::1%en0")
        #expect(zoned.hasPrefix("EHOSTUNREACH <address>"))
        #expect(!zoned.contains("fe80"))
        #expect(redact("[2001:db8::7]:554 refused") == "[<address>]:554 refused")
        #expect(redact("listen ::1 failed") == "listen <address> failed")
    }

    @Test("no secret survives the table", arguments: 0..<leaky.count)
    func table(index: Int) {
        let row = leaky[index]
        let out = redact(row.error)
        for secret in row.secrets {
            #expect(!out.contains(secret), "\(secret) survived in \(out)")
        }
        #expect(ErrorBucket(out) == ErrorBucket(row.error), "redaction changed the bucket of \(row.error)")
    }

    @Test("things that are not addresses or the recorder stay as they are", arguments: [
        "go2rtc 1.9.14 exited at 12:34:56", "auth failed for admin", "nvram full", "exit status 1", "",
    ])
    func notOverRedacted(text: String) {
        #expect(redact(text, host: "nvr") == text)
    }

    @Test("a nil or empty recorder host changes nothing")
    func emptyHost() {
        #expect(redact("no route to host", host: nil) == "no route to host")
        #expect(redact("no route to host", host: "") == "no route to host")
    }

    @Test("a recorder configured by address does not leave that address behind")
    func recorderHostIsAnAddress() {
        let out = redact("connect 192.168.1.64:80 refused", host: "192.168.1.64")
        #expect(!out.contains("192"))
        #expect(out.contains("<address>") || out.contains("<recorder>"))
    }
}

@Suite("ErrorBucket veil: TileVeil by role (AC-305, AC-323)")
struct ErrorBucketVeilTests {
    private func veil(_ status: TileStatus, _ error: String?, _ role: String?) -> TileVeil? {
        TileVeil.make(status: status, error: error, role: role, recorderHost: recorder)
    }

    private let nonAdmins: [String?] = ["viewer", "operator", nil, "", "Admin", "administrator"]

    @Test("hidden when live")
    func hiddenWhenLive() {
        for role in ["viewer", "admin"] {
            #expect(veil(.live, nil, role) == nil)
            #expect(veil(.live, "i/o timeout", role) == nil)
        }
    }

    @Test("waiting without an error says Connecting and has no raw tooltip")
    func waitingNoError() throws {
        for role in ["viewer", "admin"] {
            let veil = try #require(veil(.wait, nil, role))
            #expect(veil.message == connecting)
            #expect(veil.accessibilityValue == connecting)
            #expect(veil.diagnostic == connecting)
            #expect((veil.tooltip ?? "") == "" || veil.tooltip == connecting)
        }
    }

    @Test("off without an error: No signal and the generic tooltip, for every role")
    func offNoError() throws {
        for role in ["viewer", "operator", "admin"] {
            let veil = try #require(veil(.off, nil, role))
            #expect(veil.message == noSignal)
            #expect(veil.tooltip == notResponding)
            #expect(veil.accessibilityValue == noSignal)
        }
    }

    @Test("a non-admin only ever sees bucket text", arguments: 0..<leaky.count)
    func nonAdminSeesBucketsOnly(index: Int) throws {
        let row = leaky[index]
        let bucket = ErrorBucket(row.error).message
        for role in nonAdmins {
            let waiting = try #require(veil(.wait, row.error, role))
            #expect(waiting.message == bucket)
            #expect(waiting.tooltip == nil || waiting.tooltip == bucket)
            #expect(waiting.accessibilityValue == bucket)
            #expect(waiting.diagnostic == bucket)

            let off = try #require(veil(.off, row.error, role))
            #expect(off.message == noSignal)
            #expect(off.tooltip == notResponding)
            #expect(off.accessibilityValue == noSignal)
            #expect([noSignal, bucket].contains(off.diagnostic))
        }
    }

    @Test("an admin gets the raw error in the tooltip, redacted", arguments: 0..<leaky.count)
    func adminSeesRedactedError(index: Int) throws {
        let row = leaky[index]
        let redacted = ErrorRedactor.redact(row.error, recorderHost: recorder)
        for status in [TileStatus.wait, .off] {
            let veil = try #require(veil(status, row.error, "admin"))
            #expect(veil.message == (status == .off ? noSignal : ErrorBucket(row.error).message))
            #expect(veil.tooltip == redacted)
            #expect(veil.diagnostic == redacted)
            for secret in row.secrets {
                #expect(!veil.accessibilityValue.contains(secret))
                #expect(!veil.message.contains(secret))
            }
        }
    }
}
