import XCTest

/// What each role finds in the shell (F-003, F-007, U-29).
final class ShellRoleTests: StubBackedTestCase {
    func testViewerCanOnlyWatchLive() throws {
        try launch("viewer")
        assertLiveOnlyShell()
        element("shell.accountMenu").click()
        assertShows("account.signOut")
        assertAbsent("account.openUsersAndSecurity")
    }

    func testOperatorReachesEveryScreenButNotUserManagement() throws {
        try launch("operator")
        assertFullShell()
        element("shell.accountMenu").click()
        assertShows("account.signOut")
        assertAbsent("account.openUsersAndSecurity")
    }

    func testAdminReachesEveryScreenAndUserManagement() throws {
        try launch("admin")
        assertFullShell()
        element("shell.accountMenu").click()
        assertShows("account.openUsersAndSecurity")
        element("account.openUsersAndSecurity").click()
        assertShows("screen.settings")
        XCTAssertTrue(text(of: "screen.settings.detail").contains("security"))
    }

    func testSettingsAndShortcutsHaveTheirOwnWindows() throws {
        try launch("admin")
        assertShows("screen.live")
        XCTAssertEqual(app.windows.count, 1)
        app.typeKey(",", modifierFlags: .command)
        assertShows("screen.settings", timeout: 5)
        app.menuBars.menuBarItems["Help"].click()
        app.menuItems["Keyboard Shortcuts"].click()
        assertShows("screen.shortcuts", timeout: 5)
    }

    func testPairedDeviceCanOnlyWatchLiveAndSignItselfOut() throws {
        try launch("device-viewer")
        assertLiveOnlyShell()
        element("shell.accountMenu").click()
        assertShows("account.signOutDevice")
        assertAbsent("account.signOut")
    }

    func testTrustedNetworkViewerCanSignInOrStay() throws {
        try launch("bypass-viewer")
        assertLiveOnlyShell()
        element("shell.accountMenu").click()
        assertShows("account.signIn")
        element("account.signIn").click()
        assertShows("signin.username")
        element("signin.cancel").click()
        assertShows("screen.live")
    }

    private func assertFullShell(file: StaticString = #filePath, line: UInt = #line) {
        assertShows("screen.live", file: file, line: line)
        for destination in ["playback", "events", "settings", "account", "live"] {
            element("nav.\(destination)").click()
            assertShows("screen.\(destination)", timeout: 5, file: file, line: line)
        }
        assertShows("shell.exports", file: file, line: line)
        element("shell.exports").click()
        assertShows("screen.exports", timeout: 5, file: file, line: line)
        app.typeKey(.escape, modifierFlags: [])
    }

    private func assertLiveOnlyShell(file: StaticString = #filePath, line: UInt = #line) {
        assertShows("screen.live", file: file, line: line)
        assertAbsent("shell.exports", file: file, line: line)
        for destination in ["playback", "events"] {
            assertAbsent("nav.\(destination)", file: file, line: line)
            element("nav.\(destination).locked").click()
            assertShows("shell.toast", timeout: 5, file: file, line: line)
            assertAbsent("screen.\(destination)", file: file, line: line)
            assertShows("screen.live", file: file, line: line)
        }
    }
}
