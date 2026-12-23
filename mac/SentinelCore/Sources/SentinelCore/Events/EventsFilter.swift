// The Events filters (AC-501, F-090; web/js/events.js:18-29,77-141,203-232): cameras, kinds and a range.

import Foundation

public enum EventKindFilter: String, CaseIterable, Sendable {
    case motion, line, tamper, videoloss, bookmark

    public var label: String {
        switch self {
        case .motion: "Motion"
        case .line: "Line cross"
        case .tamper: "Tamper"
        case .videoloss: "Video loss"
        case .bookmark: "Bookmark"
        }
    }

    /// The stored kinds this chip stands for: intrusion is shown as line crossing.
    var queryValues: [String] {
        self == .line ? ["line", "intrusion"] : [rawValue]
    }
}

public enum EventsRangePreset: CaseIterable, Sendable {
    case today, last24h, last7d, custom

    public var label: String {
        switch self {
        case .today: "Today"
        case .last24h: "24h"
        case .last7d: "7d"
        case .custom: "Custom"
        }
    }
}

/// At least one camera and one kind always stay on: "search nothing" would read as "no events".
public struct EventsFilter: Equatable, Sendable {
    public private(set) var selectedCameraIDs: Set<String>
    public private(set) var kinds = Set(EventKindFilter.allCases)
    public private(set) var preset = EventsRangePreset.last24h
    private var customFrom: Date
    private var customTo: Date

    public init(cameras: [ChannelDTO], now: Date) {
        selectedCameraIDs = Set(cameras.map(\.id))
        customFrom = now.addingTimeInterval(-86_400)
        customTo = now
    }

    /// The custom range as last applied, for the date pickers.
    public var customRange: (from: Date, to: Date) { (customFrom, customTo) }

    /// The enabled cameras in `display.order`; one the order doesn't name yet goes last, as the server does.
    public static func orderedCameras(_ channels: [ChannelDTO], order: [String]) -> [ChannelDTO] {
        let enabled = channels.filter(\.enabled)
        let map = ChannelMap(channels: enabled)
        let listed = order.compactMap(map.channel(forID:))
        return listed + enabled.filter { !order.contains($0.id) }
    }

    public mutating func toggleCamera(_ id: String) {
        if !selectedCameraIDs.contains(id) {
            selectedCameraIDs.insert(id)
        } else if selectedCameraIDs.count > 1 {
            selectedCameraIDs.remove(id)
        }
    }

    public mutating func toggleKind(_ kind: EventKindFilter) {
        if !kinds.contains(kind) {
            kinds.insert(kind)
        } else if kinds.count > 1 {
            kinds.remove(kind)
        }
    }

    public mutating func selectAllCameras(_ cameras: [ChannelDTO]) {
        selectedCameraIDs = Set(cameras.map(\.id))
    }

    /// Follows a change of the camera list: cameras that are gone drop out, and if none is left, all are on.
    public mutating func reconcile(from old: [ChannelDTO], to cameras: [ChannelDTO]) {
        let ids = Set(cameras.map(\.id))
        let hadAll = old.allSatisfy { selectedCameraIDs.contains($0.id) }
        selectedCameraIDs.formIntersection(ids)
        if hadAll || selectedCameraIDs.isEmpty { selectedCameraIDs = ids }
    }

    public mutating func setPreset(_ preset: EventsRangePreset) {
        self.preset = preset
    }

    /// Nil when applied, else why not.
    public mutating func applyCustomRange(from: Date, to: Date) -> String? {
        guard to > from else { return "The end has to be after the start." }
        customFrom = from
        customTo = to
        preset = .custom
        return nil
    }

    /// Nil when "Today" can't be told yet: the recorder's midnight is never guessed.
    public func queryItems(cameras: [ChannelDTO], now: Date, recorderOffsetMinutes: Int?) -> [(String, String)]? {
        let start: Date
        var end = now
        switch preset {
        case .today:
            guard let midnight = TimeFormat.startOfRecorderDay(for: now, recorderOffsetMinutes: recorderOffsetMinutes)
            else { return nil }
            start = midnight
        case .last24h:
            start = now.addingTimeInterval(-86_400)
        case .last7d:
            start = now.addingTimeInterval(-7 * 86_400)
        case .custom:
            (start, end) = (customFrom, customTo)
        }
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        var query = [("start_utc", start.formatted(format)), ("end_utc", end.formatted(format))]
        let selected = cameras.filter { selectedCameraIDs.contains($0.id) }
        if selected.count < cameras.count {
            query += selected.map { ("channel", String($0.channel)) }
        }
        if kinds.count < EventKindFilter.allCases.count {
            query += EventKindFilter.allCases.filter(kinds.contains).flatMap(\.queryValues).map { ("kind", $0) }
        }
        return query
    }

    /// How many of cameras, kinds and range are narrowed from the default, for the Filters button.
    public func activeFilterCount(cameras: [ChannelDTO]) -> Int {
        let narrowed = [
            !cameras.allSatisfy { selectedCameraIDs.contains($0.id) },
            kinds.count < EventKindFilter.allCases.count,
            preset != .last24h,
        ]
        return narrowed.filter { $0 }.count
    }

    /// Identifies the search for the session cache; it moves with the filters, not with the clock.
    public var cacheKey: String {
        let range = preset == .custom ? "\(customFrom.timeIntervalSince1970)-\(customTo.timeIntervalSince1970)" : ""
        return "\(preset)|\(range)|\(selectedCameraIDs.sorted())|\(kinds.map(\.rawValue).sorted())"
    }
}
