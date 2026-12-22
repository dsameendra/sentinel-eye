// U-67 / M100 targeted mutation-kill tests for TimeFormat.swift.
//
// Kills the 6 surviving mutants identified in the M100 mutation run:
//   - M12 (TimeFormat.swift:86):  futureOffsetTimestamp ceil -> floor on fractional skew (-300.1 s -> 301)
//   - M27 (TimeFormat.swift:233): formatRange unconfirmed pass-through when recorder offset differs from Mac zone
//   - M28 (TimeFormat.swift:238): formatRelative floor -> ceil on fractional elapsed (59.5 s -> "just now")
//   - M42 (TimeFormat.swift:296): formatInstant (dateTime/time/date) unconfirmed pass-through when zones differ
//   - M43 (TimeFormat.swift:305): formatRange sameDay check requires matching year (2025-03-10 -> 2026-03-10)
//   - M44 (TimeFormat.swift:305): formatRange sameDay check requires matching month (2026-03-10 -> 2026-04-10)

import Foundation
import Testing

@testable import SentinelCore

private let mutUtcTZ = TimeZone(secondsFromGMT: 0)!
private let mutLaWinterTZ = TimeZone(secondsFromGMT: -480 * 60)!

@Suite("TimeFormat: M100 mutation killers")
struct TimeFormatMutationTests {
    @Test("M12: fractional future skew (-300.1 s) rounds up to 301 via ceil")
    func m12FractionalFutureSkewCeils() {
        let now = Date(timeIntervalSince1970: 1_766_376_000)
        let cache = RecorderOffsetCache(offsetMinutes: 330, fetchedAt: now.addingTimeInterval(300.1))

        #expect(cache.isValidForDisplay(at: now) == false)
        #expect(throws: TimeFormatError.futureOffsetTimestamp(skewSeconds: 301)) {
            try cache.displayOffsetMinutes(at: now)
        }
    }

    @Test("M27: formatRange preserves unconfirmed == true when recorder offset differs from Mac zone")
    func m27FormatRangeUnconfirmedDifferentZone() {
        let start = TimeFormat.parseISO8601("2026-12-22T14:00:00Z")!
        let end = start.addingTimeInterval(300)

        let range = TimeFormat.formatRange(
            start: start,
            end: end,
            recorderOffsetMinutes: 330,
            macTimeZone: mutLaWinterTZ,
            unconfirmed: true
        )!

        #expect(range.zoneTag == "Recorder time, UTC+05:30")
        #expect(range.macLocalEquivalent != nil)
        #expect(range.unconfirmed == true)
    }

    @Test("M28: formatRelative with fractional elapsed 59.5 s floors to 'just now'")
    func m28FormatRelativeFractionalElapsedFloors() {
        let now = Date(timeIntervalSince1970: 1_766_376_000)
        let event = now.addingTimeInterval(-59.5)

        #expect(TimeFormat.formatRelative(event: event, now: now) == "just now")
    }

    @Test("M42: formatDateTime, formatTime, and formatDate preserve unconfirmed == true when zones differ")
    func m42FormatInstantUnconfirmedDifferentZone() {
        let instant = TimeFormat.parseISO8601("2026-12-22T14:00:05Z")!

        let dt = TimeFormat.formatDateTime(instant, recorderOffsetMinutes: 330, macTimeZone: mutLaWinterTZ, unconfirmed: true)!
        #expect(dt.zoneTag == "Recorder time, UTC+05:30")
        #expect(dt.macLocalEquivalent != nil)
        #expect(dt.unconfirmed == true)

        let t = TimeFormat.formatTime(instant, recorderOffsetMinutes: 330, macTimeZone: mutLaWinterTZ, unconfirmed: true)!
        #expect(t.zoneTag == "Recorder time, UTC+05:30")
        #expect(t.macLocalEquivalent != nil)
        #expect(t.unconfirmed == true)

        let d = TimeFormat.formatDate(instant, recorderOffsetMinutes: 330, macTimeZone: mutLaWinterTZ, unconfirmed: true)!
        #expect(d.zoneTag == "Recorder time, UTC+05:30")
        #expect(d.macLocalEquivalent != nil)
        #expect(d.unconfirmed == true)
    }

    @Test("M43: formatRange spanning different years with same month and day renders full end date")
    func m43FormatRangeDifferentYearsSameMonthDay() {
        let start = TimeFormat.parseISO8601("2025-03-10T10:00:00Z")!
        let end = TimeFormat.parseISO8601("2026-03-10T11:00:00Z")!

        let range = TimeFormat.formatRange(
            start: start,
            end: end,
            recorderOffsetMinutes: 0,
            macTimeZone: mutUtcTZ
        )!

        #expect(range.text == "2025-03-10 10:00:00 \u{2013} 2026-03-10 11:00:00")
    }

    @Test("M44: formatRange spanning different months with same year and day renders full end date")
    func m44FormatRangeDifferentMonthsSameYearDay() {
        let start = TimeFormat.parseISO8601("2026-03-10T10:00:00Z")!
        let end = TimeFormat.parseISO8601("2026-04-10T11:00:00Z")!

        let range = TimeFormat.formatRange(
            start: start,
            end: end,
            recorderOffsetMinutes: 0,
            macTimeZone: mutUtcTZ
        )!

        #expect(range.text == "2026-03-10 10:00:00 \u{2013} 2026-04-10 11:00:00")
    }
}
