// The server's event, bookmark, retention and recorder-clock answers (AC-501..AC-505).

import Foundation

/// One row of `GET /api/timeline/events`, which answers a bare array.
public struct EventDTO: Codable, Equatable, Sendable, Identifiable {
    public let id: Int
    public let channel: Int
    public let kind: String
    public let startUtc: String
    public let endUtc: String
    public let attrsJson: String?

    enum CodingKeys: String, CodingKey {
        case id, channel, kind
        case startUtc = "start_utc"
        case endUtc = "end_utc"
        case attrsJson = "attrs_json"
    }

    public init(id: Int, channel: Int, kind: String, startUtc: String, endUtc: String, attrsJson: String? = nil) {
        self.id = id
        self.channel = channel
        self.kind = kind
        self.startUtc = startUtc
        self.endUtc = endUtc
        self.attrsJson = attrsJson
    }
}

/// What the Events screen needs of `GET /api/bookmarks`: who may delete which.
public struct BookmarkDTO: Decodable, Equatable, Sendable {
    public let id: Int
    public let authorUserId: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case authorUserId = "author_user_id"
    }
}

/// `GET /api/timeline/retention`: the oldest recording the recorder still has, per channel.
public struct RetentionDTO: Decodable, Equatable, Sendable {
    private struct Channel: Decodable, Equatable, Sendable {
        let oldestUtc: String?

        enum CodingKeys: String, CodingKey {
            case oldestUtc = "oldest_utc"
        }
    }

    private let channels: [String: Channel]

    /// Nil when the server doesn't know; never guessed.
    public func oldest(channel: Int) -> Date? {
        channels[String(channel)]?.oldestUtc.flatMap(TimeFormat.parseISO8601)
    }
}

/// `GET /api/timeline/tz`: the recorder's UTC offset, or nil while the server doesn't know it yet.
public struct RecorderClockDTO: Decodable, Equatable, Sendable {
    public let offsetMinutes: Int?
    public let ready: Bool?

    enum CodingKeys: String, CodingKey {
        case offsetMinutes = "offset_minutes"
        case ready
    }
}

/// The part of `GET /api/settings` a camera list needs. An operator's body has no recorder connection worth decoding
/// (app/server.py:277-281), so the screens that only name cameras don't ask for one.
public struct CameraListDTO: Decodable, Equatable, Sendable {
    public struct Order: Decodable, Equatable, Sendable {
        public let order: [String]?
    }

    public let channels: [ChannelDTO]
    public let display: Order
}
