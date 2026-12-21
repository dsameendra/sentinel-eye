import Foundation

public struct BackendEnvironmentConfig: Sendable, Equatable {
    public let dataDirectory: String
    public let webrtcPort: UInt16
    public let webrtcBind: String
    public let ffmpegPath: String
    public let ffprobePath: String
    public let go2rtcPath: String
    public let version: String
    public let appSecret: String
    public let bundleResourcesBinPath: String
    public let homeDirectory: String
    public let temporaryDirectory: String

    public init(
        dataDirectory: String,
        webrtcPort: UInt16,
        webrtcBind: String,
        ffmpegPath: String,
        ffprobePath: String,
        go2rtcPath: String,
        version: String,
        appSecret: String,
        bundleResourcesBinPath: String,
        homeDirectory: String,
        temporaryDirectory: String
    ) {
        self.dataDirectory = dataDirectory
        self.webrtcPort = webrtcPort
        self.webrtcBind = webrtcBind
        self.ffmpegPath = ffmpegPath
        self.ffprobePath = ffprobePath
        self.go2rtcPath = go2rtcPath
        self.version = version
        self.appSecret = appSecret
        self.bundleResourcesBinPath = bundleResourcesBinPath
        self.homeDirectory = homeDirectory
        self.temporaryDirectory = temporaryDirectory
    }
}

public enum BackendEnvironment {
    public static let allowedKeys: Set<String> = [
        "SENTINEL_DATA",
        "SENTINEL_WEBRTC_PORT",
        "SENTINEL_WEBRTC_BIND",
        "SENTINEL_FFMPEG",
        "SENTINEL_FFPROBE",
        "SENTINEL_GO2RTC",
        "SENTINEL_VERSION",
        "SENTINEL_APP_SECRET",
        "PATH",
        "SENTINEL_APP_MODE",
        "HOME",
        "TMPDIR",
        "LANG",
    ]

    /// Builds a clean allow-listed environment dictionary from scratch without
    /// reading the parent process environment.
    public static func make(_ config: BackendEnvironmentConfig) -> [String: String] {
        [
            "SENTINEL_DATA": config.dataDirectory,
            "SENTINEL_WEBRTC_PORT": String(config.webrtcPort),
            "SENTINEL_WEBRTC_BIND": config.webrtcBind,
            "SENTINEL_FFMPEG": config.ffmpegPath,
            "SENTINEL_FFPROBE": config.ffprobePath,
            "SENTINEL_GO2RTC": config.go2rtcPath,
            "SENTINEL_VERSION": config.version,
            "SENTINEL_APP_SECRET": config.appSecret,
            "PATH": config.bundleResourcesBinPath,
            "SENTINEL_APP_MODE": "1",
            "HOME": config.homeDirectory,
            "TMPDIR": config.temporaryDirectory,
            "LANG": "en_US.UTF-8",
        ]
    }
}
