// U-32 review / AC-323: credentials and addresses that reach an error percent-encoded, or with a raw space in the
// password, must not survive redaction.

import Testing
@testable import SentinelCore

private let cases: [(error: String, secrets: [String])] = [
    ("exec/rtsp: rtsp%3A%2F%2Fadmin%3Ahunter2%40192.168.1.10%3A554%2Fx 401",
     ["hunter2", "admin:", "admin%3A", "192.168", "192%2E"]),
    ("ffmpeg:rtsp%3a%2f%2fadmin%3ahunter2%40nvr.lan%2fStreaming timeout", ["hunter2", "admin", "nvr.lan"]),
    ("source=admin%3Ahunter2%4010.0.0.5 refused", ["hunter2", "admin", "10.0.0.5"]),
    ("src=rtsp%253A%252F%252Fadmin%253Ahunter2%254010.0.0.5 refused", ["hunter2", "admin", "10.0.0.5"]),
    ("dial 192%2E168%2E1%2E10%3A554: i/o timeout", ["192.168", "192%2E"]),
    ("rtsp://admin:hunt%20er2@10.0.0.5:554/x 401", ["hunt", "er2", "admin:", "10.0.0.5"]),
    ("rtsp://admin:pa%0Ass@10.0.0.5:554/x 401", ["pa%0A", "ss@", "admin:", "10.0.0.5"]),
    ("rtsp://admin:hunt er2@10.0.0.5:554/x 401", ["hunt", "er2", "admin:", "10.0.0.5"]),
    ("rtsp://admin:my secret pass@nvr.lan/Streaming/101: i/o timeout", ["secret", "pass@", "admin:", "nvr.lan"]),
    ("rtsp://admin:p@ss w0rd@10.0.0.5/x refused", ["w0rd", "p@ss", "admin:"]),
    ("rtsp://front door:hunter2@10.0.0.5/x refused", ["hunter2", "door:"]),
    // Decoding must not turn a credential into something the patterns stop at.
    ("rtsp://front%20door@10.0.0.5/x refused", ["front", "door@"]),
    ("connect admin:hunt%20er2@10.0.0.5 refused", ["hunt", "er2", "admin:"]),
    ("connect admin:a%2Fb@10.0.0.5 refused", ["admin:", "a%2Fb", "a/b@"]),
    ("connect admin:qu%22ote@10.0.0.5 refused", ["admin:", "qu%22", "ote@"]),
    ("source=admin%3Aa%2Fb%40nvr.lan refused", ["admin", "a%2Fb", "a/b"]),
    ("rtsp://me@site:my pass@10.0.0.5/x refused", ["me@", "my pass", "pass@"]),
    ("connect me@site:s3cret@10.0.0.5 refused", ["me@", "s3cret"]),
]

@Suite("ErrorBucket redaction: encoded and spaced credentials (AC-323)")
struct ErrorRedactorEncodedTests {
    @Test("no secret survives", arguments: 0..<cases.count)
    func table(index: Int) {
        let row = cases[index]
        let out = ErrorRedactor.redact(row.error, recorderHost: "nvr.lan")
        for secret in row.secrets {
            #expect(!out.contains(secret), "\(secret) survived in \(out)")
        }
        #expect(ErrorBucket(out) == ErrorBucket(row.error), "redaction changed the bucket of \(row.error)")
    }

    @Test("a go2rtc source keeps its scheme around the redacted credentials")
    func keepsTheScheme() {
        #expect(ErrorRedactor.redact("ffmpeg:rtsp://admin:hunter2@10.0.0.5/x", recorderHost: nil)
            == "ffmpeg:rtsp://<credentials>@<address>/x")
    }

    @Test("a percent sign that encodes nothing is left alone", arguments: [
        "disk 100% full", "rate 5%/s", "bad escape %zz here", "trailing %", "go2rtc 1.9.14 exited at 12:34:56",
    ])
    func untouched(text: String) {
        #expect(ErrorRedactor.redact(text, recorderHost: "nvr.lan") == text)
    }
}
