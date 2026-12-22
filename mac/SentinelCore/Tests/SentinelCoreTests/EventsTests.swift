// U-47: fail-first tests for the Events screen logic (AC-501..AC-505, F-090..F-094, F-097, F-098, L-008).
// Web vectors are copied from web/js/events.js (and retention.js, app.css); the source lines are named at each table.
//
// Public API these tests require (mac/SentinelCore/Sources/SentinelCore/Events/**):
//
//   public struct EventDTO: Codable, Equatable, Sendable, Identifiable {   // keys id, channel, kind, start_utc, end_utc, attrs_json
//       public let id: Int, channel: Int, kind: String, startUtc: String, endUtc: String, attrsJson: String?
//       public init(id: Int, channel: Int, kind: String, startUtc: String, endUtc: String, attrsJson: String? = nil)
//   }
//   public struct BookmarkDTO: Decodable, Equatable, Sendable { public let id: Int; public let authorUserId: Int? }  // author_user_id
//   public struct RetentionDTO: Decodable, Equatable, Sendable { public func oldest(channel: Int) -> Date? }       // GET /api/timeline/retention
//   public enum EventKindFilter: String, CaseIterable, Sendable { case motion, line, tamper, videoloss, bookmark; var label: String }
//   public enum EventsRangePreset: CaseIterable, Sendable { case today, last24h, last7d, custom; var label: String }
//   public struct EventsFilter: Equatable, Sendable {
//       public init(cameras: [ChannelDTO], now: Date)
//       public private(set) var selectedCameraIDs: Set<String>, kinds: Set<EventKindFilter>, preset: EventsRangePreset
//       public static func orderedCameras(_ channels: [ChannelDTO], order: [String]) -> [ChannelDTO]   // enabled, display.order
//       public mutating func toggleCamera(_ id: String)          // removing the last one is ignored
//       public mutating func toggleKind(_ kind: EventKindFilter)  // removing the last one is ignored
//       public mutating func selectAllCameras(_ cameras: [ChannelDTO])
//       public mutating func setPreset(_ preset: EventsRangePreset)
//       public mutating func applyCustomRange(from: Date, to: Date) -> String?     // nil = applied, else the error text
//       public func queryItems(cameras: [ChannelDTO], now: Date, recorderOffsetMinutes: Int?) -> [(String, String)]?
//       public func activeFilterCount(cameras: [ChannelDTO]) -> Int
//       public var cacheKey: String
//   }
//   public struct EventsPageRequest: Sendable { public let query: [(String, String)] }
//   public struct EventsPager: Sendable {
//       public static let pageSize: Int
//       public init()
//       public private(set) var rows: [EventDTO]; hasMore: Bool; isSearching: Bool; isLoadingMore: Bool
//       public mutating func beginSearch(query: [(String, String)], key: String) -> EventsPageRequest
//       public mutating func beginLoadMore() -> EventsPageRequest?
//       public mutating func receive(_ rows: [EventDTO], for request: EventsPageRequest)
//       public mutating func fail(_ request: EventsPageRequest)
//   }
//   public enum EventsQuery { public static func lookAhead(after: EventDTO, base: [(String, String)], limit: Int) -> [(String, String)] }
//   public enum EventWhen { public static func label(startUtc: Date, now: Date, recorderOffsetMinutes: Int) -> String }
//   public struct EventRollOff: Equatable, Sendable {
//       public let text: String, tooltip: String, isGone: Bool
//       public static func tag(eventStart: Date, oldest: Date?) -> EventRollOff?
//   }
//   public struct EventRow: Equatable, Sendable, Identifiable {
//       public init(event: EventDTO, cameras: [ChannelDTO], now: Date, recorderOffsetMinutes: Int?, retention: RetentionDTO?)
//       public let id: Int; cameraName: String; kindLabel: String; whenText: String; durationText: String
//       public let title: String?; bookmarkID: Int?; rollOff: EventRollOff?; playbackRoute: AppRoute?
//       public static let cameraNotEnabled: String
//       public func matches(_ search: String) -> Bool
//   }
//   public enum EventActions {
//       public static let deleteConfirmTitle: String, deleteConfirmMessage: String, deletedToast: String
//       public static func canDeleteBookmark(_ event: EventDTO, role: UserRole, userID: Int?, authorUserID: Int?) -> Bool
//       public static func deleteFailureMessage(_ error: APIError) -> String
//   }
//   public enum EventsEmptyState: Equatable, Sendable {
//       case searching, noEvents, noMatches(String)
//       public static func resolve(isSearching: Bool, loaded: Int, matching: Int, search: String, hasMore: Bool) -> EventsEmptyState?
//       public var title: String { get }; public var message: String? { get }
//   }
//   public enum EventsText { public static func footer(shown: Int, loaded: Int, search: String, hasMore: Bool) -> String }
//   public enum EventsLayout { public static let narrowWidth: Double; public static func isNarrow(width: Double) -> Bool }
//   public enum EventThumbnail: Equatable, Sendable { case notRequested, loaded(Data), failed }
//   public actor EventThumbnailLoader {
//       public init(isEnabled: @escaping @Sendable () -> Bool, fetch: @escaping @Sendable (Int) async throws -> Data)
//       public func load(eventID: Int) async -> EventThumbnail   // never throws; cancelled while queued -> .notRequested
//   }

import Foundation
import Testing
@testable import SentinelCore

// MARK: - Helpers

