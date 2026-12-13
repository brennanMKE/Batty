// RemoteTerminalsMenuTests.swift

import XCTest

/// With the Remote Terminals opt-in off, the File menu shows no remote items.
/// The closed-gate tests launch without the opt-in; the others turn it on for
/// one launch through the argument domain, with the stand-in Paired Server.
/// Never toggles the opt-in in Settings.
nonisolated final class RemoteTerminalsMenuTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// SwiftUI `Commands` don't pass `.accessibilityIdentifier` on to the
    /// NSMenuItem (they all read `menuAction:`), so the menu bar's remote items
    /// are found by title.
    static let fileMenuRemoteTitles = ["New Remote Terminal", "New Remote Terminal\u{2026}", "Open Project on Server", "End Remote Terminal"]
    static let showRemoteTerminalsTitle = "Show Remote Terminals"

    @MainActor
    func testFileMenuHasNoRemoteItemsWhileOptInOff() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        app.menuBars.firstMatch.menuBarItems["File"].click()
        let menuBar = app.menuBars.firstMatch
        XCTAssertTrue(menuBar.menuItems["New Window"].waitForExistence(timeout: 5))
        for title in Self.fileMenuRemoteTitles {
            XCTAssertFalse(menuBar.menuItems[title].exists, "\(title) must be hidden with the opt-in off")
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
        XCTAssertFalse(menuBar.menuItems[Self.showRemoteTerminalsTitle].exists, "no Window › Show Remote Terminals with the opt-in off")
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testToolbarItemAppearsWithOptInAndPairedServer() throws {
        let app = BattyUITestHarness.launchBattyWithRemoteServer(scenario: "disconnected")
        defer { app.terminate() }
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.buttons["toolbar.remote-terminals"].waitForExistence(timeout: 10), "the Remote Terminals toolbar item shows with the opt-in and a paired server")

        app.menuBars.firstMatch.menuBarItems["Window"].click()
        let menuBar = app.menuBars.firstMatch
        XCTAssertTrue(menuBar.menuItems[Self.showRemoteTerminalsTitle].waitForExistence(timeout: 5), "Window › Show Remote Terminals shows with the opt-in and a paired server")
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor
    func testFileMenuHasRemoteItemsWithOptInAndPairedServer() throws {
        let app = BattyUITestHarness.launchBattyWithRemoteServer(scenario: "disconnected")
        defer { app.terminate() }
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        // The toolbar item appears once the server list has loaded.
        XCTAssertTrue(window.buttons["toolbar.remote-terminals"].waitForExistence(timeout: 10))

        app.menuBars.firstMatch.menuBarItems["File"].click()
        let menuBar = app.menuBars.firstMatch
        XCTAssertTrue(menuBar.menuItems["New Window"].waitForExistence(timeout: 5))
        for title in Self.fileMenuRemoteTitles {
            XCTAssertTrue(menuBar.menuItems[title].exists, "\(title) shows with the opt-in and a paired server")
        }
        app.typeKey(.escape, modifierFlags: [])
    }
}
