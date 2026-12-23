// Row actions, empty states, footer and layout of the Events screen (AC-505, F-094, F-097, F-098).

import Foundation

public enum EventActions {
    public static let deleteConfirmTitle = "Delete bookmark?"
    public static let deleteConfirmMessage =
        "This removes the bookmark and its marker from the timeline. This can't be undone."
    public static let deletedToast = "Bookmark deleted."

    /// An admin, or the account that made it. The server has the last word.
    public static func canDeleteBookmark(_ event: EventDTO, role: UserRole, userID: Int?, authorUserID: Int?) -> Bool {
        guard event.kind == "bookmark" else { return false }
        switch role {
        case .admin: return true
        case .operatorRole: return userID != nil && userID == authorUserID
        case .viewer: return false
        }
    }

    public static func deleteFailureMessage(_ error: APIError) -> String {
        error.detail
    }
}

public enum EventsEmptyState: Equatable, Sendable {
    case searching
    case noEvents
    case noMatches(String)

    /// Nil while there is something to show, or more to load that might match.
    public static func resolve(
        isSearching: Bool, loaded: Int, matching: Int, search: String, hasMore: Bool
    ) -> EventsEmptyState? {
        if isSearching { return .searching }
        if matching > 0 || (!search.isEmpty && hasMore) { return nil }
        return search.isEmpty || loaded == 0 ? .noEvents : .noMatches(search)
    }

    public var title: String {
        switch self {
        case .searching: "Searching…"
        case .noEvents: "No events"
        case .noMatches: "No matches"
        }
    }

    public var message: String? {
        switch self {
        case .searching:
            nil
        case .noEvents:
            "Nothing in this range for these cameras and types. Try a wider range, or turn more of them on."
        case let .noMatches(search):
            "Nothing loaded matches “\(search)”."
        }
    }
}

public enum EventsText {
    public static func footer(shown: Int, loaded: Int, search: String, hasMore: Bool) -> String {
        let count = search.isEmpty ? "\(loaded) shown" : "\(shown) of \(loaded) loaded match"
        return hasMore ? count : "\(count) · that's all"
    }
}

public enum EventsLayout {
    /// The web's breakpoint: `@media (max-width: 900px)`, web/css/app.css:1357-1358, with the sheet at events.js:187-193.
    public static let narrowWidth: Double = 900

    public static func isNarrow(width: Double) -> Bool {
        width < narrowWidth
    }
}