private func iso(_ string: String) -> Date { TimeFormat.parseISO8601(string)! }

private func channel(_ id: String, _ number: Int, _ name: String, enabled: Bool = true) -> ChannelDTO {
    ChannelDTO(
        id: id, channel: number, name: name, enabled: enabled, subFps: .auto, mainFps: .auto,
        subPath: "/s", mainPath: "/m", aspect: "16:9", playbackPath: "/p"
    )
}

/// IDs deliberately do not follow the channel numbers; one camera is disabled.
private let gate = channel("cam-z", 3, "Front Gate")
private let yard = channel("cam-a", 1, "Back Yard")
private let shed = channel("cam-m", 7, "Shed", enabled: false)
private let enabledCameras = [gate, yard]

private func values(_ query: [(String, String)], _ name: String) -> [String] {
    query.filter { $0.0 == name }.map(\.1)
}

private func event(
    _ id: Int, channel: Int = 3, kind: String = "motion",
    start: String = "2026-12-17T03:35:03+00:00", end: String? = nil, attrs: String? = nil
) -> EventDTO {
    EventDTO(id: id, channel: channel, kind: kind, startUtc: start, endUtc: end ?? start, attrsJson: attrs)
}

private let bookmarkAttrs = #"{"bookmark_id": 41, "title": "Blue van", "note": "parked by the gate", "author": "Dana"}"#

/// now = 2026-12-17 12:00:00 at the recorder (+05:30).
private let now = iso("2026-12-17T06:30:00Z")

// MARK: - Decoding (AC-502: a bare array)

@Suite("Events decoding")
struct EventsDecodingTests {
    @Test("the response is a bare array and extra keys are ignored")
    func bareArray() throws {
        let json = #"[{"id":5,"channel":3,"kind":"bookmark","start_utc":"2026-12-17T03:35:03+00:00","end_utc":"2026-12-17T03:35:09+00:00","attrs_json":"{}","source":"manual"}]"#
        let rows = try JSONDecoder().decode([EventDTO].self, from: Data(json.utf8))
        #expect(rows.map(\.id) == [5])
        #expect(rows.first?.startUtc == "2026-12-17T03:35:03+00:00")
        #expect(rows.first?.attrsJson == "{}")
    }

    @Test("an event without attrs decodes; an enveloped response does not")
    func optionalsAndEnvelope() throws {
        let one = #"[{"id":1,"channel":1,"kind":"motion","start_utc":"a","end_utc":"b","attrs_json":null}]"#
        #expect(try JSONDecoder().decode([EventDTO].self, from: Data(one.utf8)).first?.attrsJson == nil)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode([EventDTO].self, from: Data(#"{"events":[]}"#.utf8))
        }
    }

    @Test("bookmarks and retention decode from the server's keys; unknown retention stays unknown")
    func bookmarksAndRetention() throws {
        let marks = try JSONDecoder().decode(
            [BookmarkDTO].self,
            from: Data(#"[{"id":41,"author_user_id":7,"title":"x"},{"id":42,"author_user_id":null}]"#.utf8)
        )
        #expect(marks.map(\.id) == [41, 42])
        #expect(marks.map(\.authorUserId) == [7, nil])

        let body = #"{"channels":{"3":{"oldest_utc":"2026-10-01T03:00:00+00:00","oldest_day":"2026-10-01","days":45.0},"1":{"oldest_utc":null,"oldest_day":null,"days":null}}}"#
        let retention = try JSONDecoder().decode(RetentionDTO.self, from: Data(body.utf8))
        #expect(retention.oldest(channel: 3) == iso("2026-10-01T03:00:00Z"))
        #expect(retention.oldest(channel: 1) == nil)
        #expect(retention.oldest(channel: 9) == nil)
    }
}

// MARK: - Filters (AC-501, F-090, events.js:18-29,77-141,203-232)

@Suite("Events filters")
struct EventsFilterTests {
    @Test("chips, presets and their order")
    func labels() {
        #expect(EventKindFilter.allCases.map(\.label) == ["Motion", "Line cross", "Tamper", "Video loss", "Bookmark"])
        #expect(EventsRangePreset.allCases.map(\.label) == ["Today", "24h", "7d", "Custom"])
    }

    @Test("cameras follow display.order and only enabled ones")
    func cameraOrder() {
        let all = [yard, shed, gate]
        let ordered = EventsFilter.orderedCameras(all, order: ["cam-z", "cam-m", "cam-a", "gone"])
        #expect(ordered.map(\.id) == ["cam-z", "cam-a"])
    }

    @Test("defaults: all cameras, all kinds, 24h, no channel or kind parameters")
    func defaults() throws {
        let filter = EventsFilter(cameras: enabledCameras, now: now)
        #expect(filter.selectedCameraIDs == ["cam-z", "cam-a"])
        #expect(filter.kinds == Set(EventKindFilter.allCases))
        #expect(filter.preset == .last24h)
        #expect(filter.activeFilterCount(cameras: enabledCameras) == 0)

        let query = try #require(filter.queryItems(cameras: enabledCameras, now: now, recorderOffsetMinutes: 330))
        #expect(values(query, "start_utc").compactMap(TimeFormat.parseISO8601) == [now.addingTimeInterval(-86_400)])
        #expect(values(query, "end_utc").compactMap(TimeFormat.parseISO8601) == [now])
        #expect(values(query, "channel").isEmpty)
        #expect(values(query, "kind").isEmpty)
    }

