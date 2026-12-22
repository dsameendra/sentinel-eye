import XCTest

/// Harness (not frozen) for the U-47/U-49/U-50 UI tests. Same launch contract as mac/build/ui_tests.sh from the app
/// wiring unit: stub backends on `SENTINEL_UI_STUB_PORTS` ("admin=port,viewer=port,..."), their app secret in
/// `SENTINEL_UI_STUB_SECRET`, and the app pointed at one with `SENTINEL_EYE_DEV_BACKEND_URL` / `_APP_SECRET`.
/// Without the script the tests skip, and the script counts a skip as a failure.
@MainActor
class FeatureUITestCase: XCTestCase {
    let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        app.terminate()
    }

    func launch(_ scenario: String, defaults: [String: String] = [:]) throws {
        let environment = ProcessInfo.processInfo.environment
        guard let ports = environment["SENTINEL_UI_STUB_PORTS"], let secret = environment["SENTINEL_UI_STUB_SECRET"] else {
            throw XCTSkip("Run these through mac/build/ui_tests.sh")
        }
        let pairs = ports.split(separator: ",").map { $0.split(separator: "=") }
        let port = try XCTUnwrap(pairs.first { $0.first == scenario[...] }?.last, "no stub backend named \(scenario)")

        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        for (key, value) in defaults { app.launchArguments += ["-\(key)", value] }
        app.launchEnvironment = [
            "SENTINEL_EYE_DEV_BACKEND_URL": "http://127.0.0.1:\(port)",
            "SENTINEL_EYE_DEV_APP_SECRET": secret,
        ]
        app.launch()
    }

    func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    func assertShows(_ identifier: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element(identifier).waitForExistence(timeout: timeout), "\(identifier) should be on screen", file: file, line: line)
    }

    func assertAbsent(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(element(identifier).exists, "\(identifier) should not be on screen", file: file, line: line)
    }

    /// Exact text shown anywhere, whether AppKit put it in the label or the value.
    func assertText(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "label == %@ OR value == %@", text, text)
        XCTAssertTrue(
            app.descendants(matching: .any).matching(predicate).firstMatch.waitForExistence(timeout: 10),
            "\"\(text)\" should be shown", file: file, line: line
        )
    }

    func assertGone(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element(identifier).waitForNonExistence(timeout: 5), "\(identifier) should go away", file: file, line: line)
    }
}
