// U-67 / AC-811, AC-232, M-042, L-006, F-167 (M100: 100% mutation kill rate required on TimeFormat.swift).
//
// Verifies recorder-local time presentation, UTC offset validation & formatting, cache expiry (strictly < 24 h),
// evidence-labelling refresh requirement, future clock skew rejection, DST invariance, relative strings,
// recorder-local midnight / day presets, and strict ISO-8601 parsing.
//
// Never defaults to UTC or Mac local timezone. Never reads ambient Date() or TimeZone.current inside tests.

import Foundation
import Testing

@testable import SentinelCore

private func fixedTZ(secondsFromGMT: Int) -> TimeZone {
    TimeZone(secondsFromGMT: secondsFromGMT)!
}

private let laTZ = TimeZone(identifier: "America/Los_Angeles")!
private let utcTZ = fixedTZ(secondsFromGMT: 0)
private let indiaTZ = fixedTZ(secondsFromGMT: 330 * 60)  // +05:30

// MARK: - Offset validation & formatting

@Suite("TimeFormat: Offset validation and formatting")
struct TimeFormatOffsetTests {
    @Test("isValidOffset accepts exact bounds [-840, +840] and rejects outside")
    func offsetBounds() {
        #expect(TimeFormat.isValidOffset(minutes: -840) == true)
        #expect(TimeFormat.isValidOffset(minutes: -841) == false)
        #expect(TimeFormat.isValidOffset(minutes: 840) == true)
        #expect(TimeFormat.isValidOffset(minutes: 841) == false)
        #expect(TimeFormat.isValidOffset(minutes: 0) == true)
        #expect(TimeFormat.isValidOffset(minutes: 330) == true)
        #expect(TimeFormat.isValidOffset(minutes: -480) == true)
        #expect(TimeFormat.isValidOffset(minutes: Int.min) == false)
        #expect(TimeFormat.isValidOffset(minutes: Int.max) == false)
    }

    @Test("formatOffset produces exact UTC±hh:mm strings and nil for invalid")
    func formatOffsetStrings() {
        #expect(TimeFormat.formatOffset(0) == "UTC+00:00")
        #expect(TimeFormat.formatOffset(330) == "UTC+05:30")
        #expect(TimeFormat.formatOffset(345) == "UTC+05:45")
        #expect(TimeFormat.formatOffset(600) == "UTC+10:00")
        #expect(TimeFormat.formatOffset(840) == "UTC+14:00")
        #expect(TimeFormat.formatOffset(-480) == "UTC-08:00")
        #expect(TimeFormat.formatOffset(-210) == "UTC-03:30")
        #expect(TimeFormat.formatOffset(-59) == "UTC-00:59")
        #expect(TimeFormat.formatOffset(59) == "UTC+00:59")
        #expect(TimeFormat.formatOffset(-840) == "UTC-14:00")
        #expect(TimeFormat.formatOffset(-841) == nil)
        #expect(TimeFormat.formatOffset(841) == nil)
    }

    @Test("zoneTag produces 'Recorder time, UTC±hh:mm' or nil when invalid")
    func zoneTagStrings() {
        #expect(TimeFormat.zoneTag(offsetMinutes: 330) == "Recorder time, UTC+05:30")
        #expect(TimeFormat.zoneTag(offsetMinutes: -480) == "Recorder time, UTC-08:00")
        #expect(TimeFormat.zoneTag(offsetMinutes: 0) == "Recorder time, UTC+00:00")
        #expect(TimeFormat.zoneTag(offsetMinutes: 841) == nil)
        #expect(TimeFormat.zoneTag(offsetMinutes: -841) == nil)
    }

    @Test("waitingPlaceholder and unconfirmedSuffix match spec wording")
    func constantsMatchSpec() {
        #expect(TimeFormat.waitingPlaceholder == "Waiting for recorder time\u{2026}")
        #expect(TimeFormat.unconfirmedSuffix == "not confirmed")
    }
}

// MARK: - RecorderOffsetCache expiry & evidence gate (AC-232)

