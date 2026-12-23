// What an event shows: date label, roll-off tag, card texts, search and Open in Playback (AC-503..AC-505;
// web/js/events.js:306-364, web/js/retention.js).

import Foundation

public enum EventWhen {
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// "Today · 23:50:28", "Yesterday · …" or "Oct 1 · …", all in the recorder's clock.
    public static func label(startUtc: Date, now: Date, recorderOffsetMinutes: Int) -> String {
        let parts = TimeFormat.parts(fromEpoch: startUtc.timeIntervalSince1970, offsetMinutes: recorderOffsetMinutes)
        let dayNumber = { (date: Date) in
            floor((date.timeIntervalSince1970 + Double(recorderOffsetMinutes) * 60) / 86_400)
        }
        let day: String
        switch dayNumber(now) - dayNumber(startUtc) {
        case 0: day = "Today"
        case 1: day = "Yesterday"
        default: day = "\(monthName(parts.month)) \(parts.day)"
        }
        return day + String(format: " · %02d:%02d:%02d", parts.hour, parts.minute, parts.second)
    }

    static func monthName(_ month: Int) -> String {
        months.indices.contains(month - 1) ? months[month - 1] : ""
    }
}

/// Footage the recorder has overwritten, or will within three days (web/js/retention.js).
public struct EventRollOff: Equatable, Sendable {
    public let text: String
    public let tooltip: String
    public let isGone: Bool

    private static let warnDays = 3.0

    public static func tag(eventStart: Date, oldest: Date?) -> EventRollOff? {
        guard let oldest else { return nil }
        let days = eventStart.timeIntervalSince(oldest) / 86_400
        if days < 0 {
            return EventRollOff(
                text: "Footage overwritten",
                tooltip: "The recorder no longer has this footage — its disk loops.",
                isGone: true
            )
        }
        guard days <= warnDays else { return nil }
        let whole = Int(days.rounded())
        let phrase = days < 1 ? "in less than a day" : "in about \(whole) day\(whole == 1 ? "" : "s")"
        return EventRollOff(
            text: "Overwritten \(phrase)",
            tooltip: "The recorder overwrites its oldest footage first — export it from Playback to keep it.",
            isGone: false
        )
    }
}

enum EventKindText {
    static func label(_ kind: String) -> String {
        if kind == "intrusion" { return "Intrusion" }
        return EventKindFilter(rawValue: kind)?.label ?? kind
    }
}

private struct BookmarkAttributes: Decodable {
    let bookmarkID: Int?
    let title: String?
    let note: String?
    let author: String?

    enum CodingKeys: String, CodingKey {
        case bookmarkID = "bookmark_id"
        case title, note, author
    }

    init?(_ event: EventDTO) {
        guard event.kind == "bookmark", let json = event.attrsJson,
              let decoded = try? JSONDecoder().decode(Self.self, from: Data(json.utf8))
        else { return nil }
        self = decoded
    }
}

public struct EventRow: Equatable, Sendable, Identifiable {
    public static let cameraNotEnabled = "This camera is not enabled"

    public let id: Int
    public let cameraName: String
    public let kindLabel: String
    public let whenText: String
    public let durationText: String
    public let title: String?
    public let bookmarkID: Int?
    public let rollOff: EventRollOff?
    /// Nil when no enabled camera has the event's channel.
    public let playbackRoute: AppRoute?
    private let searchText: String

    public init(
        event: EventDTO, cameras: [ChannelDTO], now: Date, recorderOffsetMinutes: Int?, retention: RetentionDTO?
    ) {
        let camera = cameras.first { $0.enabled && $0.channel == event.channel }
        let start = TimeFormat.parseISO8601(event.startUtc)
        let attributes = BookmarkAttributes(event)

        id = event.id
        cameraName = camera.map { $0.name.isEmpty ? "Camera \($0.channel)" : $0.name } ?? "Channel \(event.channel)"
        kindLabel = EventKindText.label(event.kind)
        if let start, let offset = recorderOffsetMinutes, TimeFormat.isValidOffset(minutes: offset) {
            whenText = EventWhen.label(startUtc: start, now: now, recorderOffsetMinutes: offset)
        } else {
            whenText = TimeFormat.waitingPlaceholder
        }
        let seconds = max(0, (TimeFormat.parseISO8601(event.endUtc) ?? .distantPast)
            .timeIntervalSince(start ?? .distantFuture))
        if seconds < 1 {
            durationText = ""
        } else if seconds < 60 {
            durationText = "\(Int(seconds.rounded())) s"
        } else {
            durationText = "\(Int((seconds / 60).rounded())) min"
        }
        title = attributes?.title.flatMap { $0.isEmpty ? nil : $0 }
        bookmarkID = attributes?.bookmarkID
        rollOff = start.flatMap { EventRollOff.tag(eventStart: $0, oldest: retention?.oldest(channel: event.channel)) }
        if let camera, let start {
            // A few seconds of lead-in.
            let epoch = max(0, Int(floor(start.timeIntervalSince1970)) - 3)
            playbackRoute = .playback(cameraID: camera.id, epochSeconds: epoch)
        } else {
            playbackRoute = nil
        }
        searchText = [
            cameraName, kindLabel, attributes?.title ?? "", attributes?.note ?? "", attributes?.author ?? "", whenText,
        ].joined(separator: " ").lowercased()
    }

    /// Every word must appear somewhere in the row.
    public func matches(_ search: String) -> Bool {
        search.lowercased().split(whereSeparator: \.isWhitespace).allSatisfy { searchText.contains($0) }
    }
}
