import Foundation

/// Errors raised when a cached or supplied recorder UTC offset cannot be used.
public enum TimeFormatError: Error, Equatable, Sendable {
    case staleOffset(ageSeconds: Int)
    case futureOffsetTimestamp(skewSeconds: Int)
    case invalidOffsetMinutes(Int)
}

/// Broken-down local wall-clock fields in a fixed UTC offset (matches `web/js/dvrtime.js`).
public struct RecorderDateParts: Equatable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int
    public let hour: Int
    public let minute: Int
    public let second: Int

    public init(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) {
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
        self.second = second
    }
}

/// A formatted recorder-local timestamp with optional zone tag and Mac-local equivalent.
public struct FormattedRecorderTime: Equatable, Sendable {
    public let text: String
    public let zoneTag: String?
    public let macLocalEquivalent: String?
    public let unconfirmed: Bool

    public init(text: String, zoneTag: String?, macLocalEquivalent: String?, unconfirmed: Bool = false) {
        self.text = text
        self.zoneTag = zoneTag
        self.macLocalEquivalent = macLocalEquivalent
        self.unconfirmed = unconfirmed
    }
}

/// A half-open `[start, end)` day range in recorder-local time.
public struct RecorderDayRange: Equatable, Sendable {
    public let start: Date
    public let end: Date

    public init(start: Date, end: Date) {
        self.start = start
        self.end = end
    }
}

/// Cached recorder UTC offset and the timestamp when it was fetched (AC-232 / L-006).
public struct RecorderOffsetCache: Equatable, Sendable {
    public static let maxDisplayAgeSeconds: TimeInterval = 86_400
    public static let maxFutureSkewSeconds: TimeInterval = 300
    public static let minOffsetMinutes: Int = -840
    public static let maxOffsetMinutes: Int = 840

    public let offsetMinutes: Int
    public let fetchedAt: Date

    public init(offsetMinutes: Int, fetchedAt: Date) {
        self.offsetMinutes = offsetMinutes
        self.fetchedAt = fetchedAt
    }

    public func ageSeconds(at now: Date) -> TimeInterval {
        now.timeIntervalSince(fetchedAt)
    }

    public func isValidForDisplay(at now: Date) -> Bool {
        guard TimeFormat.isValidOffset(minutes: offsetMinutes) else { return false }
        let age = ageSeconds(at: now)
        return age >= -Self.maxFutureSkewSeconds && age < Self.maxDisplayAgeSeconds
    }

    public func displayOffsetMinutes(at now: Date) throws -> Int {
        guard TimeFormat.isValidOffset(minutes: offsetMinutes) else {
            throw TimeFormatError.invalidOffsetMinutes(offsetMinutes)
        }
        let age = ageSeconds(at: now)
        if age < -Self.maxFutureSkewSeconds {
            throw TimeFormatError.futureOffsetTimestamp(skewSeconds: Int(ceil(-age)))
        }
        if age >= Self.maxDisplayAgeSeconds {
            throw TimeFormatError.staleOffset(ageSeconds: Int(age))
        }
        return offsetMinutes
    }

    public func evidenceOffsetMinutes(at now: Date, refreshed: Bool) throws -> Int {
        let valid = try displayOffsetMinutes(at: now)
        guard refreshed else {
            throw TimeFormatError.staleOffset(ageSeconds: Int(ageSeconds(at: now)))
        }
        return valid
    }
}

/// Pure helpers for formatting and converting timestamps in the recorder's UTC offset.
///
/// Never defaults to UTC or the Mac's local time zone when the recorder offset is unknown or invalid.
public enum TimeFormat: Sendable {
    public static let waitingPlaceholder = "Waiting for recorder time\u{2026}"
    public static let unconfirmedSuffix = "not confirmed"

