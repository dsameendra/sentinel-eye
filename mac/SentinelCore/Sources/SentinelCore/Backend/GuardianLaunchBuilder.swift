import Darwin
import Foundation

public struct GuardianLaunchConfig: Sendable, Equatable {
    public let pythonPath: String
    public let launchPyPath: String
    public let guardianPyPath: String
    public let appPID: pid_t
    public let graceSeconds: Int
    public let serverPort: UInt16
    public let lanBindAddress: String?
    public let webrtcPort: UInt16
    public let webrtcBind: String
    public let dataDirectory: String
    public let bundleFFmpegPath: String
    public let bundleFFprobePath: String
    public let go2rtcPath: String
    public let version: String
    public let appSecret: String
    public let bundleResourcesBinPath: String
    public let homeDirectory: String
    public let temporaryDirectory: String

    public init(
        pythonPath: String,
        launchPyPath: String,
        guardianPyPath: String,
        appPID: pid_t,
        graceSeconds: Int,
        serverPort: UInt16,
        lanBindAddress: String?,
        webrtcPort: UInt16,
        webrtcBind: String,
        dataDirectory: String,
        bundleFFmpegPath: String,
        bundleFFprobePath: String,
        go2rtcPath: String,
        version: String,
        appSecret: String,
        bundleResourcesBinPath: String,
        homeDirectory: String,
        temporaryDirectory: String
    ) {
        self.pythonPath = pythonPath
        self.launchPyPath = launchPyPath
        self.guardianPyPath = guardianPyPath
        self.appPID = appPID
        self.graceSeconds = graceSeconds
        self.serverPort = serverPort
        self.lanBindAddress = lanBindAddress
        self.webrtcPort = webrtcPort
        self.webrtcBind = webrtcBind
        self.dataDirectory = dataDirectory
        self.bundleFFmpegPath = bundleFFmpegPath
        self.bundleFFprobePath = bundleFFprobePath
        self.go2rtcPath = go2rtcPath
        self.version = version
        self.appSecret = appSecret
        self.bundleResourcesBinPath = bundleResourcesBinPath
        self.homeDirectory = homeDirectory
        self.temporaryDirectory = temporaryDirectory
    }
}

public struct GuardianLaunchSpec: Equatable, Sendable {
    public let arguments: [String]
    public let environment: [String: String]
    public let ffmpegSymlinkPath: String
    public let ffprobeSymlinkPath: String
    /// Set only when the real path has whitespace, which app/binpath.py refuses.
    public let go2rtcSymlinkPath: String?
}

/// Builds the `posix_spawn` argv and allow-listed environment for the guardian
/// wrapper (`launch.py script guardian.py ... -- ... launch.py script serve.py`).
public enum GuardianLaunchBuilder {
    public static func build(_ config: GuardianLaunchConfig) -> GuardianLaunchSpec {
        let rawTmp = config.temporaryDirectory.hasSuffix("/") && config.temporaryDirectory.count > 1
            ? String(config.temporaryDirectory.dropLast())
            : config.temporaryDirectory
        let tmpBase = (rawTmp.isEmpty || rawTmp == "/") ? "/tmp" : rawTmp
        let symlinkDir = "\(tmpBase)/sentinel-eye-bin"
        let ffmpegSymlink = "\(symlinkDir)/ffmpeg"
        let ffprobeSymlink = "\(symlinkDir)/ffprobe"
        let go2rtcSymlink = config.go2rtcPath.contains(where: \.isWhitespace) ? "\(symlinkDir)/go2rtc" : nil

        let env = BackendEnvironment.make(
            BackendEnvironmentConfig(
                dataDirectory: config.dataDirectory,
                webrtcPort: config.webrtcPort,
                webrtcBind: config.webrtcBind,
                ffmpegPath: ffmpegSymlink,
                ffprobePath: ffprobeSymlink,
                go2rtcPath: go2rtcSymlink ?? config.go2rtcPath,
                version: config.version,
                appSecret: config.appSecret,
                bundleResourcesBinPath: config.bundleResourcesBinPath,
                homeDirectory: config.homeDirectory,
                temporaryDirectory: config.temporaryDirectory
            )
        )

        var arguments: [String] = [
            config.pythonPath,
            "-I",
            "-B",
            config.launchPyPath,
            "script",
            "guardian.py",
            String(config.appPID),
            String(config.graceSeconds),
            "--",
            config.pythonPath,
            "-I",
            "-B",
            config.launchPyPath,
            "script",
            "serve.py",
            "--port",
            String(config.serverPort),
            "--bind",
            "127.0.0.1",
        ]

        let wildcards: Set<String> = ["0.0.0.0", "::", "[::]", "*"]
        if let lan = config.lanBindAddress, !lan.isEmpty, lan != "127.0.0.1", !wildcards.contains(lan) {
            arguments.append("--bind")
            arguments.append(lan)
        }

        return GuardianLaunchSpec(
            arguments: arguments,
            environment: env,
            ffmpegSymlinkPath: ffmpegSymlink,
            ffprobeSymlinkPath: ffprobeSymlink,
            go2rtcSymlinkPath: go2rtcSymlink
        )
    }
}

#if DEBUG
public enum DevBackendOverride {
    public static let environmentKey: String = "SENTINEL_EYE_DEV_BACKEND_URL"

    public static func parse(from environment: [String: String]) -> URL? {
        guard let raw = environment[environmentKey], !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else {
            return nil
        }

        let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]
        guard loopbackHosts.contains(host) else {
            return nil
        }
        return url
    }
}
#endif
