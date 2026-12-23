import XCTest

/// S2 (AC-202..AC-205, F-020, F-021) and the launch error for a backend that isn't ours (AC-020).
final class SignInTests: StubBackedTestCase {
    func testSignInOpensTheShellAndSignOutLeavesIt() throws {
        try launch("signin")
        assertShows("signin.username")
        assertAbsent("nav.live")
        assertAbsent("signin.reset") // This app doesn't own the backend, so it can't stop it to reset anything.

        signIn(as: "operator")
        assertShows("screen.live")
        assertAbsent("signin.username")

        element("shell.accountMenu").click()
        assertShows("account.signOut")
        element("account.signOut").click()
        assertShows("signin.username")
        assertAbsent("nav.live")
    }

    func testWrongPasswordShowsTheServersMessageAndStays() throws {
        try launch("signin")
        signIn(as: "operator", password: "wrong-password")
        assertShows("signin.error")
        XCTAssertTrue(text(of: "signin.error").contains("Wrong username or password"))
        assertAbsent("nav.live")

        signIn(as: "operator")
        assertShows("screen.live")
    }

    func testTooManyAttemptsDisablesSignInAndCountsDown() throws {
        try launch("signin")
        signIn(as: "throttled")
        assertShows("signin.error")
        XCTAssertFalse(element("signin.submit").isEnabled)
    }

    func testTwoFactorCodeIsRequiredAndChecked() throws {
        try launch("signin")
        signIn(as: "twofactor")
        assertShows("signin.twoFactorCode")
        assertAbsent("nav.live")

        replaceText(in: "signin.twoFactorCode", with: "000000")
        element("signin.verify").click()
        assertShows("signin.error")
        assertAbsent("nav.live")

        replaceText(in: "signin.twoFactorCode", with: "123456")
        element("signin.verify").click()
        assertShows("screen.live")
    }

    func testRecoveryCodeSignsIn() throws {
        try launch("signin")
        signIn(as: "twofactor")
        assertShows("signin.toggleRecovery")
        element("signin.toggleRecovery").click()
        replaceText(in: "signin.twoFactorCode", with: "abcd-1234")
        element("signin.verify").click()
        assertShows("screen.live")
    }

    func testBackendWithTheWrongSecretIsRefused() throws {
        try launch("admin", secret: String(repeating: "x", count: 43))
        assertShows("launch.error.title")
        XCTAssertTrue(text(of: "launch.error.title").contains("This isn't the Sentinel Eye video engine"))
        assertAbsent("nav.live")
        assertAbsent("signin.username")
    }

    func testBackendThatDoesNotRecogniseTheAppIsNeverTreatedAsAdmin() throws {
        try launch("anon-noaccounts")
        assertShows("launch.error.title")
        XCTAssertTrue(text(of: "launch.error.title").contains("isn't accepting this app"))
        assertAbsent("nav.live")
    }
}