@Suite("TimeFormat: RecorderOffsetCache expiry and evidence gate")
struct RecorderOffsetCacheTests {
    private let t0 = Date(timeIntervalSince1970: 1_766_376_000)

    @Test("constants match AC-232 exact values")
    func cacheConstants() {
        #expect(RecorderOffsetCache.maxDisplayAgeSeconds == 86_400)
        #expect(RecorderOffsetCache.maxFutureSkewSeconds == 300)
        #expect(RecorderOffsetCache.minOffsetMinutes == -840)
        #expect(RecorderOffsetCache.maxOffsetMinutes == 840)
    }

    @Test("fresh cache (0 h, 23 h 59 m 59 s) is valid for display")
    func freshCacheDisplayValid() throws {
        let cache = RecorderOffsetCache(offsetMinutes: 330, fetchedAt: t0)
        #expect(cache.isValidForDisplay(at: t0) == true)
        #expect(cache.ageSeconds(at: t0) == 0)
        #expect(try cache.displayOffsetMinutes(at: t0) == 330)

        let justBefore24h = t0.addingTimeInterval(86_399)
        #expect(cache.isValidForDisplay(at: justBefore24h) == true)
        #expect(cache.ageSeconds(at: justBefore24h) == 86_399)
        #expect(try cache.displayOffsetMinutes(at: justBefore24h) == 330)

        let justBefore24hFrac = t0.addingTimeInterval(86_399.999)
        #expect(cache.isValidForDisplay(at: justBefore24hFrac) == true)
    }

    @Test("exact 24 h boundary (86_400 s) and 24 h 01 m are expired for display")
    func expiredCacheRejected() {
        let cache = RecorderOffsetCache(offsetMinutes: 330, fetchedAt: t0)

        let exact24h = t0.addingTimeInterval(86_400)
        #expect(cache.isValidForDisplay(at: exact24h) == false)
        #expect(throws: TimeFormatError.staleOffset(ageSeconds: 86_400)) {
            try cache.displayOffsetMinutes(at: exact24h)
        }

        let after24h = t0.addingTimeInterval(86_460)
        #expect(cache.isValidForDisplay(at: after24h) == false)
        #expect(throws: TimeFormatError.staleOffset(ageSeconds: 86_460)) {
            try cache.displayOffsetMinutes(at: after24h)
        }
    }

    @Test("future clock skew within 300 s is allowed; strictly beyond 300 s is rejected")
    func futureSkewBoundary() throws {
        let cache = RecorderOffsetCache(offsetMinutes: 330, fetchedAt: t0)

        // fetchedAt is 300 s ahead of now -> age = -300 -> allowed
        let minus300 = t0.addingTimeInterval(-300)
        #expect(cache.isValidForDisplay(at: minus300) == true)
        #expect(try cache.displayOffsetMinutes(at: minus300) == 330)

        // fetchedAt is 300.001 s ahead of now -> rejected
        let minus301 = t0.addingTimeInterval(-301)
        #expect(cache.isValidForDisplay(at: minus301) == false)
        #expect(throws: TimeFormatError.futureOffsetTimestamp(skewSeconds: 301)) {
            try cache.displayOffsetMinutes(at: minus301)
        }
    }

    @Test("invalid offset minutes rejected even when timestamp is fresh")
    func invalidOffsetRejected() {
        let tooHigh = RecorderOffsetCache(offsetMinutes: 841, fetchedAt: t0)
        #expect(tooHigh.isValidForDisplay(at: t0) == false)
        #expect(throws: TimeFormatError.invalidOffsetMinutes(841)) {
            try tooHigh.displayOffsetMinutes(at: t0)
        }

        let tooLow = RecorderOffsetCache(offsetMinutes: -841, fetchedAt: t0)
        #expect(tooLow.isValidForDisplay(at: t0) == false)
        #expect(throws: TimeFormatError.invalidOffsetMinutes(-841)) {
            try tooLow.displayOffsetMinutes(at: t0)
        }
    }

    @Test("evidenceOffsetMinutes requires refreshed == true AND fresh valid cache")
    func evidenceGate() throws {
        let cache = RecorderOffsetCache(offsetMinutes: 330, fetchedAt: t0)

        // Fresh cache, NOT refreshed this operation -> MUST throw (AC-232)
        #expect(throws: TimeFormatError.staleOffset(ageSeconds: 60)) {
            try cache.evidenceOffsetMinutes(at: t0.addingTimeInterval(60), refreshed: false)
        }

        // Fresh cache, refreshed this operation -> allowed
        #expect(try cache.evidenceOffsetMinutes(at: t0.addingTimeInterval(60), refreshed: true) == 330)

        // Expired cache even if refreshed flag is mistakenly true -> MUST throw
        #expect(throws: TimeFormatError.staleOffset(ageSeconds: 86_400)) {
            try cache.evidenceOffsetMinutes(at: t0.addingTimeInterval(86_400), refreshed: true)
        }

        // Invalid offset even if refreshed == true -> MUST throw
        let bad = RecorderOffsetCache(offsetMinutes: 999, fetchedAt: t0)
        #expect(throws: TimeFormatError.invalidOffsetMinutes(999)) {
            try bad.evidenceOffsetMinutes(at: t0, refreshed: true)
        }
    }

    @Test("refresh returning changed offset (+05:30 -> +06:00) updates formatted label immediately")
    func changedOffsetUpdatesLabels() {
        let instant = TimeFormat.parseISO8601("2026-12-22T14:00:00Z")!
        let before = TimeFormat.formatDateTime(instant, recorderOffsetMinutes: 330, macTimeZone: fixedTZ(secondsFromGMT: -480 * 60))!
        let after = TimeFormat.formatDateTime(instant, recorderOffsetMinutes: 360, macTimeZone: fixedTZ(secondsFromGMT: -480 * 60))!

        #expect(before.text == "2026-12-22 19:30:00")
        #expect(before.zoneTag == "Recorder time, UTC+05:30")
        #expect(after.text == "2026-12-22 20:00:00")
        #expect(after.zoneTag == "Recorder time, UTC+06:00")
    }
}

