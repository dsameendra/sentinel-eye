import Foundation

/// Frame-rate setting matching the backend's `number | "auto"` union.
public enum FPSValue: Codable, Equatable, Sendable {
    case auto
    case numeric(Double)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let stringValue = try? container.decode(String.self) {
            if stringValue == "auto" {
                self = .auto
                return
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected \"auto\" or a number for FPSValue, got \"\(stringValue)\""
            )
        }
        if let number = try? container.decode(Double.self) {
            self = .numeric(number)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Expected \"auto\" or a number for FPSValue"
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .auto:
            try container.encode("auto")
        case let .numeric(value):
            try container.encode(value)
        }
    }
}

/// Camera channel entry from `GET /api/settings`.
public struct ChannelDTO: Codable, Equatable, Sendable {
    public let id: String
    public let channel: Int
    public let name: String
    public let enabled: Bool
    public let subFps: FPSValue
    public let mainFps: FPSValue
    public let subPath: String
    public let mainPath: String
    public let aspect: String
    public let playbackPath: String

    enum CodingKeys: String, CodingKey {
        case id
        case channel
        case name
        case enabled
        case subFps = "sub_fps"
        case mainFps = "main_fps"
        case subPath = "sub_path"
        case mainPath = "main_path"
        case aspect
        case playbackPath = "playback_path"
    }

    public init(
        id: String,
        channel: Int,
        name: String,
        enabled: Bool,
        subFps: FPSValue,
        mainFps: FPSValue,
        subPath: String,
        mainPath: String,
        aspect: String,
        playbackPath: String
    ) {
        self.id = id
        self.channel = channel
        self.name = name
        self.enabled = enabled
        self.subFps = subFps
        self.mainFps = mainFps
        self.subPath = subPath
        self.mainPath = mainPath
        self.aspect = aspect
        self.playbackPath = playbackPath
    }
}

/// Full recorder connection settings returned to admins from `GET /api/settings`.
public struct ConnectionDTO: Codable, Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable
{
    public let host: String
    public let httpPort: Int
    public let rtspPort: Int
    public let username: String
    public let password: String
    public let encrypted: Bool
    public let key: String
    public let channelZero: Bool
    public let channelZeroPath: String

    public var description: String {
        "ConnectionDTO(host: \(host), httpPort: \(httpPort), rtspPort: \(rtspPort), username: \(username), "
            + "password: <redacted>, encrypted: \(encrypted), key: <redacted>, channelZero: \(channelZero), "
            + "channelZeroPath: \(channelZeroPath))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "host": host, "httpPort": httpPort, "rtspPort": rtspPort, "username": username,
            "password": "<redacted>", "encrypted": encrypted, "key": "<redacted>",
            "channelZero": channelZero, "channelZeroPath": channelZeroPath,
        ], displayStyle: .struct)
    }

    enum CodingKeys: String, CodingKey {
        case host
        case httpPort = "http_port"
        case rtspPort = "rtsp_port"
        case username
        case password
        case encrypted
        case key
        case channelZero = "channel_zero"
        case channelZeroPath = "channel_zero_path"
    }

    public init(
        host: String,
        httpPort: Int,
        rtspPort: Int,
        username: String,
        password: String,
        encrypted: Bool,
        key: String,
        channelZero: Bool,
        channelZeroPath: String
    ) {
        self.host = host
        self.httpPort = httpPort
        self.rtspPort = rtspPort
        self.username = username
        self.password = password
        self.encrypted = encrypted
        self.key = key
        self.channelZero = channelZero
        self.channelZeroPath = channelZeroPath
    }
}

/// Redacted recorder connection settings returned to non-admins from `GET /api/settings`.
public struct RedactedConnectionDTO: Codable, Equatable, Sendable {
    public let channelZero: Bool
    public let configured: Bool

    enum CodingKeys: String, CodingKey {
        case channelZero = "channel_zero"
        case configured
    }

    public init(channelZero: Bool, configured: Bool) {
        self.channelZero = channelZero
        self.configured = configured
    }
}

/// Either full admin connection settings or the non-admin redacted summary.
public enum ConnectionStateDTO: Codable, Equatable, Sendable {
    case full(ConnectionDTO)
    case redacted(RedactedConnectionDTO)

    private enum ProbeKeys: String, CodingKey {
        case configured
        case host
    }

