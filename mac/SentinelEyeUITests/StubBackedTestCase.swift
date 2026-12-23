import XCTest

/// Launches the app against one of the backends `mac/build/ui_tests.sh` started. Without that script the tests skip,
/// and the script counts a skip as a failure.
@MainActor
class StubBackedTestCase: XCTestCase {
    static let password = "correct-horse-battery"
    let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        app.terminate()
    }

    func launch(_ backend: String, secret: String? = nil) throws {
        let environment = ProcessInfo.processInfo.environment
        guard let ports = environment["SENTINEL_UI_STUB_PORTS"], let stubSecret = environment["SENTINEL_UI_STUB_SECRET"] else {
            throw XCTSkip("Run these through mac/build/ui_tests.sh")
        }
        let pairs = ports.split(separator: ",").map { $0.split(separator: "=") }
        let port = try XCTUnwrap(pairs.first { $0.first == backend[...] }?.last, "no stub backend named \(backend)")

        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        app.launchEnvironment = [
            "SENTINEL_EYE_DEV_BACKEND_URL": "http://127.0.0.1:\(port)",
            "SENTINEL_EYE_DEV_APP_SECRET": secret ?? stubSecret,
        ]
        app.launch()
    }

    func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    func assertShows(_ identifier: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(
            element(identifier).waitForExistence(timeout: timeout),
            "\(identifier) should be on screen", file: file, line: line
        )
    }

    func assertAbsent(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(element(identifier).exists, "\(identifier) should not be on screen", file: file, line: line)
    }

    func signIn(as username: String, password: String = StubBackedTestCase.password) {
        assertShows("signin.username")
        replaceText(in: "signin.username", with: username)
        replaceText(in: "signin.password", with: password)
        element("signin.submit").click()
    }

    func replaceText(in identifier: String, with text: String) {
        let field = element(identifier)
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text)
    }

    /// The text an element shows, wherever AppKit put it.
    func text(of identifier: String) -> String {
        let shown = element(identifier)
        let texts = [shown] + shown.descendants(matching: .staticText).allElementsBoundByIndex
        return texts.map { "\($0.label) \($0.value as? String ?? "")" }.joined(separator: " ")
    }
}