// MARK: - Recorder-local parts/epoch conversion (matches web/js/dvrtime.js)

@Suite("TimeFormat: parts/epoch round-trip")
struct TimeFormatPartsEpochTests {
    @Test("parts(fromEpoch:offsetMinutes:) and epoch(fromParts:offsetMinutes:) match dvrtime.js")
    func roundTrip() {
        // 2026-12-22T14:00:05Z -> +05:30 is 2026-12-22 19:30:05
        let instant = TimeFormat.parseISO8601("2026-12-22T14:00:05Z")!
        let epoch = instant.timeIntervalSince1970

        let partsIndia = TimeFormat.parts(fromEpoch: epoch, offsetMinutes: 330)
        #expect(partsIndia == RecorderDateParts(year: 2026, month: 12, day: 22, hour: 19, minute: 30, second: 5))
        #expect(TimeFormat.epoch(fromParts: partsIndia, offsetMinutes: 330) == epoch)

        // Same instant in -08:00 is 2026-12-22 06:00:05
        let partsLA = TimeFormat.parts(fromEpoch: epoch, offsetMinutes: -480)
        #expect(partsLA == RecorderDateParts(year: 2026, month: 12, day: 22, hour: 6, minute: 0, second: 5))
        #expect(TimeFormat.epoch(fromParts: partsLA, offsetMinutes: -480) == epoch)

        // Cross-day rollover: 2026-12-22T20:00:00Z -> +05:30 is 2026-12-23 01:30:00
        let rollover = TimeFormat.parseISO8601("2026-12-22T20:00:00Z")!.timeIntervalSince1970
        let partsRoll = TimeFormat.parts(fromEpoch: rollover, offsetMinutes: 330)
        #expect(partsRoll == RecorderDateParts(year: 2026, month: 12, day: 23, hour: 1, minute: 30, second: 0))
        #expect(TimeFormat.epoch(fromParts: partsRoll, offsetMinutes: 330) == rollover)
    }
}

// MARK: - Formatting with recorder offset vs Mac zone, DST invariance, unknown offset (AC-811)

