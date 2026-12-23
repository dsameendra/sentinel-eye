import Foundation

/// The metadata of one PLAY segment (`playing` / `segment`).
public struct PlaybackSegment: Equatable, Sendable {
    public var codec: String
    public var timeSource: String
    public var approx: Bool
    public var displayFrom: Double
    public var firstUTC: Double
    public var boundS: Double?
    /// Only `playing` carries it: the feed speed the recorder granted.
    public var scale: String?

    public init(codec: String, timeSource: String, approx: Bool, displayFrom: Double, firstUTC: Double, boundS: Double?,
                scale: String? = nil) {
        self.codec = codec
        self.timeSource = timeSource
        self.approx = approx
        self.displayFrom = displayFrom
        self.firstUTC = firstUTC
        self.boundS = boundS
        self.scale = scale
    }

    /// There is no wire flag for pre-roll: a frame is pre-roll when it is older than `display_from`.
    public func isPreRoll(_ frameTime: Double) -> Bool { frameTime < displayFrom }
}

/// A JSON text message from the server.
public enum PlaybackNote: Equatable, Sendable {
    case playing(PlaybackSegment)
    case segment(PlaybackSegment)
    case feed(scale: String?, hold: Bool, refused: String?)
    case queued(busy: Int, limit: Int)
    case error(String)

    /// nil: not JSON, not an object, or no / unknown `type`.
    public static func parse(_ text: String) -> PlaybackNote? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        switch type {
        case "playing", "segment":
            guard let seg = segment(object) else { return nil }
            return type == "playing" ? .playing(seg) : .segment({ var s = seg; s.scale = nil; return s }())
        case "feed":
            var hold = false
            if let h = object["hold"] {
                guard let b = bool(h) else { return nil }
                hold = b
            }
            return .feed(scale: object["scale"] as? String, hold: hold, refused: object["refused"] as? String)
        case "queued":
            guard let busy = int(object["busy"]), let limit = int(object["limit"]) else { return nil }
            return .queued(busy: busy, limit: limit)
        case "error":
            return .error(object["message"] as? String ?? "")
        default:
            return nil
        }
    }

    private static func segment(_ o: [String: Any]) -> PlaybackSegment? {
        guard let codec = o["codec"] as? String, let source = o["time_source"] as? String,
              let from = double(o["display_from"]), let first = double(o["first_utc"]),
              PlaybackFrameParser.isUsableTime(from), PlaybackFrameParser.isUsableTime(first) else { return nil }
        var approx = false
        if let a = o["approx"] {
            guard let b = bool(a) else { return nil }
            approx = b
        }
        var bound: Double?   // null or absent: the server had no bound to give
        if let raw = o["bound_s"], !(raw is NSNull) {
            guard let d = double(raw) else { return nil }
            bound = d
        }
        return PlaybackSegment(codec: codec, timeSource: source, approx: approx, displayFrom: from, firstUTC: first,
                               boundS: bound, scale: o["scale"] as? String)
    }

    /// JSONSerialization hands numbers and booleans back as NSNumber, and `as? Bool` accepts 0 and 1, so the
    /// boolean-ness is read from the CoreFoundation type: only the JSON literals true/false are booleans.
    private static func isBoolean(_ v: Any) -> Bool { CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() }
    private static func bool(_ v: Any?) -> Bool? {
        guard let n = v as? NSNumber, isBoolean(n) else { return nil }
        return n.boolValue
    }
    private static func double(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, !isBoolean(n) else { return nil }
        return n.doubleValue
    }
    private static func int(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, !isBoolean(n) else { return nil }
        return n.intValue
    }
}

/// A JSON text message to the server (what `wcplayer.js` sends).
public enum PlaybackCommand: Equatable, Sendable {
    case seek(t: String, scale: String)
    case speed(String)
    case hold
    case resume

    private var object: [String: String] {
        switch self {
        case .seek(let t, let scale): ["type": "seek", "t": t, "scale": scale]
        case .speed(let scale): ["type": "speed", "scale": scale]
        case .hold: ["type": "hold"]
        case .resume: ["type": "resume"]
        }
    }

    public var jsonData: Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    public var jsonString: String { String(decoding: jsonData, as: UTF8.self) }
}
