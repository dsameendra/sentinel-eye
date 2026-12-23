// The Events screen's state (AC-501..AC-505). It outlives the view, so coming back shows the last search at once.

import Foundation
import Observation
import SentinelCore

struct EventItem: Identifiable {
    let event: EventDTO
    let row: EventRow
    var id: Int { row.id }
}

@MainActor
@Observable
final class EventsModel {
    private(set) var filter: EventsFilter?
    private(set) var items: [EventItem] = []
    private(set) var isWaitingForClock = false
    private(set) var showThumbnails = AppPreferences.shared.eventsShowThumbnails
    var search = ""
    @ObservationIgnored let thumbnails: EventThumbnailLoader

    private var pager = EventsPager()
    private var retention: RetentionDTO?
    /// Bookmark id to the account that made it; an event row doesn't say.
    private var bookmarkAuthors: [Int: Int] = [:]
    @ObservationIgnored private var filterCameras: [ChannelDTO] = []
    @ObservationIgnored private var searchNumber = 0
    @ObservationIgnored private unowned let context: AppContext
    @ObservationIgnored private unowned let features: ShellFeatures

    var isSearching: Bool {
        if filter == nil { return !features.hasReadCameras || !features.cameras.isEmpty }
        return pager.isSearching
    }
    var isLoadingMore: Bool { pager.isLoadingMore }
    var hasMore: Bool { pager.hasMore }
    var matching: [EventItem] { search.isEmpty ? items : items.filter { $0.row.matches(search) } }

    init(context: AppContext, features: ShellFeatures) {
        self.context = context
        self.features = features
        let store = AppPreferences.shared
        thumbnails = EventThumbnailLoader(isEnabled: { store.eventsShowThumbnails }) { [weak context] id in
            guard let context else { throw CancellationError() }
            // Making a thumbnail can take seconds, so it must not hold up the list behind it.
            return try await context.send(
                .timelineEventThumbnail, pathParameters: ["event_id": String(id)], ownConnection: true
            ).body
        }
    }

    // MARK: - Loading

    /// Each visit asks again; what was found last time is already on screen.
    func appear() async {
        let before = searchNumber
        await features.refreshContext()
        syncCameras()
        // The view's own notice of the cameras may have searched already.
        if searchNumber == before { runSearch() }
        if let next = try? await context.decode(RetentionDTO.self, from: .timelineRetention) {
            retention = next
            rebuild()
        }
    }

    func camerasChanged() {
        if syncCameras() { runSearch() }
    }

    /// Fits the filter to the camera list; true when that list is new to it.
    @discardableResult
    private func syncCameras() -> Bool {
        let cameras = features.cameras
        guard !cameras.isEmpty, filter == nil || cameras != filterCameras else { return false }
        if filter == nil {
            filter = EventsFilter(cameras: cameras, now: Date())
        } else {
            filter?.reconcile(from: filterCameras, to: cameras)
        }
        filterCameras = cameras
        return true
    }

    /// "Today" starts at the recorder's midnight, so another offset is another search.
    func clockChanged() {
        if isWaitingForClock || filter?.preset == .today { runSearch() } else { rebuild() }
    }

    func apply(_ change: (inout EventsFilter) -> Void) {
        guard var next = filter else { return }
        change(&next)
        guard next != filter else { return }
        filter = next
        runSearch()
    }

    /// Nil when applied, else why not.
    func applyCustomRange(from: Date, to: Date) -> String? {
        var problem: String?
        apply { problem = $0.applyCustomRange(from: from, to: to) }
        return problem
    }

    func runSearch() {
        guard let filter else { return }
        guard let query = filter.queryItems(
            cameras: filterCameras, now: Date(), recorderOffsetMinutes: features.recorderOffsetMinutes
        ) else {
            isWaitingForClock = true
            return
        }
        isWaitingForClock = false
        searchNumber += 1
        let number = searchNumber
        // "Today" is another range once the recorder's midnight moves, and the pager would otherwise keep the old
        // range's later pages while the first one looks the same.
        let dayStart = filter.preset == .today ? query.first { $0.0 == "start_utc" }?.1 ?? "" : ""
        let request = pager.beginSearch(query: query, key: filter.cacheKey + dayStart)
        rebuild()
        Task {
            do {
                let page = try await context.decode([EventDTO].self, from: .timelineEvents, query: request.query)
                pager.receive(page, for: request)
                rebuild()
                await loadAuthors(page)
            } catch {
                pager.fail(request)
                // Cached results stay up without a word; a newer search speaks for itself.
                guard number == searchNumber, items.isEmpty, !(error is CancellationError) else { return }
                context.router.showToast((error as? APIError)?.detail ?? "Search failed")
            }
        }
    }

    func loadMore() {
        guard let request = pager.beginLoadMore() else { return }
        Task {
            do {
                let page = try await context.decode([EventDTO].self, from: .timelineEvents, query: request.query)
                pager.receive(page, for: request)
                rebuild()
                await loadAuthors(page)
            } catch {
                pager.fail(request)
                guard !(error is CancellationError) else { return }
                context.router.showToast((error as? APIError)?.detail ?? "Couldn't load more events")
            }
        }
    }

    private func rebuild() {
        let now = Date()
        items = pager.rows.map { event in
            EventItem(event: event, row: EventRow(
                event: event, cameras: features.cameras, now: now,
                recorderOffsetMinutes: features.recorderOffsetMinutes, retention: retention
            ))
        }
    }

    // MARK: - Bookmarks

    /// Only an operator's rights depend on who made the bookmark. Looked up over the page's own time span (an event
    /// can be a little later than its bookmark, hence the margin).
    private func loadAuthors(_ page: [EventDTO]) async {
        guard context.router.principal.role == .operatorRole else { return }
        let times = page.filter { $0.kind == "bookmark" }.compactMap { TimeFormat.parseISO8601($0.startUtc) }
        guard let first = times.min(), let last = times.max() else { return }
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let query = [
            ("start_utc", first.addingTimeInterval(-1).formatted(format)),
            ("end_utc", last.addingTimeInterval(1).formatted(format)),
            ("limit", "1000"),
        ]
        guard let found = try? await context.decode([BookmarkDTO].self, from: .bookmarksGet, query: query)
        else { return }
        for bookmark in found { bookmarkAuthors[bookmark.id] = bookmark.authorUserId }
    }

    func mayDelete(_ item: EventItem) -> Bool {
        guard let bookmarkID = item.row.bookmarkID else { return false }
        return EventActions.canDeleteBookmark(
            item.event, role: context.router.principal.role, userID: features.userID,
            authorUserID: bookmarkAuthors[bookmarkID]
        )
    }

    func deleteBookmark(_ bookmarkID: Int) async {
        do {
            try await context.send(.bookmarkDelete, pathParameters: ["bookmark_id": String(bookmarkID)])
            context.router.showToast(EventActions.deletedToast)
            pager.remove(ids: Set(items.filter { $0.row.bookmarkID == bookmarkID }.map(\.id)))
            runSearch()
        } catch let error as APIError {
            context.router.showToast(EventActions.deleteFailureMessage(error))
        } catch {
            context.router.showToast("Could not delete the bookmark")
        }
    }

    // MARK: - View options

    func setShowThumbnails(_ show: Bool) {
        AppPreferences.shared.eventsShowThumbnails = show
        showThumbnails = show
    }
}