    @Test("a camera subset is sent as recorder channel numbers, never our ids")
    func channelNumbers() throws {
        var filter = EventsFilter(cameras: enabledCameras, now: now)
        filter.toggleCamera("cam-a")
        let query = try #require(filter.queryItems(cameras: enabledCameras, now: now, recorderOffsetMinutes: 330))
        #expect(values(query, "channel") == ["3"])
    }

    @Test("line also asks for intrusion; a kind subset repeats kind=")
    func kindQueries() throws {
        var filter = EventsFilter(cameras: enabledCameras, now: now)
        for kind in [EventKindFilter.motion, .tamper, .videoloss, .bookmark] { filter.toggleKind(kind) }
        let lineOnly = try #require(filter.queryItems(cameras: enabledCameras, now: now, recorderOffsetMinutes: 330))
        #expect(values(lineOnly, "kind").sorted() == ["intrusion", "line"])

        filter.toggleKind(.motion)
        let two = try #require(filter.queryItems(cameras: enabledCameras, now: now, recorderOffsetMinutes: 330))
        #expect(values(two, "kind").sorted() == ["intrusion", "line", "motion"])
    }

    @Test("at least one camera and one kind stay on; Select all restores the cameras")
    func atLeastOne() {
        var filter = EventsFilter(cameras: enabledCameras, now: now)
        filter.toggleCamera("cam-z")
        filter.toggleCamera("cam-a")
        #expect(filter.selectedCameraIDs == ["cam-a"])
        for kind in EventKindFilter.allCases { filter.toggleKind(kind) }
        #expect(filter.kinds == [.bookmark])
        filter.selectAllCameras(enabledCameras)
        #expect(filter.selectedCameraIDs == ["cam-z", "cam-a"])
    }

    @Test("Today starts at the recorder's midnight, not the Mac's", arguments: [
        (330, "2026-12-16T18:30:00Z"),
        (-180, "2026-12-17T03:00:00Z"),
        (540, "2026-12-16T15:00:00Z"),
        (0, "2026-12-17T00:00:00Z"),
    ])
    func todayPreset(offset: Int, midnight: String) throws {
        var filter = EventsFilter(cameras: enabledCameras, now: now)
        filter.setPreset(.today)
        let query = try #require(filter.queryItems(cameras: enabledCameras, now: now, recorderOffsetMinutes: offset))
        #expect(values(query, "start_utc").compactMap(TimeFormat.parseISO8601) == [iso(midnight)])
        #expect(values(query, "end_utc").compactMap(TimeFormat.parseISO8601) == [now])
    }

    @Test("Today with an unknown recorder offset asks nothing (no default zone)")
    func todayUnknownOffset() {
        var filter = EventsFilter(cameras: enabledCameras, now: now)
        filter.setPreset(.today)
        #expect(filter.queryItems(cameras: enabledCameras, now: now, recorderOffsetMinutes: nil) == nil)
    }

    @Test("7d")
    func sevenDays() throws {
        var filter = EventsFilter(cameras: enabledCameras, now: now)
        filter.setPreset(.last7d)
        let query = try #require(filter.queryItems(cameras: enabledCameras, now: now, recorderOffsetMinutes: 330))
        #expect(values(query, "start_utc").compactMap(TimeFormat.parseISO8601) == [now.addingTimeInterval(-7 * 86_400)])
    }

    @Test("Custom is applied only when the end is after the start")
    func customRange() throws {
        var filter = EventsFilter(cameras: enabledCameras, now: now)
        let from = iso("2026-11-01T10:00:00Z")
        #expect(filter.applyCustomRange(from: from, to: from) == "The end has to be after the start.")
        #expect(filter.applyCustomRange(from: from, to: from.addingTimeInterval(-1)) == "The end has to be after the start.")
        #expect(filter.preset == .last24h)

        #expect(filter.applyCustomRange(from: from, to: from.addingTimeInterval(1)) == nil)
        #expect(filter.preset == .custom)
        let query = try #require(filter.queryItems(cameras: enabledCameras, now: now, recorderOffsetMinutes: 330))
        #expect(values(query, "start_utc").compactMap(TimeFormat.parseISO8601) == [from])
        #expect(values(query, "end_utc").compactMap(TimeFormat.parseISO8601) == [from.addingTimeInterval(1)])
    }

    @Test("the Filters badge counts cameras, kinds and range (0...3)")
    func filterBadge() {
        var filter = EventsFilter(cameras: enabledCameras, now: now)
        filter.toggleCamera("cam-a")
        #expect(filter.activeFilterCount(cameras: enabledCameras) == 1)
        filter.toggleKind(.motion)
        #expect(filter.activeFilterCount(cameras: enabledCameras) == 2)
        filter.setPreset(.last7d)
        #expect(filter.activeFilterCount(cameras: enabledCameras) == 3)
        filter.selectAllCameras(enabledCameras)
        filter.toggleKind(.motion)
        #expect(filter.activeFilterCount(cameras: enabledCameras) == 1)
    }

    @Test("the cache key follows the filters, not the clock")
    func cacheKey() {
        let a = EventsFilter(cameras: enabledCameras, now: now)
        var b = EventsFilter(cameras: enabledCameras, now: now.addingTimeInterval(600))
        #expect(a.cacheKey == b.cacheKey)
        b.toggleKind(.motion)
        #expect(a.cacheKey != b.cacheKey)
        var c = a
        c.setPreset(.last7d)
        #expect(a.cacheKey != c.cacheKey)
    }
}