    public init(from decoder: any Decoder) throws {
        let probe = try decoder.container(keyedBy: ProbeKeys.self)
        if probe.contains(.configured), !probe.contains(.host) {
            self = .redacted(try RedactedConnectionDTO(from: decoder))
        } else {
            self = .full(try ConnectionDTO(from: decoder))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case let .full(connection):
            try connection.encode(to: encoder)
        case let .redacted(redacted):
            try redacted.encode(to: encoder)
        }
    }
}

/// Display preferences matching `settings_schema.json`.
public struct DisplayDTO: Codable, Equatable, Sendable {
    public let layout: String
    public let quality: String
    public let mainCodec: String
    public let fit: String
    public let rotateSeconds: Int
    public let theme: String
    public let order: [String]
    public let controlsAutohideSec: Double
    public let snapshotQuality: Double
    public let enhanceDefaultMode: String
    public let enhanceDefaultPreset: String
    public let enhanceDefaultFidelity: Double
    public let enhanceFaceModel: String
    public let enhancePlateModel: String
    public let enhanceUpscaler: String

    enum CodingKeys: String, CodingKey {
        case layout
        case quality
        case mainCodec = "main_codec"
        case fit
        case rotateSeconds = "rotate_seconds"
        case theme
        case order
        case controlsAutohideSec = "controls_autohide_sec"
        case snapshotQuality = "snapshot_quality"
        case enhanceDefaultMode = "enhance_default_mode"
        case enhanceDefaultPreset = "enhance_default_preset"
        case enhanceDefaultFidelity = "enhance_default_fidelity"
        case enhanceFaceModel = "enhance_face_model"
        case enhancePlateModel = "enhance_plate_model"
        case enhanceUpscaler = "enhance_upscaler"
    }

    public init(
        layout: String = "3x3",
        quality: String = "auto",
        mainCodec: String = "h264",
        fit: String = "contain",
        rotateSeconds: Int = 0,
        theme: String = "auto",
        order: [String] = [],
        controlsAutohideSec: Double = 2.6,
        snapshotQuality: Double = 0.92,
        enhanceDefaultMode: String = "auto",
        enhanceDefaultPreset: String = "off",
        enhanceDefaultFidelity: Double = 0.5,
        enhanceFaceModel: String = "gfpgan-1.4",
        enhancePlateModel: String = "cct-s-v2-global-model",
        enhanceUpscaler: String = "realesrgan"
    ) {
        self.layout = layout
        self.quality = quality
        self.mainCodec = mainCodec
        self.fit = fit
        self.rotateSeconds = rotateSeconds
        self.theme = theme
        self.order = order
        self.controlsAutohideSec = controlsAutohideSec
        self.snapshotQuality = snapshotQuality
        self.enhanceDefaultMode = enhanceDefaultMode
        self.enhanceDefaultPreset = enhanceDefaultPreset
        self.enhanceDefaultFidelity = enhanceDefaultFidelity
        self.enhanceFaceModel = enhanceFaceModel
        self.enhancePlateModel = enhancePlateModel
        self.enhanceUpscaler = enhanceUpscaler
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.layout = try c.decodeIfPresent(String.self, forKey: .layout) ?? "3x3"
        self.quality = try c.decodeIfPresent(String.self, forKey: .quality) ?? "auto"
        self.mainCodec = try c.decodeIfPresent(String.self, forKey: .mainCodec) ?? "h264"
        self.fit = try c.decodeIfPresent(String.self, forKey: .fit) ?? "contain"
        self.rotateSeconds = try c.decodeIfPresent(Int.self, forKey: .rotateSeconds) ?? 0
        self.theme = try c.decodeIfPresent(String.self, forKey: .theme) ?? "auto"
        self.order = try c.decodeIfPresent([String].self, forKey: .order) ?? []
        self.controlsAutohideSec = try c.decodeIfPresent(Double.self, forKey: .controlsAutohideSec) ?? 2.6
        self.snapshotQuality = try c.decodeIfPresent(Double.self, forKey: .snapshotQuality) ?? 0.92
        self.enhanceDefaultMode = try c.decodeIfPresent(String.self, forKey: .enhanceDefaultMode) ?? "auto"
        self.enhanceDefaultPreset = try c.decodeIfPresent(String.self, forKey: .enhanceDefaultPreset) ?? "off"
        self.enhanceDefaultFidelity = try c.decodeIfPresent(Double.self, forKey: .enhanceDefaultFidelity) ?? 0.5
        self.enhanceFaceModel = try c.decodeIfPresent(String.self, forKey: .enhanceFaceModel) ?? "gfpgan-1.4"
        self.enhancePlateModel = try c.decodeIfPresent(String.self, forKey: .enhancePlateModel) ?? "cct-s-v2-global-model"
        self.enhanceUpscaler = try c.decodeIfPresent(String.self, forKey: .enhanceUpscaler) ?? "realesrgan"
    }
}

