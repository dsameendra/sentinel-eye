import XCTest

/// The app Xcode builds has no backend in Resources (mac/build/build-bundle.sh adds it), which is what a damaged
/// download looks like: the app must say so and stay open.
final class MissingBackendTests: StubBackedTestCase {
    func testIncompleteAppShowsTheErrorAndRetryChecksAgain() {
        let dataDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sentinel-missing-backend-\(UUID().uuidString)").path
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        app.launchEnvironment = ["SENTINEL_EYE_DEV_DATA_DIR": dataDirectory]
        app.launch()

        assertShows("launch.error")
        XCTAssertFalse(text(of: "launch.error.title").trimmingCharacters(in: .whitespaces).isEmpty)
        XCTAssertFalse(text(of: "launch.error.message").trimmingCharacters(in: .whitespaces).isEmpty)
        assertAbsent("signin.username")

        element("launch.retry").click()
        assertShows("launch.error")
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dataDirectory), "nothing may be written")
    }
}
