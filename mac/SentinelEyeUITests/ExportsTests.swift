import XCTest

/// U-50 UI (AC-511, AC-514, F-100). Data: tools/stub_routes/exports.json; scenario "none" lists no jobs.
/// Identifiers: shell.exports, screen.exports, exports.row.<job>, exports.download.<job>, exports.cancel.<job>,
/// exports.reveal.<job>.
final class ExportsTests: FeatureUITestCase {
    private func openTray() throws {
        try launch("admin")
        assertShows("shell.exports")
        element("shell.exports").click()
        assertShows("screen.exports")
        assertShows("exports.row.done1")
    }

    func testRowsActionsAndFooter() throws {
        try openTray()
        for job in ["old1", "run1", "q1"] { assertShows("exports.row.\(job)") }
        assertShows("exports.download.done1")
        assertAbsent("exports.download.old1")
        assertAbsent("exports.download.run1")
        assertShows("exports.cancel.run1")
        assertShows("exports.cancel.q1")
        assertAbsent("exports.cancel.done1")
        assertText("Exports run one at a time and are kept for 2 hours.")
    }

    func testShowInFinderWaitsForASave() throws {
        try openTray()
        assertShows("exports.reveal.done1")
        XCTAssertFalse(element("exports.reveal.done1").isEnabled)
    }

    func testCancellingAFinishedExportSaysSo() throws {
        try openTray()
        element("exports.cancel.q1").click()
        assertText("That export has already finished (done)")
    }

    func testButtonHiddenWithNoJobs() throws {
        try launch("none")
        assertShows("screen.live")
        XCTAssertFalse(element("shell.exports").waitForExistence(timeout: 3))
    }

    func testViewerHasNoExports() throws {
        try launch("viewer")
        assertShows("screen.live")
        assertAbsent("shell.exports")
    }
}