// MARK: - Paging (AC-502, F-091, events.js:234-292)

/// The server's keyset semantics: newest first by (start_utc, id); `before` returns strictly older rows.
private struct FakeEventsServer {
    let rows: [EventDTO]

    init(rows: [EventDTO]) {
        self.rows = rows.sorted { ($0.startUtc, $0.id) > ($1.startUtc, $1.id) }
    }

    func page(_ query: [(String, String)]) throws -> [EventDTO] {
        let limit = try #require(values(query, "limit").first.flatMap(Int.init))
        var result = rows
        if let cursor = values(query, "before").first {
            let comma = try #require(cursor.lastIndex(of: ","))
            let start = String(cursor[..<comma])
            let id = try #require(Int(cursor[cursor.index(after: comma)...]))
            // The cursor must be the server's own string, not a re-formatted date.
            #expect(rows.contains { $0.id == id && $0.startUtc == start })
            result = result.filter { ($0.startUtc, $0.id) < (start, id) }
        }
        return Array(result.prefix(limit))
    }
}

/// 450 rows sharing 3 timestamps, with fractions of a second so a re-formatted cursor would not match.
private let tied: [EventDTO] = (1 ... 450).map { id in
    let stamps = [
        "2026-12-17T03:00:00.250000+00:00",
        "2026-12-17T02:00:00.500000+00:00",
        "2026-12-17T01:00:00.750000+00:00",
    ]
    return event(id, start: stamps[id % 3])
}

private let base: [(String, String)] = [
    ("start_utc", "2026-12-16T06:30:00Z"), ("end_utc", "2026-12-17T06:30:00Z"), ("channel", "3"), ("kind", "motion"),
]

@Suite("Events paging")
struct EventsPagingTests {
    @Test("450 rows sharing 3 timestamps: 200 per page, nothing skipped or repeated")
    func keysetOverTies() throws {
        let server = FakeEventsServer(rows: tied)
        var pager = EventsPager()
        #expect(EventsPager.pageSize == 200)

        let first = pager.beginSearch(query: base, key: "k")
        #expect(values(first.query, "limit") == ["200"])
        #expect(values(first.query, "before").isEmpty)
        #expect(values(first.query, "channel") == ["3"])
        #expect(values(first.query, "kind") == ["motion"])
        #expect(pager.isSearching)
        pager.receive(try server.page(first.query), for: first)
        #expect(!pager.isSearching)
        #expect(pager.rows.count == 200)
        #expect(pager.hasMore)

        let secondRequest = pager.beginLoadMore()
        let second = try #require(secondRequest)
        #expect(values(second.query, "channel") == ["3"])
        #expect(values(second.query, "kind") == ["motion"])
        #expect(values(second.query, "start_utc") == ["2026-12-16T06:30:00Z"])
        pager.receive(try server.page(second.query), for: second)
        #expect(pager.rows.count == 400)
        #expect(pager.hasMore)

        let thirdRequest = pager.beginLoadMore()
        let third = try #require(thirdRequest)
        pager.receive(try server.page(third.query), for: third)
        #expect(pager.rows.count == 450)
        #expect(!pager.hasMore)
        #expect(pager.beginLoadMore() == nil)

        #expect(pager.rows.map(\.id) == server.rows.map(\.id))
        #expect(Set(pager.rows.map(\.id)).count == 450)
    }

    @Test("a full last page asks once more, and the empty answer ends it")
    func exactMultiple() throws {
        let server = FakeEventsServer(rows: Array(tied.prefix(200)))
        var pager = EventsPager()
        let first = pager.beginSearch(query: base, key: "k")
        pager.receive(try server.page(first.query), for: first)
        #expect(pager.hasMore)
        let secondRequest = pager.beginLoadMore()
        let second = try #require(secondRequest)
        pager.receive(try server.page(second.query), for: second)
        #expect(!pager.hasMore)
        #expect(pager.rows.count == 200)
    }

    @Test("a repeated row in a later page is not shown twice")
    func dropsRepeats() throws {
        var pager = EventsPager()
        let first = pager.beginSearch(query: base, key: "k")
        let page = Array(FakeEventsServer(rows: tied).rows.prefix(200))
        pager.receive(page, for: first)
        let secondRequest = pager.beginLoadMore()
        let second = try #require(secondRequest)
        pager.receive([page[199], event(9001, start: "2026-12-16T00:00:00+00:00")], for: second)
        #expect(pager.rows.count == 201)
    }

    @Test("Load more and infinite scroll cannot run twice, or during a search")
    func noDoubleLoad() throws {
        let server = FakeEventsServer(rows: tied)
        var pager = EventsPager()
        #expect(pager.beginLoadMore() == nil)
        let first = pager.beginSearch(query: base, key: "k")
        #expect(pager.beginLoadMore() == nil)
        pager.receive(try server.page(first.query), for: first)
        let secondRequest = pager.beginLoadMore()
        let second = try #require(secondRequest)
        #expect(pager.isLoadingMore)
        #expect(pager.beginLoadMore() == nil)
        pager.fail(second)
        #expect(!pager.isLoadingMore)
        #expect(pager.rows.count == 200)
        #expect(pager.hasMore)
        #expect(pager.beginLoadMore() != nil)
    }

