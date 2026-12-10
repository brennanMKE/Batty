// RemoteViewsReadFromTests.swift

import XCTest

/// The view Pane header's Read from menu (#0874) stays out of sight while
/// the remote views gate is closed. Every UI-test launch has the Remote
/// Terminals opt-in off and no paired server; these tests never turn it on.
nonisolated final class RemoteViewsReadFromTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    @MainActor
    private func openSystemMetrics(in app: XCUIApplication) {
        let paneMenu = app.menuBars.firstMatch.menuBarItems["Pane"]
        paneMenu.click()
        let item = paneMenu.menus.firstMatch.children(matching: .menuItem)["System Metrics"]
        XCTAssertTrue(item.waitForExistence(timeout: 3), "Pane menu has no top-level System Metrics item")
        item.click()
        XCTAssertTrue(app.descendants(matching: .any)["system-metrics-pane"].waitForExistence(timeout: 20), "System Metrics did not open")
    }

    /// Right-clicks the System Metrics header's empty middle, beside its
    /// close button, and checks no Read from item appears.
    @MainActor
    private func assertHeaderHasNoReadFrom(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let closeButton = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "pane-close-button."))
            .firstMatch
        XCTAssertTrue(closeButton.waitForExistence(timeout: 5), "the view Pane has no close button", file: file, line: line)
        closeButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: 80, dy: 0))
            .rightClick()
        XCTAssertFalse(app.descendants(matching: .any)["pane-read-from"].waitForExistence(timeout: 2), "Read from must not appear with the gate closed", file: file, line: line)
        XCTAssertFalse(app.descendants(matching: .any)["pane-read-from.this-mac"].exists, file: file, line: line)
        XCTAssertFalse(app.menuItems["Read from"].exists, file: file, line: line)
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testSystemMetricsHeaderHasNoReadFromWhileGateClosed() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window")
        openSystemMetrics(in: app)
        assertHeaderHasNoReadFrom(in: app)
    }

    @MainActor
    func testReadFromAbsentWithRemoteViewsForcedOff() throws {
        let app = BattyUITestHarness.launchBatty(
            script: [],
            extraEnvironment: ["BATTY_UI_TEST_FORCE_REMOTE_VIEWS_OFF": "1"]
        )
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window")
        openSystemMetrics(in: app)
        assertHeaderHasNoReadFrom(in: app)
    }
}
