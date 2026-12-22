// U-49: fail-first tests for the bell, Dock badge and Dock menu logic
// (AC-510, AC-515, AC-810, F-110, F-111, M-037, L-004, L-020). Behaviour copied from web/js/bar.js:66,97-144.
//
// Public API these tests require (mac/SentinelCore/Sources/SentinelCore/Bell/**), on top of U-47's EventDTO:
//
//   public struct BellItem: Equatable, Sendable, Identifiable {
//       public let id: Int                  // the event id
//       public let title: String            // "<Kind> · <camera>"
//       public let ago: String              // TimeFormat.formatRelative
//       public let route: AppRoute?         // Playback at the event start; nil for a channel no camera has
//   }
//   public struct BellSnapshot: Equatable, Sendable {
//       public let isVisible: Bool, items: [BellItem], showsDot: Bool, dockBadge: String?, errorMessage: String?
//   }
//   public actor BellModel {
//       public init(principal: AppPrincipal, accountID: String, store: PreferenceStore,
//                   fetch: @escaping @Sendable ([(String, String)]) async throws -> [EventDTO])
//       public func refresh(cameras: [ChannelDTO], now: Date) async     // the poll
//       public func open(cameras: [ChannelDTO], now: Date) async        // the popover opening: marks seen
//       public var snapshot: BellSnapshot { get }
//   }
//   public enum BellText {
//       public static let empty: String, seeAll: String
//       public static func badge(unread: Int) -> String?
//       public static func accountID(for me: MeDTO) -> String
//   }
//   public struct DockMenuItem: Equatable, Sendable {
//       public let title: String, destination: NavDestination?, isEnabled: Bool, tooltip: String?
//   }
//   public enum DockMenuContent { public static func items(for principal: AppPrincipal) -> [DockMenuItem] }

import Foundation
import Testing
@testable import SentinelCore

private func iso(_ string: String) -> Date { TimeFormat.parseISO8601(string)! }

private let now = iso("2026-12-17T06:30:00Z")

private func channel(_ id: String, _ number: Int, _ name: String) -> ChannelDTO {
    ChannelDTO(
        id: id, channel: number, name: name, enabled: true, subFps: .auto, mainFps: .auto,
        subPath: "/s", mainPath: "/m", aspect: "16:9", playbackPath: "/p"
    )
}

private let cameras = [channel("cam-z", 3, "Front Gate"), channel("cam-a", 1, "Back Yard")]

/// An event `ago` seconds before `now`.
private func event(_ id: Int, ago: Double, channel: Int = 3, kind: String = "motion") -> EventDTO {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let start = formatter.string(from: now.addingTimeInterval(-ago))
    return EventDTO(id: id, channel: channel, kind: kind, startUtc: start, endUtc: start)
}

private func principal(_ role: UserRole) -> AppPrincipal {
    AppPrincipal(role: role, sessionKind: .person, displayName: "x")
}

private final class Feed: @unchecked Sendable {
    private let lock = NSLock()
    private var _rows: [EventDTO]
    private var _queries: [[(String, String)]] = []
    private var _error: APIError?

    init(_ rows: [EventDTO] = []) { _rows = rows }

    var rows: [EventDTO] {
        get { lock.withLock { _rows } }
        set { lock.withLock { _rows = newValue } }
    }
    var error: APIError? {
        get { lock.withLock { _error } }
        set { lock.withLock { _error = newValue } }
    }
    var calls: Int { lock.withLock { _queries.count } }
    var lastQuery: [(String, String)] { lock.withLock { _queries.last ?? [] } }

    func fetch(_ query: [(String, String)]) throws -> [EventDTO] {
        try lock.withLock {
            _queries.append(query)
            if let _error { throw _error }
            return _rows
        }
    }
}

private struct Scratch {
    let suite = "BellTests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let store: PreferenceStore

    init() {
        defaults = UserDefaults(suiteName: suite)!
        store = PreferenceStore(defaults: defaults)
    }

    func clean() { defaults.removePersistentDomain(forName: suite) }
}

private func model(_ role: UserRole, feed: Feed, store: PreferenceStore, account: String = "1") -> BellModel {
    BellModel(principal: principal(role), accountID: account, store: store) { try feed.fetch($0) }
}

@Suite("Bell")
struct BellTests {
    @Test("asks for the last 24 hours")
    func query() async {
        let scratch = Scratch()
        defer { scratch.clean() }
        let feed = Feed()
        await model(.operatorRole, feed: feed, store: scratch.store).refresh(cameras: cameras, now: now)
        #expect(feed.calls == 1)
        let starts = feed.lastQuery.filter { $0.0 == "start_utc" }.compactMap { TimeFormat.parseISO8601($0.1) }
        #expect(starts == [now.addingTimeInterval(-86_400)])
        #expect(!feed.lastQuery.contains { $0.0 == "order" && $0.1 == "asc" })
    }