    @Test("answers from a superseded search are ignored")
    func staleAnswers() throws {
        let server = FakeEventsServer(rows: tied)
        var pager = EventsPager()
        let old = pager.beginSearch(query: base, key: "a")
        let new = pager.beginSearch(query: base, key: "b")
        pager.receive(try server.page(old.query), for: old)
        #expect(pager.rows.isEmpty)
        #expect(pager.isSearching)
        pager.receive([event(1)], for: new)
        #expect(pager.rows.map(\.id) == [1])
        pager.fail(old)
        #expect(pager.rows.map(\.id) == [1])
    }

    @Test("a late Load more from an older search is dropped")
    func staleLoadMore() throws {
        let server = FakeEventsServer(rows: tied)
        var pager = EventsPager()
        let first = pager.beginSearch(query: base, key: "a")
        pager.receive(try server.page(first.query), for: first)
        let lateRequest = pager.beginLoadMore()
        let late = try #require(lateRequest)
        let next = pager.beginSearch(query: base, key: "b")
        pager.receive([event(1)], for: next)
        pager.receive(try server.page(late.query), for: late)
        #expect(pager.rows.map(\.id) == [1])
    }

    @Test("a different search starts empty; a failed first page shows nothing")
    func newSearchAndFailure() throws {
        let server = FakeEventsServer(rows: tied)
        var pager = EventsPager()
        let first = pager.beginSearch(query: base, key: "a")
        pager.receive(try server.page(first.query), for: first)
        let other = pager.beginSearch(query: base, key: "b")
        #expect(pager.isSearching)
        #expect(pager.rows.isEmpty)
        #expect(!pager.hasMore)
        pager.fail(other)
        #expect(!pager.isSearching)
        #expect(pager.rows.isEmpty)
        #expect(!pager.hasMore)
    }

    @Test("repeating the same search shows the cached rows at once and keeps the extra pages")
    func sessionCache() throws {
        let server = FakeEventsServer(rows: tied)
        var pager = EventsPager()
        let first = pager.beginSearch(query: base, key: "k")
        pager.receive(try server.page(first.query), for: first)
        let secondRequest = pager.beginLoadMore()
        let second = try #require(secondRequest)
        pager.receive(try server.page(second.query), for: second)

        let again = pager.beginSearch(query: base, key: "k")
        #expect(!pager.isSearching)
        #expect(pager.rows.count == 400)
        pager.receive(try server.page(again.query), for: again)
        #expect(pager.rows.count == 400)

        // A first page that changed replaces the list.
        let changed = pager.beginSearch(query: base, key: "k")
        var page = try server.page(changed.query)
        page.insert(event(9002, start: "2026-12-17T04:00:00+00:00"), at: 0)
        pager.receive(Array(page.prefix(200)), for: changed)
        #expect(pager.rows.count == 200)
        #expect(pager.rows.first?.id == 9002)
    }

    @Test("look-ahead asks for oldest first after the given row")
    func lookAhead() {
        let row = event(12, start: "2026-12-17T03:00:00.250000+00:00")
        let query = EventsQuery.lookAhead(after: row, base: [("channel", "3")], limit: 1)
        #expect(values(query, "order") == ["asc"])
        #expect(values(query, "after") == ["2026-12-17T03:00:00.250000+00:00,12"])
        #expect(values(query, "limit") == ["1"])
        #expect(values(query, "channel") == ["3"])
        #expect(values(query, "before").isEmpty)
    }
}

// MARK: - Date labels (AC-503(3), events.js:306-315)

@Suite("Events date labels")
struct EventsWhenTests {
    @Test("Today, Yesterday and month-day at +05:30", arguments: [
        ("2026-12-17T03:35:03Z", "Today · 09:05:03"),
        ("2026-12-16T18:20:28Z", "Yesterday · 23:50:28"),
        ("2026-10-01T08:30:00Z", "Oct 1 · 14:00:00"),
        ("2025-12-17T03:35:03Z", "Dec 17 · 09:05:03"),
        // Recorder midnight is 18:30:00 UTC: same UTC hour, different recorder day.
        ("2026-12-16T18:29:59Z", "Yesterday · 23:59:59"),
        ("2026-12-16T18:30:00Z", "Today · 00:00:00"),
        ("2026-12-15T18:29:59Z", "Dec 15 · 23:59:59"),
        ("2026-12-15T18:30:00Z", "Yesterday · 00:00:00"),
    ])
    func labels(start: String, expected: String) {
        #expect(EventWhen.label(startUtc: iso(start), now: now, recorderOffsetMinutes: 330) == expected)
    }

    @Test("only the recorder's offset decides", arguments: [
        (-180, "Today · 00:35:03"),
        (540, "Today · 12:35:03"),
        (-480, "Today · 19:35:03"),
    ])
    func offsets(offset: Int, expected: String) {
        #expect(EventWhen.label(startUtc: iso("2026-12-17T03:35:03Z"), now: now, recorderOffsetMinutes: offset) == expected)
    }

    @Test("a Mac zone of -08:00 gives identical strings")
    func macZoneIsNeverUsed() {
        let before = NSTimeZone.default
        NSTimeZone.default = TimeZone(secondsFromGMT: -8 * 3600)!
        defer { NSTimeZone.default = before }
        #expect(EventWhen.label(startUtc: iso("2026-12-17T03:35:03Z"), now: now, recorderOffsetMinutes: 330) == "Today · 09:05:03")
        #expect(EventWhen.label(startUtc: iso("2026-10-01T08:30:00Z"), now: now, recorderOffsetMinutes: 330) == "Oct 1 · 14:00:00")
    }
}

