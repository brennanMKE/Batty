// ShortcutsSettingsTests.swift

import AppKit
import XCTest

/// Settings ▸ Shortcuts: recording and resetting a binding works inside a
/// section. The sections and their rows are in the unit tests
/// `SettingsPaneContentTests`.
nonisolated final class ShortcutsSettingsTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    @MainActor
    private func openShortcuts(_ app: XCUIApplication) {
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        app.typeKey(",", modifierFlags: [.command])
        let shortcuts = app.toolbars.buttons["Shortcuts"]
        XCTAssertTrue(shortcuts.waitForExistence(timeout: 10))
        shortcuts.click()
    }

    @MainActor
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor
    private func bringIntoView(_ app: XCUIApplication, _ target: XCUIElement) {
        let scroll = app.scrollViews.firstMatch
        var attempts = 0
        while !target.isHittable, attempts < 20 {
            scroll.scroll(byDeltaX: 0, deltaY: -120)
            attempts += 1
        }
    }

    @MainActor
    func testRecordThenResetRestoresDefault() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        openShortcuts(app)

        let recorder = element(app, "shortcuts.recorder.newWindow")
        let reset = element(app, "shortcuts.reset.newWindow")
        XCTAssertTrue(element(app, "shortcuts.row.newWindow").waitForExistence(timeout: 5),
                      "row missing: Form did not build it")
        XCTAssertFalse(element(app, "shortcuts.row.newRemoteTerminal").exists, "Remote Terminals are off")
        XCTAssertTrue(recorder.waitForExistence(timeout: 5), "recorder not in AX tree")
        bringIntoView(app, recorder)
        recorder.click()
        app.typeKey("k", modifierFlags: [.command, .shift])

        let enabled = NSPredicate(format: "isEnabled == true")
        expectation(for: enabled, evaluatedWith: reset)
        waitForExpectations(timeout: 5)

        reset.click()
        let disabled = NSPredicate(format: "isEnabled == false")
        expectation(for: disabled, evaluatedWith: reset)
        waitForExpectations(timeout: 5)

        let resetAll = app.buttons["shortcuts.resetAll"]
        XCTAssertTrue(resetAll.waitForExistence(timeout: 5))
        resetAll.click()
    }
}
