// The bell, the Dock badge and the Dock menu (AC-510, AC-515, AC-810; web/js/bar.js:66,97-144).

import Foundation

public struct BellItem: Equatable, Sendable, Identifiable {
    public let id: Int
    public let title: String
    public let ago: String
    /// The event's own start, for the recorder-time tooltip (AC-811).
    public let startUtc: String
    /// Playback at the event's start; nil for a channel no camera has.
    public let route: AppRoute?
}

public struct BellSnapshot: Equatable, Sendable {
    public let isVisible: Bool
    public let items: [BellItem]
    public let showsDot: Bool
    public let dockBadge: String?
    public let errorMessage: String?
}

public enum BellText {
    public static let empty = "Nothing in the last 24 hours."
    public static let seeAll = "See all in Events"

    public static func badge(unread: Int) -> String? {
        if unread <= 0 { return nil }
        return unread > 99 ? "99+" : String(unread)
    }

    /// The suffix of the `bellSeen.<account>` preference.
    public static func accountID(for me: MeDTO) -> String {
        me.user?.id.map(String.init) ?? "local"
    }
}

/// Viewers have no event data (F-111): for them nothing is ever asked.
public actor BellModel {
    private static let listed = 6

    private let principal: AppPrincipal
    private let accountID: String
    private let store: PreferenceStore
    private let fetch: @Sendable ([(String, String)]) async throws -> [EventDTO]
    private var events: [(event: EventDTO, start: Date)] = []
    private var items: [BellItem] = []
    private var errorMessage: String?

    public init(
        principal: AppPrincipal,
        accountID: String,
        store: PreferenceStore,
        fetch: @escaping @Sendable ([(String, String)]) async throws -> [EventDTO]
    ) {
        self.principal = principal
        self.accountID = accountID
        self.store = store
        self.fetch = fetch
    }

    public func refresh(cameras: [ChannelDTO], now: Date) async {
        guard principal.isOperatorOrHigher else { return }
        let since = now.addingTimeInterval(-86_400).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        do {
            let rows = try await fetch([("start_utc", since), ("limit", "200")])
            events = rows
                .map { ($0, TimeFormat.parseISO8601($0.startUtc) ?? .distantPast) }
                .sorted { ($0.1, $0.0.id) > ($1.1, $1.0.id) }
            errorMessage = nil
        } catch let error as APIError {
            errorMessage = error.detail
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "Couldn't load recent events"
        }
        let map = ChannelMap(channels: cameras)
        items = events.prefix(Self.listed).map { event, start in
            let camera = map.channel(forNumber: event.channel)
            let epoch = max(0, Int(floor(start.timeIntervalSince1970)))
            return BellItem(
                id: event.id,
                title: "\(EventKindText.label(event.kind)) · \(map.displayName(forChannelNumber: event.channel))",
                ago: TimeFormat.formatRelative(event: start, now: now),
                startUtc: event.startUtc,
                route: camera.map { .playback(cameraID: $0.id, epochSeconds: epoch) }
            )
        }
    }

    /// The popover opening: everything up to now has been seen, whether or not the request then succeeds.
    public func open(cameras: [ChannelDTO], now: Date) async {
        guard principal.isOperatorOrHigher else { return }
        store.setBellSeen(Self.milliseconds(now), accountId: accountID)
        await refresh(cameras: cameras, now: now)
    }

    public var snapshot: BellSnapshot {
        let seen = store.bellSeen(accountId: accountID) ?? 0
        let unread = events.count { Self.milliseconds($0.start) > seen }
        return BellSnapshot(
            isVisible: principal.isOperatorOrHigher,
            items: items,
            showsDot: unread > 0,
            dockBadge: store.showDockBadge ? BellText.badge(unread: unread) : nil,
            errorMessage: errorMessage
        )
    }

    private static func milliseconds(_ date: Date) -> Int {
        Int((max(0, date.timeIntervalSince1970) * 1000).rounded(.down))
    }
}

public struct DockMenuItem: Equatable, Sendable {
    public let title: String
    /// Nil for New Window.
    public let destination: NavDestination?
    public let isEnabled: Bool
    public let tooltip: String?
}

public enum DockMenuContent {
    public static func items(for principal: AppPrincipal) -> [DockMenuItem] {
        let destinations: [(String, NavDestination?)] = [
            ("Live", .live), ("Playback", .playback), ("Events", .events), ("Settings", .settings),
            ("New Window", nil),
        ]
        return destinations.map { title, destination in
            var reason: String?
            if let destination,
               case let .locked(tooltip, _) = RoleMatrix.destinationState(destination, for: principal)
            {
                reason = tooltip
            }
            return DockMenuItem(title: title, destination: destination, isEnabled: reason == nil, tooltip: reason)
        }
    }
}
