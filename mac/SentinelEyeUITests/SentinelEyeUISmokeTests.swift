import XCTest

final class SentinelEyeUISmokeTests: XCTestCase {
    @MainActor
    func testAppLaunchesAndShowsWindow() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(
            window.waitForExistence(timeout: 10),
            "SentinelEye should present a window within 10 seconds of launch"
        )
    }
}
