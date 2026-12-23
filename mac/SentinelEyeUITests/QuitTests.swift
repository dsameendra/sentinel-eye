import XCTest

/// The app replaces the standard Quit item (AppDelegate.quit()), so it has to prove that the item still quits.
final class QuitTests: StubBackedTestCase {
    func testCommandQQuits() throws {
        try launch("signin")
        assertShows("signin.username")
        XCTAssertEqual(app.menuBars.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Quit'")).count, 1)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
    }
}
