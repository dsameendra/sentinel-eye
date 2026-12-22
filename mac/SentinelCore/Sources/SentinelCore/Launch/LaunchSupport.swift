// Pure helpers for the app composition root: where the bundled backend lives, what the S1 error may show from the
// log, and which process is allowed to own the backend's port.

import Foundation

/// Paths inside `Contents/Resources` (SPEC 1.3, produced by mac/build/build-bundle.sh).
public struct BackendBundleLayout: Equatable, Sendable {
    public let resourcesPath: String

    public init(resourcesPath: String) {
        self.resourcesPath = resourcesPath
    }

    private static let python = "python/bin/python3.14"
    private static let executables = [python, "bin/go2rtc", "bin/ffmpeg", "bin/ffprobe"]
    private static let files = ["launch.py", "guardian.py", "serve.py", "app/server.py", "web/index.html"]

    public var pythonPath: String { path(Self.python) }
    public var launchPyPath: String { path("launch.py") }
    public var guardianPyPath: String { path("guardian.py") }
    public var binPath: String { path("bin") }
    public var go2rtcPath: String { path("bin/go2rtc") }
    public var ffmpegPath: String { path("bin/ffmpeg") }
    public var ffprobePath: String { path("bin/ffprobe") }

    /// Bundle-relative names of what is missing; empty when the backend can be started.
    public func missingItems(isExecutable: (String) -> Bool, isReadable: (String) -> Bool) -> [String] {
        Self.executables.filter { !isExecutable(path($0)) } + Self.files.filter { !isReadable(path($0)) }
    }

    private func path(_ relative: String) -> String {
        "\(resourcesPath)/\(relative)"
    }
}

/// Last log lines for the S1 error. A line that could carry a credential is dropped whole rather than masked: masking
/// needs to know where the value ends, and the reader only needs enough context to report a problem.
public enum LaunchLogTail {
    public static let maxLines = 20
    private static let suspicious = [
        "password", "passwd", "secret", "token", "cookie", "se_session", "authorization", "x-sentinel-app",
        "/api/app/hello", "private key", "verification", "rtsp://", "rtsps://",
    ]

    public static func make(from text: String, secrets: [String], recorderHost: String? = nil) -> String {
        let host = recorderHost?.lowercased() ?? ""
        let known = secrets.filter { !$0.isEmpty }
        let safe = text.split(whereSeparator: \.isNewline).filter { line in
            let lower = line.lowercased()
            return !known.contains { line.contains($0) }
                && !suspicious.contains { lower.contains($0) }
                && !hasURLCredentials(lower)
                && (host.isEmpty || !lower.contains(host))
        }
        return safe.suffix(maxLines).joined(separator: "\n")
    }

    private static func hasURLCredentials(_ line: String) -> Bool {
        line.range(of: #"[a-z0-9+.-]+://[^/\s]*@"#, options: .regularExpression) != nil
    }
}

/// Which process may listen on the backend port. The supervisor knows the guardian; the listener is the guardian's
/// child (SPEC 1.1), so the identity `VerifiedConnection` pins has to be derived from the process table (AC-028).
public enum BackendListener {
    public static func classify(
        records: [ListenerOwnerRecord],
        guardianPID: pid_t,
        parentOf: (Int32) -> Int32?
    ) -> ListenerFinding {
        // The guardian was reaped, so there is nothing to compare with.
        guard guardianPID > 0 else { return .unknown(.unreadable) }
        var ours: ProcessIdentity?
        var isUnreadable = false
        for record in records {
            guard case let .owned(identity) = record, let parent = parentOf(identity.pid) else {
                isUnreadable = true
                continue
            }
            guard parent == guardianPID, ours == nil || ours == identity else { return .foreign }
            ours = identity
        }
        if isUnreadable { return .unknown(.unreadable) }
        return ours.map(ListenerFinding.ours) ?? .unknown(.noListener)
    }

    public static func identity(
        records: [ListenerOwnerRecord],
        guardianPID: pid_t,
        parentOf: (Int32) -> Int32?
    ) -> ProcessIdentity? {
        guard case let .ours(identity) = classify(records: records, guardianPID: guardianPID, parentOf: parentOf) else {
            return nil
        }
        return identity
    }
}

public enum ListenerFinding: Equatable, Sendable {
    case ours(ProcessIdentity)
    case unknown(UnknownOwner)
    case foreign
}

/// Reads the one field the instance guard compares from our own settings.json; everything else in it stays unread.
public enum RecorderHostReader {
    public static func host(fromSettings data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let connection = root["connection"] as? [String: Any],
              let host = (connection["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty
        else {
            return nil
        }
        return host
    }
}

#if DEBUG
/// An already running backend for development and UI tests (AC-814). It still has to pass the hello, so the
/// developer passes the same secret the backend was started with; without one the connection is refused.
public struct DevBackendTarget: Sendable {
    public static let secretKey = "SENTINEL_EYE_DEV_APP_SECRET"

    public let host: String
    public let port: UInt16
    public let secret: AppSecret?

    public static func resolve(from environment: [String: String]) -> DevBackendTarget? {
        guard let url = DevBackendOverride.parse(from: environment), url.scheme?.lowercased() == "http",
              let port = UInt16(exactly: url.port ?? 80), port > 0 else {
            return nil
        }
        let host = url.host?.lowercased() == "localhost" ? "127.0.0.1" : (url.host ?? "127.0.0.1")
        return DevBackendTarget(
            host: host,
            port: port,
            secret: environment[secretKey].flatMap { try? AppSecret($0) }
        )
    }
}
#endif
