// Keyset paging over the newest-first event list (AC-502, F-091; web/js/events.js:234-292), with the last search
// kept so that coming back shows it at once.

import Foundation

public struct EventsPageRequest: Sendable {
    public let query: [(String, String)]
    fileprivate let generation: Int
    fileprivate let isFirstPage: Bool
}

public struct EventsPager: Sendable {
    public static let pageSize = 200

    public private(set) var rows: [EventDTO] = []
    public private(set) var hasMore = false
    /// A new search with nothing to show yet.
    public private(set) var isSearching = false
    public private(set) var isLoadingMore = false

    private var generation = 0
    private var isAwaitingFirstPage = false
    private var baseQuery: [(String, String)] = []
    private var key = ""
    /// Whether `rows` is an answer the server gave for `key`.
    private var isCached = false

    public init() {}

    public mutating func beginSearch(query: [(String, String)], key: String) -> EventsPageRequest {
        generation += 1
        if key != self.key || !isCached {
            rows = []
            hasMore = false
            isCached = false
        }
        self.key = key
        baseQuery = query
        isSearching = !isCached
        isLoadingMore = false
        isAwaitingFirstPage = true
        return EventsPageRequest(query: query + [limit], generation: generation, isFirstPage: true)
    }

    /// Nil when there is nothing more, or a request is already running.
    public mutating func beginLoadMore() -> EventsPageRequest? {
        guard hasMore, !isLoadingMore, !isAwaitingFirstPage, let last = rows.last else { return nil }
        isLoadingMore = true
        // The cursor is the server's own string: a re-formatted date would skip or repeat rows.
        let query = baseQuery + [limit, ("before", "\(last.startUtc),\(last.id)")]
        return EventsPageRequest(query: query, generation: generation, isFirstPage: false)
    }

    public mutating func receive(_ page: [EventDTO], for request: EventsPageRequest) {
        guard request.generation == generation else { return }
        if request.isFirstPage {
            isAwaitingFirstPage = false
            isSearching = false
            // A longer cached list keeps its extra pages unless the first page itself changed. A short page is the
            // whole answer, so then the lengths have to match too.
            let sameLength = page.count < Self.pageSize ? rows.count == page.count : rows.count >= page.count
            let unchanged = isCached && sameLength
                && zip(rows, page).allSatisfy { $0.id == $1.id && $0.endUtc == $1.endUtc }
            isCached = true
            if unchanged { return }
            rows = page
        } else {
            isLoadingMore = false
            let seen = Set(rows.map(\.id))
            rows += page.filter { !seen.contains($0.id) }
        }
        hasMore = page.count >= Self.pageSize
    }

    /// Takes rows off the list at once (a deleted bookmark), wherever in the pages they are.
    public mutating func remove(ids: Set<Int>) {
        rows.removeAll { ids.contains($0.id) }
    }

    public mutating func fail(_ request: EventsPageRequest) {
        guard request.generation == generation else { return }
        if request.isFirstPage {
            isAwaitingFirstPage = false
            isSearching = false
        } else {
            isLoadingMore = false
        }
    }

    private var limit: (String, String) { ("limit", String(Self.pageSize)) }
}

public enum EventsQuery {
    /// The rows after `event` in time, oldest first: a newest-first capped fetch would drop the nearest ones.
    public static func lookAhead(after event: EventDTO, base: [(String, String)], limit: Int) -> [(String, String)] {
        base.filter { !["order", "after", "before", "limit"].contains($0.0) }
            + [("order", "asc"), ("after", "\(event.startUtc),\(event.id)"), ("limit", String(limit))]
    }
}