@Suite("TimeFormat: Formatting and DST invariance")
struct TimeFormatFormattingTests {
    @Test("recorder +05:30 vs Mac -08:00 shows recorder time, zone tag, and Mac-local equivalent")
    func differentZones() {
        let instant = TimeFormat.parseISO8601("2026-12-22T14:00:05Z")!
        let macLAWinter = fixedTZ(secondsFromGMT: -480 * 60)

        let dt = TimeFormat.formatDateTime(instant, recorderOffsetMinutes: 330, macTimeZone: macLAWinter)!
        #expect(dt.text == "2026-12-22 19:30:05")
        #expect(dt.zoneTag == "Recorder time, UTC+05:30")
        #expect(dt.macLocalEquivalent == "2026-12-22 06:00:05")
        #expect(dt.unconfirmed == false)

        let t = TimeFormat.formatTime(instant, recorderOffsetMinutes: 330, macTimeZone: macLAWinter)!
        #expect(t.text == "19:30:05")
        #expect(t.zoneTag == "Recorder time, UTC+05:30")
        #expect(t.macLocalEquivalent == "06:00:05")

        let d = TimeFormat.formatDate(instant, recorderOffsetMinutes: 330, macTimeZone: macLAWinter)!
        #expect(d.text == "2026-12-22")
        #expect(d.zoneTag == "Recorder time, UTC+05:30")
        #expect(d.macLocalEquivalent == "2026-12-22")
    }

    @Test("equal offsets omit zone tag and Mac-local equivalent")
    func equalZonesOmitTag() {
        let instant = TimeFormat.parseISO8601("2026-12-22T14:00:05Z")!
        let dt = TimeFormat.formatDateTime(instant, recorderOffsetMinutes: 330, macTimeZone: indiaTZ)!
        #expect(dt.text == "2026-12-22 19:30:05")
        #expect(dt.zoneTag == nil)
        #expect(dt.macLocalEquivalent == nil)
        #expect(TimeFormat.differsFromMacZone(recorderOffsetMinutes: 330, at: instant, macTimeZone: indiaTZ) == false)
        #expect(TimeFormat.differsFromMacZone(recorderOffsetMinutes: 330, at: instant, macTimeZone: utcTZ) == true)
    }

    @Test("unconfirmed flag passes through to FormattedRecorderTime")
    func unconfirmedFlag() {
        let instant = TimeFormat.parseISO8601("2026-12-22T14:00:05Z")!
        let dt = TimeFormat.formatDateTime(instant, recorderOffsetMinutes: 330, macTimeZone: indiaTZ, unconfirmed: true)!
        #expect(dt.unconfirmed == true)
        let t = TimeFormat.formatTime(instant, recorderOffsetMinutes: 330, macTimeZone: indiaTZ, unconfirmed: true)!
        #expect(t.unconfirmed == true)
        let d = TimeFormat.formatDate(instant, recorderOffsetMinutes: 330, macTimeZone: indiaTZ, unconfirmed: true)!
        #expect(d.unconfirmed == true)
        let r = TimeFormat.formatRange(start: instant, end: instant.addingTimeInterval(60), recorderOffsetMinutes: 330, macTimeZone: indiaTZ, unconfirmed: true)!
        #expect(r.unconfirmed == true)
    }

    @Test("DST transition day: recorder +05:30 does not shift while America/Los_Angeles shifts -08:00 -> -07:00")
    func dstTransitionDay() {
        // US spring-forward 2026-03-08 02:00 PST (-08:00) -> 03:00 PDT (-07:00) at 10:00:00Z
        let beforeDST = TimeFormat.parseISO8601("2026-03-08T09:30:00Z")!
        let afterDST = TimeFormat.parseISO8601("2026-03-08T10:30:00Z")!

        let fBefore = TimeFormat.formatDateTime(beforeDST, recorderOffsetMinutes: 330, macTimeZone: laTZ)!
        let fAfter = TimeFormat.formatDateTime(afterDST, recorderOffsetMinutes: 330, macTimeZone: laTZ)!

        // Recorder advances by exactly 1 hour: 15:00:00 -> 16:00:00
        #expect(fBefore.text == "2026-03-08 15:00:00")
        #expect(fAfter.text == "2026-03-08 16:00:00")
        #expect(fBefore.zoneTag == "Recorder time, UTC+05:30")
        #expect(fAfter.zoneTag == "Recorder time, UTC+05:30")

        // Mac local jumps 2 hours: 01:30:00 PST -> 03:30:00 PDT
        #expect(fBefore.macLocalEquivalent == "2026-03-08 01:30:00")
        #expect(fAfter.macLocalEquivalent == "2026-03-08 03:30:00")
    }