// MARK: - Rows: roll-off, search, open in Playback (AC-503(4), AC-504, AC-505(1))

@Suite("Events rows")
struct EventsRowTests {
    private func row(
        _ e: EventDTO, offset: Int? = 330, retention: RetentionDTO? = nil, cameras: [ChannelDTO] = [gate, yard, shed]
    ) -> EventRow {
        EventRow(event: e, cameras: cameras, now: now, recorderOffsetMinutes: offset, retention: retention)
    }

    // events.js:326-329 and retention.js:36-47 (ROLL_OFF_WARN_DAYS = 3, days rounded as Math.round).
    @Test("roll-off tag", arguments: [
        (-1.0, "Footage overwritten"),
        (0.0, "Overwritten in less than a day"),
        (85_535.0, "Overwritten in less than a day"),
        (86_400.0, "Overwritten in about 1 day"),
        (129_600.0, "Overwritten in about 2 days"),
        (207_360.0, "Overwritten in about 2 days"),
        (259_200.0, "Overwritten in about 3 days"),
    ])
    func rollOff(secondsAfterOldest: Double, text: String) {
        let oldest = iso("2026-12-01T00:00:00Z")
        let tag = EventRollOff.tag(eventStart: oldest.addingTimeInterval(secondsAfterOldest), oldest: oldest)
        #expect(tag?.text == text)
        #expect(tag?.isGone == (secondsAfterOldest < 0))
    }

    @Test("no tag when the retention is unknown or the footage is safe")
    func noRollOff() {
        let oldest = iso("2026-12-01T00:00:00Z")
        #expect(EventRollOff.tag(eventStart: oldest, oldest: nil) == nil)
        #expect(EventRollOff.tag(eventStart: oldest.addingTimeInterval(259_201), oldest: oldest) == nil)
    }

    @Test("roll-off tooltips")
    func tooltips() {
        let oldest = iso("2026-12-01T00:00:00Z")
        #expect(EventRollOff.tag(eventStart: oldest.addingTimeInterval(-10), oldest: oldest)?.tooltip
            == "The recorder no longer has this footage — its disk loops.")
        #expect(EventRollOff.tag(eventStart: oldest, oldest: oldest)?.tooltip
            == "The recorder overwrites its oldest footage first — export it from Playback to keep it.")
    }

    @Test("a row uses that camera's own oldest recording")
    func rollOffPerChannel() throws {
        let body = #"{"channels":{"3":{"oldest_utc":"2026-12-17T04:00:00+00:00","days":1},"1":{"oldest_utc":null,"days":null}}}"#
        let retention = try JSONDecoder().decode(RetentionDTO.self, from: Data(body.utf8))
        #expect(row(event(1, channel: 3), retention: retention).rollOff?.text == "Footage overwritten")
        #expect(row(event(2, channel: 1), retention: retention).rollOff == nil)
        #expect(row(event(3, channel: 3), retention: nil).rollOff == nil)
    }

    @Test("card texts: camera, kind, time, duration")
    func texts() {
        let r = row(event(1, kind: "intrusion", end: "2026-12-17T03:35:12+00:00"))
        #expect(r.id == 1)
        #expect(r.cameraName == "Front Gate")
        #expect(r.kindLabel == "Intrusion")
        #expect(r.whenText == "Today · 09:05:03")
        #expect(r.durationText == "9 s")
        #expect(r.title == nil)
        #expect(r.bookmarkID == nil)
        #expect(row(event(2, channel: 9)).cameraName == "Channel 9")
        #expect(row(event(3, kind: "videoloss")).kindLabel == "Video loss")
        #expect(row(event(4, kind: "line")).kindLabel == "Line cross")
    }

    // events.js:324-325.
    @Test("duration text", arguments: [
        ("2026-12-17T03:35:03.400000+00:00", ""),
        ("2026-12-17T03:35:04+00:00", "1 s"),
        ("2026-12-17T03:36:02.400000+00:00", "59 s"),
        ("2026-12-17T03:36:03+00:00", "1 min"),
        ("2026-12-17T03:36:33+00:00", "2 min"),
    ])
    func duration(end: String, expected: String) {
        #expect(row(event(1, end: end)).durationText == expected)
    }

    @Test("an unknown recorder offset shows the waiting text, never a default zone")
    func unknownOffset() {
        #expect(row(event(1), offset: nil).whenText == TimeFormat.waitingPlaceholder)
    }

    @Test("bookmark rows carry title and id; malformed attrs are ignored")
    func bookmarkAttributes() {
        let r = row(event(1, kind: "bookmark", attrs: bookmarkAttrs))
        #expect(r.title == "Blue van")
        #expect(r.bookmarkID == 41)
        let bad = row(event(2, kind: "bookmark", attrs: "{not json"))
        #expect(bad.title == nil)
        #expect(bad.bookmarkID == nil)
        // Only a bookmark event carries a bookmark.
        #expect(row(event(3, kind: "motion", attrs: bookmarkAttrs)).bookmarkID == nil)
    }

    @Test("search: every word must match camera, kind, title, note, author or time", arguments: [
        ("", true), ("front", true), ("GATE front", true), ("bookmark van", true), ("parked dana", true),
        ("today 09:05", true), ("  van  ", true), ("front yard", false), ("van motion", false), ("lorry", false),
    ])
    func search(text: String, expected: Bool) {
        #expect(row(event(1, kind: "bookmark", attrs: bookmarkAttrs)).matches(text) == expected)
    }

    @Test("Open in Playback: our camera id, three seconds before the event")
    func openInPlayback() {
        let e = event(1, channel: 3, start: "2023-11-14T22:15:00+00:00")
        #expect(iso(e.startUtc).timeIntervalSince1970 == 1_700_000_100)
        #expect(row(e).playbackRoute == .playback(cameraID: "cam-z", epochSeconds: 1_700_000_097))
    }

    @Test("no Open in Playback for a disabled or unknown camera")
    func openDisabled() {
        #expect(row(event(1, channel: 7)).playbackRoute == nil)
        #expect(row(event(2, channel: 9)).playbackRoute == nil)
        #expect(EventRow.cameraNotEnabled == "This camera is not enabled")
    }
}

