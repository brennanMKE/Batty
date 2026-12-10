// RemoteTerminalsMenuTests.swift

import XCTest

/// With the Remote Terminals opt-in off (every UI-test launch), the File menu
/// shows no remote items. Never toggles the opt-in.
nonisolated final class RemoteTerminalsMenuTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testFileMenuHasNoRemoteItemsWhileOptInOff() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        app.menuBars.firstMatch.menuBarItems["File"].click()
        let menuBar = app.menuBars.firstMatch
        XCTAssertTrue(menuBar.menuItems["New Window"].waitForExistence(timeout: 5))
        for identifier in ["menu.file.createRemoteTerminal", "menu.file.newRemoteTerminal", "menu.file.showRemoteTerminals", "menu.file.endRemoteTerminal"] {
            XCTAssertFalse(menuBar.menuItems[identifier].exists, "\(identifier) must be hidden with the opt-in off")
        }
        app.typeKey(.escape, modifierFlags: [])
    }
}