    @Test("the six newest, newest first, with camera, kind, relative time and the Playback route")
    func sixNewest() async {
        let scratch = Scratch()
        defer { scratch.clean() }
        // Deliberately unsorted: the list must not trust the order it is given.
        let feed = Feed([
            event(4, ago: 7_200, channel: 1, kind: "tamper"),
            event(1, ago: 10),
            event(8, ago: 80_000),
            event(2, ago: 90, kind: "intrusion"),
            event(6, ago: 20_000),
            event(3, ago: 3_000, channel: 9, kind: "videoloss"),
            event(7, ago: 40_000),
            event(5, ago: 10_800, kind: "bookmark"),
        ])
        let bell = model(.operatorRole, feed: feed, store: scratch.store)
        await bell.refresh(cameras: cameras, now: now)
        let items = await bell.snapshot.items
        #expect(items.map(\.id) == [1, 2, 3, 4, 5, 6])
        #expect(items.map(\.title) == [
            "Motion · Front Gate", "Intrusion · Front Gate", "Video loss · Channel 9",
            "Tamper · Back Yard", "Bookmark · Front Gate", "Motion · Front Gate",
        ])
        #expect(items.map(\.ago) == [
            "just now", "1 minute ago", "50 minutes ago", "2 hours ago", "3 hours ago", "5 hours ago",
        ])
        // At the event start itself (no three-second lead-in here).
        let start = Int(now.timeIntervalSince1970) - 7_200
        #expect(items[3].route == .playback(cameraID: "cam-a", epochSeconds: start))
        #expect(items[2].route == nil)
    }

    @Test("empty and link texts")
    func texts() async {
        #expect(BellText.empty == "Nothing in the last 24 hours.")
        #expect(BellText.seeAll == "See all in Events")
        let scratch = Scratch()
        defer { scratch.clean() }
        let bell = model(.admin, feed: Feed(), store: scratch.store)
        await bell.refresh(cameras: cameras, now: now)
        let snapshot = await bell.snapshot
        #expect(snapshot.isVisible)
        #expect(snapshot.items.isEmpty)
        #expect(!snapshot.showsDot)
        #expect(snapshot.dockBadge == nil)
    }

    @Test("a viewer has no bell and the events API is never called")
    func viewer() async {
        let scratch = Scratch()
        defer { scratch.clean() }
        let feed = Feed([event(1, ago: 10)])
        let bell = model(.viewer, feed: feed, store: scratch.store)
        await bell.refresh(cameras: cameras, now: now)
        await bell.open(cameras: cameras, now: now)
        await bell.refresh(cameras: cameras, now: now)
        #expect(feed.calls == 0)
        let snapshot = await bell.snapshot
        #expect(!snapshot.isVisible)
        #expect(snapshot.items.isEmpty)
        #expect(!snapshot.showsDot)
        #expect(snapshot.dockBadge == nil)
    }

    @Test("never opened: everything counts; opening clears dot and badge and stores bellSeen in milliseconds")
    func openClears() async {
        let scratch = Scratch()
        defer { scratch.clean() }
        let feed = Feed([event(1, ago: 10), event(2, ago: 90), event(3, ago: 3_000)])
        let bell = model(.operatorRole, feed: feed, store: scratch.store)
        await bell.refresh(cameras: cameras, now: now)
        #expect(await bell.snapshot.showsDot)
        #expect(await bell.snapshot.dockBadge == "3")

        await bell.open(cameras: cameras, now: now)
        #expect(await bell.snapshot.showsDot == false)
        #expect(await bell.snapshot.dockBadge == nil)
        #expect(scratch.store.bellSeen(accountId: "1") == Int(now.timeIntervalSince1970 * 1000))
    }

    @Test("only events strictly newer than bellSeen count")
    func strictlyNewer() async {
        let scratch = Scratch()
        defer { scratch.clean() }
        scratch.store.setBellSeen(Int(now.addingTimeInterval(-100).timeIntervalSince1970 * 1000), accountId: "1")
        let feed = Feed([event(1, ago: 100), event(2, ago: 101)])
        let bell = model(.operatorRole, feed: feed, store: scratch.store)
        await bell.refresh(cameras: cameras, now: now)
        #expect(await bell.snapshot.showsDot == false)
        #expect(await bell.snapshot.dockBadge == nil)

        feed.rows += [event(3, ago: 99)]
        await bell.refresh(cameras: cameras, now: now)
        #expect(await bell.snapshot.showsDot)
        #expect(await bell.snapshot.dockBadge == "1")
    }

    @Test("bellSeen is per account")
    func perAccount() async {
        let scratch = Scratch()
        defer { scratch.clean() }
        let feed = Feed([event(1, ago: 10)])
        await model(.operatorRole, feed: feed, store: scratch.store, account: "1").open(cameras: cameras, now: now)
        let other = model(.operatorRole, feed: feed, store: scratch.store, account: "2")
        await other.refresh(cameras: cameras, now: now)
        #expect(await other.snapshot.showsDot)
        #expect(scratch.store.bellSeen(accountId: "2") == nil)
    }

    @Test("opening still clears when the request fails, and the message is shown")
    func errorWhileOpening() async {
        let scratch = Scratch()
        defer { scratch.clean() }
        let feed = Feed([event(1, ago: 10)])
        let bell = model(.operatorRole, feed: feed, store: scratch.store)
        await bell.refresh(cameras: cameras, now: now)
        feed.error = .serviceUnavailable(detail: "The recorder is busy")
        await bell.open(cameras: cameras, now: now)
        let snapshot = await bell.snapshot
        #expect(snapshot.errorMessage == "The recorder is busy")
        #expect(!snapshot.showsDot)
        #expect(snapshot.dockBadge == nil)

        feed.error = nil
        await bell.refresh(cameras: cameras, now: now)
        #expect(await bell.snapshot.errorMessage == nil)
    }

    @Test("the Dock badge is capped at 99+", arguments: [
        (0, nil as String?), (1, "1"), (99, "99"), (100, "99+"), (200, "99+"),
    ])
    func badgeText(unread: Int, expected: String?) {
        #expect(BellText.badge(unread: unread) == expected)
    }

    @Test("the badge counts more than the six listed")
    func badgeBeyondSix() async {
        let scratch = Scratch()
        defer { scratch.clean() }
        let feed = Feed((1 ... 150).map { event($0, ago: Double($0)) })
        let bell = model(.admin, feed: feed, store: scratch.store)
        await bell.refresh(cameras: cameras, now: now)
        #expect(await bell.snapshot.items.count == 6)
        #expect(await bell.snapshot.dockBadge == "99+")
    }

    @Test("showDockBadge defaults on; off hides only the Dock badge (AC-810)")
    func dockSwitch() async {
        let scratch = Scratch()
        defer { scratch.clean() }
        #expect(scratch.store.showDockBadge)
        scratch.store.showDockBadge = false
        let bell = model(.operatorRole, feed: Feed([event(1, ago: 10)]), store: scratch.store)
        await bell.refresh(cameras: cameras, now: now)
        #expect(await bell.snapshot.dockBadge == nil)
        #expect(await bell.snapshot.showsDot)
    }

    @Test("each account has its own id")
    func accountIDs() {
        func me(_ id: Int?) -> MeDTO {
            MeDTO(
                authEnabled: id != nil, via: id == nil ? "none" : "session", role: "admin", limited: false,
                user: id.map { MeUserDTO(id: $0, username: "u\($0)", kind: "person", role: "admin") }
            )
        }
        #expect(BellText.accountID(for: me(1)) == "1")   // the stored key is bellSeen.<account id>
        #expect(BellText.accountID(for: me(1)) != BellText.accountID(for: me(2)))
        #expect(BellText.accountID(for: me(1)) == BellText.accountID(for: me(1)))
        #expect(!BellText.accountID(for: me(nil)).isEmpty)
        #expect(BellText.accountID(for: me(nil)) != BellText.accountID(for: me(1)))
    }

    @Test("Dock menu: Live, Playback, Events, Settings, New Window")
    func dockMenu() {
        for role in [UserRole.operatorRole, .admin] {
            let items = DockMenuContent.items(for: principal(role))
            #expect(items.map(\.title) == ["Live", "Playback", "Events", "Settings", "New Window"])
            #expect(items.map(\.destination) == [.live, .playback, .events, .settings, nil])
            #expect(items.map(\.isEnabled) == [true, true, true, true, true])
        }
    }

    @Test("Dock menu for a viewer: Playback and Events disabled, with the reason")
    func dockMenuViewer() {
        let items = DockMenuContent.items(for: principal(.viewer))
        #expect(items.map(\.title) == ["Live", "Playback", "Events", "Settings", "New Window"])
        #expect(items.map(\.isEnabled) == [true, false, false, true, true])
        #expect(items.map(\.tooltip) == [
            nil, RoleMatrix.lockedToast(for: .playback), RoleMatrix.lockedToast(for: .events), nil, nil,
        ])
    }
}
