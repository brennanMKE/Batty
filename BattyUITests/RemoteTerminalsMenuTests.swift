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
        for identifier in ["menu.file.createRemoteTerminal", "menu.file.newRemoteTerminal", "menu.file.endRemoteTerminal", "menu.file.openProjectOnServer"] {
            XCTAssertFalse(menuBar.menuItems[identifier].exists, "\(identifier) must be hidden with the opt-in off")
        }
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testNoRemoteTerminalsToolbarItemWhileOptInOff() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.buttons["toolbar.bell-feed"].waitForExistence(timeout: 5))
        XCTAssertFalse(window.buttons["toolbar.remote-terminals"].exists, "no Remote Terminals toolbar item with the opt-in off")

        app.menuBars.firstMatch.menuBarItems["Window"].click()
        let menuBar = app.menuBars.firstMatch
        XCTAssertTrue(menuBar.menuItems["Show Reminders"].waitForExistence(timeout: 5))
        XCTAssertFalse(menuBar.menuItems["menu.window.showRemoteTerminals"].exists, "no Window › Show Remote Terminals with the opt-in off")
        app.typeKey(.escape, modifierFlags: [])
    }
}
