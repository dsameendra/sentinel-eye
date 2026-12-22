import XCTest

/// S3 (AC-206): an account that must set up two-factor can't get past, close or escape the setup.
final class ForcedTwoFactorTests: StubBackedTestCase {
    func testSetupCannotBeDismissedAndEndsInTheShell() throws {
        try launch("signin")
        signIn(as: "limited")
        assertShows("forced2fa.secret")
        assertCannotBeDismissed(showing: "forced2fa.secret")

        // The Settings window is a second way in; it must not show settings either.
        app.typeKey(",", modifierFlags: .command)
        assertShows("settings.signedOut")
        assertAbsent("screen.settings")
        app.windows.containing(.any, identifier: "settings.signedOut").firstMatch.buttons[XCUIIdentifierCloseWindow].click()

        element("forced2fa.continueToVerify").click()
        assertShows("forced2fa.codeField")
        assertCannotBeDismissed(showing: "forced2fa.codeField")

        replaceText(in: "forced2fa.codeField", with: "000000")
        element("forced2fa.verify").click()
        assertShows("forced2fa.error")

        replaceText(in: "forced2fa.codeField", with: "123456")
        element("forced2fa.verify").click()
        assertShows("forced2fa.recoveryCodes")
        assertCannotBeDismissed(showing: "forced2fa.recoveryCodes")

        XCTAssertFalse(element("forced2fa.continue").isEnabled)
        element("forced2fa.acknowledgeToggle").click()
        element("forced2fa.continue").click()
        assertShows("screen.live")
    }

    func testSignOutIsTheOnlyOtherWayOut() throws {
        try launch("signin")
        signIn(as: "limited")
        assertShows("forced2fa.signOut")
        element("forced2fa.signOut").click()
        assertShows("signin.username")
        assertAbsent("nav.live")
    }

    private func assertCannotBeDismissed(showing identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("w", modifierFlags: .command)
        // Clicking outside the card must not help either.
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.95)).click()
        let closeButton = app.windows.firstMatch.buttons[XCUIIdentifierCloseWindow]
        XCTAssertFalse(closeButton.exists && closeButton.isEnabled, "the close button should be off", file: file, line: line)
        XCTAssertEqual(app.windows.count, 1, file: file, line: line)
        assertShows(identifier, timeout: 3, file: file, line: line)
        assertAbsent("nav.live", file: file, line: line)
    }
}