// MARK: - Actions, empty states, footer, layout (AC-505, F-094, F-097, F-098)

@Suite("Events actions and states")
struct EventsActionTests {
    private let mark = event(1, kind: "bookmark", attrs: bookmarkAttrs)

    @Test("Delete is offered to an admin or the author", arguments: [
        (UserRole.admin, 1, 2 as Int?, true),
        (.admin, 1, nil, true),
        (.operatorRole, 2, 2, true),
        (.operatorRole, 2, 3, false),
        (.operatorRole, 2, nil, false),
        (.viewer, 2, 3, false),
        (.viewer, 2, 2, false),
    ])
    func deleteTable(role: UserRole, userID: Int, author: Int?, expected: Bool) {
        #expect(EventActions.canDeleteBookmark(mark, role: role, userID: userID, authorUserID: author) == expected)
    }

    @Test("an account with no user id never matches an unknown author")
    func nilIsNotAMatch() {
        #expect(!EventActions.canDeleteBookmark(mark, role: .operatorRole, userID: nil, authorUserID: nil))
    }

    @Test("only bookmark events can be deleted", arguments: ["motion", "line", "intrusion", "tamper", "videoloss"])
    func nonBookmarks(kind: String) {
        let other = event(2, kind: kind, attrs: bookmarkAttrs)
        #expect(!EventActions.canDeleteBookmark(other, role: .admin, userID: 1, authorUserID: 1))
    }

    @Test("confirm, success and server error texts")
    func texts() {
        #expect(EventActions.deleteConfirmTitle == "Delete bookmark?")
        #expect(EventActions.deleteConfirmMessage
            == "This removes the bookmark and its marker from the timeline. This can't be undone.")
        #expect(EventActions.deletedToast == "Bookmark deleted.")
        let forbidden = "Only whoever made this bookmark, or an admin, can change it"
        #expect(EventActions.deleteFailureMessage(.forbidden(code: nil, detail: forbidden)) == forbidden)
        #expect(EventActions.deleteFailureMessage(.notFound(detail: "Unknown bookmark")) == "Unknown bookmark")
    }

    @Test("empty states")
    func emptyStates() {
        let searching = EventsEmptyState.resolve(isSearching: true, loaded: 0, matching: 0, search: "", hasMore: false)
        #expect(searching == .searching)
        #expect(searching?.title == "Searching…")

        let none = EventsEmptyState.resolve(isSearching: false, loaded: 0, matching: 0, search: "", hasMore: false)
        #expect(none == .noEvents)
        #expect(none?.title == "No events")
        #expect(none?.message
            == "Nothing in this range for these cameras and types. Try a wider range, or turn more of them on.")

        // Nothing loaded at all is "No events" even while a search text is typed.
        #expect(EventsEmptyState.resolve(isSearching: false, loaded: 0, matching: 0, search: "van", hasMore: false) == .noEvents)

        let noMatch = EventsEmptyState.resolve(isSearching: false, loaded: 5, matching: 0, search: "lorry", hasMore: false)
        #expect(noMatch == .noMatches("lorry"))
        #expect(noMatch?.title == "No matches")
        #expect(noMatch?.message == "Nothing loaded matches “lorry”.")
    }

    @Test("results stay on screen when there is something to show or more to load")
    func notEmpty() {
        #expect(EventsEmptyState.resolve(isSearching: false, loaded: 5, matching: 5, search: "", hasMore: false) == nil)
        #expect(EventsEmptyState.resolve(isSearching: false, loaded: 200, matching: 0, search: "lorry", hasMore: true) == nil)
    }

    // events.js:366-372.
    @Test("footer", arguments: [
        (450, 450, "", false, "450 shown · that's all"),
        (200, 200, "", true, "200 shown"),
        (3, 200, "van", true, "3 of 200 loaded match"),
        (3, 200, "van", false, "3 of 200 loaded match · that's all"),
    ])
    func footer(shown: Int, loaded: Int, search: String, hasMore: Bool, expected: String) {
        #expect(EventsText.footer(shown: shown, loaded: loaded, search: search, hasMore: hasMore) == expected)
    }

    // web/css/app.css:1357-1358 (@media max-width: 900px; events.js:187-193 drives the sheet).
    @Test("filters move to a sheet below 900 points")
    func narrow() {
        #expect(EventsLayout.narrowWidth == 900)
        #expect(EventsLayout.isNarrow(width: 899))
        #expect(!EventsLayout.isNarrow(width: 900))
        #expect(!EventsLayout.isNarrow(width: 901))
    }
}

