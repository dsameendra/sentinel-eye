import XCTest

/// U-49 UI (AC-510, F-110, F-111). The bell sits in the shell toolbar.
/// Identifiers: shell.bell, bell.popover, bell.dot, bell.item.<event id>, bell.seeAll, bell.empty.
/// The stored "last opened" time is pinned with launch arguments, so "opening clears the dot" is a unit test
/// (arguments override what the app writes). Property-list syntax, because a bare argument is a string and
/// PreferenceStore reads bellSeen only as a number.
final class BellTests: FeatureUITestCase {
    func testDotListAndSeeAll() throws {
        try launch("admin", defaults: ["bellSeen.1": "<integer>0</integer>"])
        assertShows("shell.bell")
        assertShows("bell.dot")
        element("shell.bell").click()
        assertShows("bell.popover")
        for id in 101 ... 105 { assertShows("bell.item.\(id)") }
        element("bell.seeAll").click()
        assertShows("screen.events")
    }

    func testNoDotWhenEverythingWasSeen() throws {
        try launch("admin", defaults: ["bellSeen.1": "<integer>4102444800000</integer>"])
        assertShows("shell.bell")
        assertAbsent("bell.dot")
    }

    func testAnItemOpensPlayback() throws {
        try launch("operator")
        assertShows("shell.bell")
        element("shell.bell").click()
        assertShows("bell.item.101")
        element("bell.item.101").click()
        assertShows("screen.playback")
    }

    func testEmpty() throws {
        try launch("none")
        assertShows("shell.bell")
        element("shell.bell").click()
        assertShows("bell.empty")
        assertText("Nothing in the last 24 hours.")
    }

    func testViewerHasNoBell() throws {
        try launch("viewer")
        assertShows("screen.live")
        assertAbsent("shell.bell")
    }
}