    private static let utcTimeZone = TimeZone(secondsFromGMT: 0)!
    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utcTimeZone
        return calendar
    }()

    public static func isValidOffset(minutes: Int) -> Bool {
        minutes >= RecorderOffsetCache.minOffsetMinutes && minutes <= RecorderOffsetCache.maxOffsetMinutes
    }

    public static func formatOffset(_ minutes: Int) -> String? {
        guard isValidOffset(minutes: minutes) else { return nil }
        let sign = minutes < 0 ? "-" : "+"
        let magnitude = abs(minutes)
        return String(format: "UTC%@%02d:%02d", sign, magnitude / 60, magnitude % 60)
    }

    public static func zoneTag(offsetMinutes: Int) -> String? {
        guard let offset = formatOffset(offsetMinutes) else { return nil }
        return "Recorder time, \(offset)"
    }

    public static func parts(fromEpoch epoch: TimeInterval, offsetMinutes: Int) -> RecorderDateParts {
        let shifted = Date(timeIntervalSince1970: epoch + TimeInterval(offsetMinutes * 60))
        let components = utcCalendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: shifted
        )
        return RecorderDateParts(
            year: components.year!,
            month: components.month!,
            day: components.day!,
            hour: components.hour!,
            minute: components.minute!,
            second: components.second!
        )
    }

    public static func epoch(fromParts parts: RecorderDateParts, offsetMinutes: Int) -> TimeInterval {
        let components = DateComponents(
            calendar: utcCalendar,
            timeZone: utcTimeZone,
            year: parts.year,
            month: parts.month,
            day: parts.day,
            hour: parts.hour,
            minute: parts.minute,
            second: parts.second
        )
        return utcCalendar.date(from: components)!.timeIntervalSince1970 - TimeInterval(offsetMinutes * 60)
    }

    public static func differsFromMacZone(recorderOffsetMinutes: Int, at instant: Date, macTimeZone: TimeZone) -> Bool {
        macTimeZone.secondsFromGMT(for: instant) != recorderOffsetMinutes * 60
    }

    public static func formatDateTime(
        _ instant: Date,
        recorderOffsetMinutes: Int?,
        macTimeZone: TimeZone,
        unconfirmed: Bool = false
    ) -> FormattedRecorderTime? {
        formatInstant(
            instant,
            recorderOffsetMinutes: recorderOffsetMinutes,
            macTimeZone: macTimeZone,
            unconfirmed: unconfirmed,
            render: dateTimeString
        )
    }

    public static func formatTime(
        _ instant: Date,
        recorderOffsetMinutes: Int?,
        macTimeZone: TimeZone,
        unconfirmed: Bool = false
    ) -> FormattedRecorderTime? {
        formatInstant(
            instant,
            recorderOffsetMinutes: recorderOffsetMinutes,
            macTimeZone: macTimeZone,
            unconfirmed: unconfirmed,
            render: timeString
        )
    }

    public static func formatDate(
        _ instant: Date,
        recorderOffsetMinutes: Int?,
        macTimeZone: TimeZone,
        unconfirmed: Bool = false
    ) -> FormattedRecorderTime? {
        formatInstant(
            instant,
            recorderOffsetMinutes: recorderOffsetMinutes,
            macTimeZone: macTimeZone,
            unconfirmed: unconfirmed,
            render: dateString
        )
    }

    public static func formatRange(
        start: Date,
        end: Date,
        recorderOffsetMinutes: Int?,
        macTimeZone: TimeZone,
        unconfirmed: Bool = false
    ) -> FormattedRecorderTime? {
        guard let offset = recorderOffsetMinutes, isValidOffset(minutes: offset) else { return nil }
        let recStart = parts(fromEpoch: start.timeIntervalSince1970, offsetMinutes: offset)
        let recEnd = parts(fromEpoch: end.timeIntervalSince1970, offsetMinutes: offset)
        let text = rangeString(start: recStart, end: recEnd)

        guard differsFromMacZone(recorderOffsetMinutes: offset, at: start, macTimeZone: macTimeZone) else {
            return FormattedRecorderTime(text: text, zoneTag: nil, macLocalEquivalent: nil, unconfirmed: unconfirmed)
        }
        let macStart = macParts(start, timeZone: macTimeZone)
        let macEnd = macParts(end, timeZone: macTimeZone)
        return FormattedRecorderTime(
            text: text,
            zoneTag: zoneTag(offsetMinutes: offset),
            macLocalEquivalent: rangeString(start: macStart, end: macEnd),
            unconfirmed: unconfirmed
        )
    }

    public static func formatRelative(event: Date, now: Date) -> String {
        let elapsed = Int(floor(now.timeIntervalSince(event)))
        if elapsed < 60 { return "just now" }
        if elapsed < 3_600 {
            let minutes = elapsed / 60
            return minutes == 1 ? "1 minute ago" : "\(minutes) minutes ago"
        }
        if elapsed < 86_400 {
            let hours = elapsed / 3_600
            return hours == 1 ? "1 hour ago" : "\(hours) hours ago"
        }
        let days = elapsed / 86_400
        return days == 1 ? "1 day ago" : "\(days) days ago"
    }

    public static func startOfRecorderDay(for instant: Date, recorderOffsetMinutes: Int?) -> Date? {
        guard let offset = recorderOffsetMinutes, isValidOffset(minutes: offset) else { return nil }
        let p = parts(fromEpoch: instant.timeIntervalSince1970, offsetMinutes: offset)
        let midnight = RecorderDateParts(year: p.year, month: p.month, day: p.day, hour: 0, minute: 0, second: 0)
        return Date(timeIntervalSince1970: epoch(fromParts: midnight, offsetMinutes: offset))
    }

    public static func dayPresetRange(daysAgo: Int, now: Date, recorderOffsetMinutes: Int?) -> RecorderDayRange? {
        guard let todayStart = startOfRecorderDay(for: now, recorderOffsetMinutes: recorderOffsetMinutes) else {
            return nil
        }
        let start = todayStart.addingTimeInterval(-TimeInterval(daysAgo) * 86_400)
        return RecorderDayRange(start: start, end: start.addingTimeInterval(86_400))
    }

    public static func parseISO8601(_ string: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: string) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }

    private static func formatInstant(
        _ instant: Date,
        recorderOffsetMinutes: Int?,
        macTimeZone: TimeZone,
        unconfirmed: Bool,
        render: (RecorderDateParts) -> String
    ) -> FormattedRecorderTime? {
        guard let offset = recorderOffsetMinutes, isValidOffset(minutes: offset) else { return nil }
        let recParts = parts(fromEpoch: instant.timeIntervalSince1970, offsetMinutes: offset)
        let text = render(recParts)

        guard differsFromMacZone(recorderOffsetMinutes: offset, at: instant, macTimeZone: macTimeZone) else {
            return FormattedRecorderTime(text: text, zoneTag: nil, macLocalEquivalent: nil, unconfirmed: unconfirmed)
        }
        return FormattedRecorderTime(
            text: text,
            zoneTag: zoneTag(offsetMinutes: offset),
            macLocalEquivalent: render(macParts(instant, timeZone: macTimeZone)),
            unconfirmed: unconfirmed
        )
    }

    private static func macParts(_ instant: Date, timeZone: TimeZone) -> RecorderDateParts {
        parts(fromEpoch: instant.timeIntervalSince1970, offsetMinutes: timeZone.secondsFromGMT(for: instant) / 60)
    }

    private static func rangeString(start: RecorderDateParts, end: RecorderDateParts) -> String {
        let sameDay = start.year == end.year && start.month == end.month && start.day == end.day
        let endText = sameDay ? timeString(end) : dateTimeString(end)
        return "\(dateTimeString(start)) \u{2013} \(endText)"
    }

    private static func dateTimeString(_ p: RecorderDateParts) -> String {
        String(format: "%04d-%02d-%02d %02d:%02d:%02d", p.year, p.month, p.day, p.hour, p.minute, p.second)
    }

    private static func timeString(_ p: RecorderDateParts) -> String {
        String(format: "%02d:%02d:%02d", p.hour, p.minute, p.second)
    }

    private static func dateString(_ p: RecorderDateParts) -> String {
        String(format: "%04d-%02d-%02d", p.year, p.month, p.day)
    }
}