    @Test("unknown (nil) or invalid offset returns nil for all formatters and day helpers")
    func unknownOffsetReturnsNil() {
        let instant = TimeFormat.parseISO8601("2026-12-22T14:00:05Z")!
        let end = instant.addingTimeInterval(600)

        for offset: Int? in [nil, 841, -841] {
            #expect(TimeFormat.formatDateTime(instant, recorderOffsetMinutes: offset, macTimeZone: utcTZ) == nil)
            #expect(TimeFormat.formatTime(instant, recorderOffsetMinutes: offset, macTimeZone: utcTZ) == nil)
            #expect(TimeFormat.formatDate(instant, recorderOffsetMinutes: offset, macTimeZone: utcTZ) == nil)
            #expect(TimeFormat.formatRange(start: instant, end: end, recorderOffsetMinutes: offset, macTimeZone: utcTZ) == nil)
            #expect(TimeFormat.startOfRecorderDay(for: instant, recorderOffsetMinutes: offset) == nil)
            #expect(TimeFormat.dayPresetRange(daysAgo: 0, now: instant, recorderOffsetMinutes: offset) == nil)
        }
    }

    @Test("formatRange uses compact end time on same recorder day and full datetime across midnight")
    func formatRangeSameAndCrossDay() {
        let macLA = fixedTZ(secondsFromGMT: -480 * 60)

        // Same recorder day (+05:30): 19:30:00 – 20:45:10
        let s1 = TimeFormat.parseISO8601("2026-12-22T14:00:00Z")!
        let e1 = TimeFormat.parseISO8601("2026-12-22T15:15:10Z")!
        let sameDay = TimeFormat.formatRange(start: s1, end: e1, recorderOffsetMinutes: 330, macTimeZone: macLA)!
        #expect(sameDay.text == "2026-12-22 19:30:00 \u{2013} 20:45:10")
        #expect(sameDay.zoneTag == "Recorder time, UTC+05:30")
        #expect(sameDay.macLocalEquivalent == "2026-12-22 06:00:00 \u{2013} 07:15:10")

        // Cross recorder day (+05:30): 2026-12-22 23:30:00 – 2026-12-23 00:30:00
        let s2 = TimeFormat.parseISO8601("2026-12-22T18:00:00Z")!
        let e2 = TimeFormat.parseISO8601("2026-12-22T19:00:00Z")!
        let crossDay = TimeFormat.formatRange(start: s2, end: e2, recorderOffsetMinutes: 330, macTimeZone: macLA)!
        #expect(crossDay.text == "2026-12-22 23:30:00 \u{2013} 2026-12-23 00:30:00")
        #expect(crossDay.zoneTag == "Recorder time, UTC+05:30")
        #expect(crossDay.macLocalEquivalent == "2026-12-22 10:00:00 \u{2013} 11:00:00")

        // Equal zones omit tag & Mac equivalent
        let equal = TimeFormat.formatRange(start: s1, end: e1, recorderOffsetMinutes: 330, macTimeZone: indiaTZ)!
        #expect(equal.zoneTag == nil)
        #expect(equal.macLocalEquivalent == nil)
    }
}

// MARK: - Relative time labels (F-110 / AC-510)

@Suite("TimeFormat: formatRelative")
struct TimeFormatRelativeTests {
    private let now = Date(timeIntervalSince1970: 1_766_376_000)