// MARK: - Thumbnails (AC-503(1),(2), F-092, events.js:418-433, L-008)

/// A stub endpoint whose answers are held until the test releases them.
private actor HeldEndpoint {
    private var waiting: [(id: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private(set) var requested: [Int] = []
    private(set) var inFlight = 0
    private(set) var peak = 0

    func answer(_ id: Int) async {
        requested.append(id)
        inFlight += 1
        peak = max(peak, inFlight)
        await withCheckedContinuation { waiting.append((id, $0)) }
        inFlight -= 1
    }

    func releaseOne() {
        if !waiting.isEmpty { waiting.removeFirst().continuation.resume() }
    }
}

private func settle() async {
    try? await Task.sleep(for: .milliseconds(50))
}

/// Polls rather than blocks, so a wrong implementation fails instead of hanging the run.
private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0 ..< 400 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

private actor Counter {
    private(set) var ids: [Int] = []
    func add(_ id: Int) { ids.append(id) }
}

private actor Done {
    private(set) var count = 0
    func add() { count += 1 }
}

private struct StubFailure: Error {}

@Suite("Events thumbnails", .serialized, .timeLimit(.minutes(1)))
struct EventsThumbnailTests {
    @Test("ten visible cards: exactly two requests in flight, all ten complete")
    func peakOfTwo() async {
        let endpoint = HeldEndpoint()
        let done = Done()
        let loader = EventThumbnailLoader(isEnabled: { true }) { id in
            await endpoint.answer(id)
            return Data([UInt8(id)])
        }
        let tasks = (1 ... 10).map { id in
            Task {
                let result = await loader.load(eventID: id)
                await done.add()
                return result
            }
        }
        #expect(await eventually { await endpoint.inFlight == 2 })
        await settle()
        #expect(await endpoint.inFlight == 2)
        #expect(await endpoint.requested.count == 2)

        #expect(await eventually {
            await endpoint.releaseOne()
            return await done.count == 10
        })
        #expect(await endpoint.peak == 2)
        #expect(await endpoint.requested.sorted() == Array(1 ... 10))
        for (index, task) in tasks.enumerated() {
            #expect(await task.value == .loaded(Data([UInt8(index + 1)])))
        }
    }

    @Test("a failing thumbnail is marked failed and never retried", arguments: [
        APIError.notFound(detail: "Unknown event"),
        APIError.serverError(status: 500, detail: "boom"),
    ])
    func failureIsFinal(error: APIError) async {
        let counter = Counter()
        let loader = EventThumbnailLoader(isEnabled: { true }) { id in
            await counter.add(id)
            throw error
        }
        #expect(await loader.load(eventID: 5) == .failed)
        #expect(await loader.load(eventID: 5) == .failed)
        #expect(await counter.ids == [5])
        // The slot is free again.
        #expect(await loader.load(eventID: 6) == .failed)
        #expect(await loader.load(eventID: 7) == .failed)
        #expect(await counter.ids == [5, 6, 7])
    }

    @Test("a loaded thumbnail is not fetched again")
    func cached() async {
        let counter = Counter()
        let loader = EventThumbnailLoader(isEnabled: { true }) { id in
            await counter.add(id)
            return Data("jpg".utf8)
        }
        #expect(await loader.load(eventID: 1) == .loaded(Data("jpg".utf8)))
        #expect(await loader.load(eventID: 1) == .loaded(Data("jpg".utf8)))
        #expect(await counter.ids == [1])
    }

    @Test("a card that goes away while queued is never fetched and costs no slot")
    func cancelledWhileQueued() async {
        let endpoint = HeldEndpoint()
        let done = Done()
        let loader = EventThumbnailLoader(isEnabled: { true }) { id in
            await endpoint.answer(id)
            return Data()
        }
        let first = (1 ... 2).map { id in Task { _ = await loader.load(eventID: id); await done.add() } }
        #expect(await eventually { await endpoint.inFlight == 2 })
        let gone = Task { await loader.load(eventID: 3) }
        await settle()
        gone.cancel()
        let later = Task { _ = await loader.load(eventID: 4); await done.add() }
        #expect(await eventually {
            await endpoint.releaseOne()
            return await done.count == 3
        })
        #expect(await gone.value == .notRequested)
        #expect(await endpoint.requested.sorted() == [1, 2, 4])
        _ = first
        _ = later
    }

    @Test("Show thumbnails off: not one request (eventsShowThumbnails)")
    func switchedOff() async throws {
        let suite = "EventsThumbnailTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        PreferenceStore(defaults: defaults).eventsShowThumbnails = false
        #expect(defaults.object(forKey: "eventsShowThumbnails") as? Bool == false)

        let counter = Counter()
        let store = PreferenceStore(defaults: defaults)
        let loader = EventThumbnailLoader(isEnabled: { store.eventsShowThumbnails }) { id in
            await counter.add(id)
            return Data("x".utf8)
        }
        for id in 1 ... 10 {
            #expect(await loader.load(eventID: id) == .notRequested)
        }
        #expect(await counter.ids.isEmpty)

        store.eventsShowThumbnails = true
        #expect(await loader.load(eventID: 1) == .loaded(Data("x".utf8)))
        #expect(await counter.ids == [1])
    }
}