/// Top-level payload of `GET /api/settings`.
public struct SettingsDTO: Codable, Equatable, Sendable {
    public let connection: ConnectionStateDTO
    public let channels: [ChannelDTO]
    public let display: DisplayDTO

    public var isRedacted: Bool {
        if case .redacted = connection {
            return true
        }
        return false
    }

    public init(connection: ConnectionStateDTO, channels: [ChannelDTO], display: DisplayDTO) {
        self.connection = connection
        self.channels = channels
        self.display = display
    }
}

/// Recorder status fragment inside `GET /api/status`.
public struct RecorderStatusDTO: Codable, Equatable, Sendable {
    public let ok: Bool
    public let error: String?
    public let host: String?
    public let configured: Bool?
    public let reachable: Bool?
    public let liveEventsConnected: Bool?

    enum CodingKeys: String, CodingKey {
        case ok
        case error
        case host
        case configured
        case reachable
        case liveEventsConnected = "live_events_connected"
    }

    public init(
        ok: Bool,
        error: String? = nil,
        host: String? = nil,
        configured: Bool? = nil,
        reachable: Bool? = nil,
        liveEventsConnected: Bool? = nil
    ) {
        self.ok = ok
        self.error = error
        self.host = host
        self.configured = configured
        self.reachable = reachable
        self.liveEventsConnected = liveEventsConnected
    }

    /// The live backend sends `{configured, reachable, live_events_connected}` with no `ok`;
    /// when `ok` is absent it defaults to `reachable`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable)
        self.reachable = reachable
        self.configured = try c.decodeIfPresent(Bool.self, forKey: .configured)
        self.liveEventsConnected = try c.decodeIfPresent(Bool.self, forKey: .liveEventsConnected)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
        self.host = try c.decodeIfPresent(String.self, forKey: .host)
        if c.contains(.ok) {
            self.ok = try c.decode(Bool.self, forKey: .ok)
        } else {
            self.ok = reachable ?? false
        }
    }
}

/// Top-level payload of `GET /api/status`.
public struct StatusDTO: Codable, Equatable, Sendable {
    public let go2rtc: Bool
    public let recorder: RecorderStatusDTO?
    public let channels: [String]?
    public let configured: Bool?

    public var recorderHealthy: Bool? {
        guard let recorder else { return nil }
        return recorder.reachable ?? recorder.ok
    }

    public init(
        go2rtc: Bool,
        recorder: RecorderStatusDTO? = nil,
        channels: [String]? = nil,
        configured: Bool? = nil
    ) {
        self.go2rtc = go2rtc
        self.recorder = recorder
        self.channels = channels
        self.configured = configured
    }
}

/// User fragment returned by `GET /api/auth/me`.
public struct MeUserDTO: Codable, Equatable, Sendable {
    public let id: Int?
    public let username: String?
    public let kind: String?
    public let label: String?
    public let role: String?
    public let hasTotp: Bool?
    public let avatar: String?

    enum CodingKeys: String, CodingKey {
        case id
        case username
        case kind
        case label
        case role
        case hasTotp = "has_totp"
        case avatar
    }

    public init(
        id: Int? = nil,
        username: String? = nil,
        kind: String? = nil,
        label: String? = nil,
        role: String? = nil,
        hasTotp: Bool? = nil,
        avatar: String? = nil
    ) {
        self.id = id
        self.username = username
        self.kind = kind
        self.label = label
        self.role = role
        self.hasTotp = hasTotp
        self.avatar = avatar
    }
}

/// Top-level payload of `GET /api/auth/me`, matching `auth_api._me`.
public struct MeDTO: Codable, Equatable, Sendable {
    public let authEnabled: Bool
    public let via: String
    public let role: String?
    public let limited: Bool
    public let sessionId: String?
    public let user: MeUserDTO?

    enum CodingKeys: String, CodingKey {
        case authEnabled = "auth_enabled"
        case via
        case role
        case limited
        case sessionId = "session_id"
        case user
    }

    public init(
        authEnabled: Bool,
        via: String,
        role: String? = nil,
        limited: Bool,
        sessionId: String? = nil,
        user: MeUserDTO? = nil
    ) {
        self.authEnabled = authEnabled
        self.via = via
        self.role = role
        self.limited = limited
        self.sessionId = sessionId
        self.user = user
    }
}