    @Test("exact boundary values for just now, minutes, hours, days, and future")
    func relativeBoundaries() {
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(10), now: now) == "just now")
        #expect(TimeFormat.formatRelative(event: now, now: now) == "just now")
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(-59), now: now) == "just now")
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(-60), now: now) == "1 minute ago")
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(-119), now: now) == "1 minute ago")
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(-120), now: now) == "2 minutes ago")
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(-3599), now: now) == "59 minutes ago")
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(-3600), now: now) == "1 hour ago")
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(-7199), now: now) == "1 hour ago")
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(-7200), now: now) == "2 hours ago")
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(-86_399), now: now) == "23 hours ago")
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(-86_400), now: now) == "1 day ago")
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(-172_799), now: now) == "1 day ago")
        #expect(TimeFormat.formatRelative(event: now.addingTimeInterval(-172_800), now: now) == "2 days ago")
    }
}

// MARK: - Recorder-local midnight & day presets (M-042, AC-811)

@Suite("TimeFormat: Recorder-local midnight and day presets")
struct TimeFormatDayPresetTests {
    @Test("startOfRecorderDay uses recorder offset, not UTC or Mac timezone")
    func startOfDay() {
        // 2026-12-22T20:00:00Z is ALREADY 2026-12-23 01:30:00 in +05:30!
        let instant = TimeFormat.parseISO8601("2026-12-22T20:00:00Z")!
        let midnightIndia = TimeFormat.startOfRecorderDay(for: instant, recorderOffsetMinutes: 330)!
        let expectedIndia = TimeFormat.parseISO8601("2026-12-22T18:30:00Z")!  // 2026-12-23 00:00:00+05:30
        #expect(midnightIndia == expectedIndia)

        // Same instant in -08:00 is 2026-12-22 12:00:00; midnight is 2026-12-22 00:00:00-08:00 = 2026-12-22T08:00:00Z
        let midnightLA = TimeFormat.startOfRecorderDay(for: instant, recorderOffsetMinutes: -480)!
        let expectedLA = TimeFormat.parseISO8601("2026-12-22T08:00:00Z")!
        #expect(midnightLA == expectedLA)
    }

    @Test("dayPresetRange returns [start, end) for Today (0) and Yesterday (1) in recorder-local time")
    func dayPresets() {
        let now = TimeFormat.parseISO8601("2026-12-22T20:00:00Z")!  // 2026-12-23 01:30:00+05:30
        let today = TimeFormat.dayPresetRange(daysAgo: 0, now: now, recorderOffsetMinutes: 330)!
        #expect(today.start == TimeFormat.parseISO8601("2026-12-22T18:30:00Z")!)
        #expect(today.end == TimeFormat.parseISO8601("2026-12-23T18:30:00Z")!)

        let yesterday = TimeFormat.dayPresetRange(daysAgo: 1, now: now, recorderOffsetMinutes: 330)!
        #expect(yesterday.start == TimeFormat.parseISO8601("2026-12-21T18:30:00Z")!)
        #expect(yesterday.end == TimeFormat.parseISO8601("2026-12-22T18:30:00Z")!)
    }
}

// MARK: - Strict ISO-8601 parsing

@Suite("TimeFormat: parseISO8601")
struct TimeFormatParseISO8601Tests {
    @Test("parses Z, positive/negative offsets, and fractional seconds")
    func validStrings() {
        let z = TimeFormat.parseISO8601("2026-12-22T14:00:05Z")
        let plus = TimeFormat.parseISO8601("2026-12-22T19:30:05+05:30")
        let minus = TimeFormat.parseISO8601("2026-12-22T06:00:05-08:00")
        let frac = TimeFormat.parseISO8601("2026-12-22T14:00:05.500Z")

        #expect(z != nil)
        #expect(z == plus)
        #expect(z == minus)
        #expect(frac == z?.addingTimeInterval(0.5))
    }

    @Test("rejects strings without explicit timezone offset and garbage")
    func rejectsAmbiguous() {
        #expect(TimeFormat.parseISO8601("2026-12-22T14:00:05") == nil)
        #expect(TimeFormat.parseISO8601("2026-12-22 14:00:05") == nil)
        #expect(TimeFormat.parseISO8601("") == nil)
        #expect(TimeFormat.parseISO8601("not-a-date") == nil)
    }
}
