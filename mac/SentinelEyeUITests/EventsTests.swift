import XCTest

/// U-47 UI (AC-503..AC-505, F-090..F-098, K-008). Data: tools/stub_routes/events.json; scenario "none" has no events.
/// Identifiers: nav.events, screen.events, events.search, events.thumbnails, events.kind.<kind>, events.card.<id>,
/// events.open.<id>, events.delete.<id>, events.footer, events.empty.
final class EventsTests: FeatureUITestCase {
    private func openEvents(_ scenario: String) throws {
        try launch(scenario)
        assertShows("nav.events")
        element("nav.events").click()
        assertShows("screen.events")
    }

    func testResultsFooterAndNoToastForMissingThumbnails() throws {
        try openEvents("admin")
        for id in 101 ... 105 { assertShows("events.card.\(id)") }
        assertText("5 shown · that's all")
        assertShows("events.thumbnails")
        // Every thumbnail request answers 404 here: a placeholder, never a toast.
        XCTAssertFalse(element("shell.toast").waitForExistence(timeout: 3))
    }

    func testSearchFocusNarrowsAndEscClears() throws {
        try openEvents("admin")
        assertShows("events.card.101")
        app.typeKey("/", modifierFlags: [])
        app.typeText("blue van")
        assertGone("events.card.101")
        assertShows("events.card.102")
        app.typeKey(.escape, modifierFlags: [])
        assertShows("events.card.101")

        app.typeKey("f", modifierFlags: .command)
        app.typeText("lorry")
        assertShows("events.empty")
        assertText("No matches")
        assertText("Nothing loaded matches “lorry”.")
    }

    func testEmptyState() throws {
        try openEvents("none")
        assertShows("events.empty")
        assertText("No events")
        assertText("Nothing in this range for these cameras and types. Try a wider range, or turn more of them on.")
    }

    func testLastKindCannotBeTurnedOff() throws {
        try openEvents("admin")
        for kind in ["motion", "line", "tamper", "videoloss"] {
            assertShows("events.kind.\(kind)")
            element("events.kind.\(kind)").click()
        }
        XCTAssertFalse(element("events.kind.bookmark").isEnabled)
    }

    func testOpenInPlaybackAndUnknownCamera() throws {
        try openEvents("admin")
        assertShows("events.open.104")
        XCTAssertFalse(element("events.open.104").isEnabled)
        element("events.open.101").click()
        assertShows("screen.playback")
    }

    func testAdminMayDeleteAnyBookmarkAndIsAskedFirst() throws {
        try openEvents("admin")
        assertShows("events.delete.102")
        assertShows("events.delete.103")
        assertAbsent("events.delete.101")
        element("events.delete.102").click()
        assertText("Delete bookmark?")
        assertText("This removes the bookmark and its marker from the timeline. This can't be undone.")
        app.typeKey(.escape, modifierFlags: [])
        assertShows("events.card.102")
    }

    func testOperatorMayDeleteOnlyTheirOwnBookmark() throws {
        try openEvents("operator")
        assertShows("events.delete.102")
        assertShows("events.card.103")
        assertAbsent("events.delete.103")
    }
}
