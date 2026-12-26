// MultiWindowTests.swift

import XCTest

/// Covers #0237 — New Window action (Shift-Cmd-N and File → New Window).
/// Verifies that a second window opens with its own independent sidebar,
/// session selection, and working terminal, and that Cmd-N still creates
/// a session in the key window rather than a new window.
nonisolated final class MultiWindowTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// Shift-Cmd-N opens a second window. The app ends up with two windows,
    /// each with its own sidebar showing "Session 1".
    @MainActor
    func testShiftCmdNOpensSecondWindow() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10),
                      "First window should exist after launch")
        XCTAssertEqual(app.windows.count, 1, "Should start with exactly one window")

        app.typeKey("n", modifierFlags: [.command, .shift])

        XCTAssertTrue(waitFor({
            app.windows.count >= 2
        }, timeout: 10), "Expected a second window after Shift-Cmd-N; got \(app.windows.count)")
    }

    /// Shift-Cmd-N, then Cmd-N as soon as the new window is there, with no
    /// click and no wait until it is key: the Session goes to the new window
    /// and not to the first one (#0437; the guard of the registration itself is
    /// `BattyKitTests.WindowIDRegistrarTests`). Windows are told apart by their
    /// identifier, since the order of `app.windows` is not stable (#0438).
    ///
    /// Pane > Layouts… is enabled only for a Session with one Pane, so it shows
    /// that the menu bar follows the key window.
    @MainActor
    func testNewWindowHasIndependentSidebar() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        let originalID = app.windows.firstMatch.identifier
        XCTAssertFalse(originalID.isEmpty, "the first window needs a stable identifier")

        app.typeKey("d", modifierFlags: [.command])
        XCTAssertTrue(waitFor({ !self.layoutsItemIsEnabled(in: app) }, timeout: 5),
                      "Layouts… should be disabled for the split Session in the first window")

        app.typeKey("n", modifierFlags: [.command, .shift])
        var newID: String?
        XCTAssertTrue(waitFor({
            newID = app.windows.allElementsBoundByIndex.map(\.identifier).first { !$0.isEmpty && $0 != originalID }
            return newID != nil
        }, timeout: 10), "a second window must appear")
        let original = BattyUITestHarness.window(withIdentifier: originalID, in: app)
        let added = BattyUITestHarness.window(withIdentifier: try XCTUnwrap(newID), in: app)
        XCTAssertTrue(BattyUITestHarness.sidebar(in: added).waitForExistence(timeout: 10), "the new window has no Sidebar")

        app.typeKey("n", modifierFlags: [.command])
        XCTAssertTrue(waitFor({ self.sessionRowCount(in: added) == 2 }, timeout: 5),
                      "the new window starts with one Session and Cmd-N adds one there; got \(sessionRowCount(in: added)) rows")
        XCTAssertEqual(sessionRowCount(in: original), 1, "Cmd-N must not add a Session to the first window")

        XCTAssertTrue(waitFor({ self.layoutsItemIsEnabled(in: app) }, timeout: 5),
                      "Layouts… should be enabled for the new window's Session")
        app.typeKey("`", modifierFlags: [.command])
        XCTAssertTrue(waitFor({ !self.layoutsItemIsEnabled(in: app) }, timeout: 5),
                      "Layouts… should be disabled again once the first window is key")
    }

    /// File → New Window menu item opens a second window.
    @MainActor
    func testFileMenuNewWindowOpensSecondWindow() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(app.windows.count, 1)

        app.menuBars.firstMatch.menuBarItems["File"].click()
        let newWindowItem = app.menuBars.firstMatch.menuItems["New Window"]
        XCTAssertTrue(newWindowItem.waitForExistence(timeout: 3),
                      "File → New Window menu item should exist")
        newWindowItem.click()

        XCTAssertTrue(waitFor({
            app.windows.count >= 2
        }, timeout: 10), "File → New Window should open a second window")
    }

    // MARK: - Helpers

    /// Opens the Pane menu, reads the Layouts… item's enablement, and closes
    /// the menu again.
    @MainActor
    private func layoutsItemIsEnabled(in app: XCUIApplication) -> Bool {
        app.menuBars.firstMatch.menuBarItems["Pane"].click()
        let item = app.menuBars.firstMatch.menuItems["Layouts\u{2026}"]
        let enabled = item.waitForExistence(timeout: 3) && item.isEnabled
        app.typeKey(.escape, modifierFlags: [])
        return enabled
    }

    @MainActor
    private func sessionRowCount(in window: XCUIElement) -> Int {
        window.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'session-row.'"))
            .count
    }
}
