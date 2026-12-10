// ShortcutsSettingsTests.swift

import AppKit
import XCTest

/// Settings ▸ Shortcuts is grouped into sections, and recording and
/// resetting a binding still works inside a section.
nonisolated final class ShortcutsSettingsTests: XCTestCase {

    private static let sectionIDs = [
        "sessions", "tabs", "panes", "paneViews",
        "windowAndSidebar", "bellFeedAndReminders", "palettes",
    ]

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
    func testSectionHeadersAppearInOrder() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        openShortcuts(app)

        XCTAssertTrue(element(app, "shortcuts.section.sessions").waitForExistence(timeout: 5))
        for (upper, lower) in zip(Self.sectionIDs, Self.sectionIDs.dropFirst()) {
            let a = element(app, "shortcuts.section.\(upper)")
            let b = element(app, "shortcuts.section.\(lower)")
            XCTAssertTrue(a.waitForExistence(timeout: 5), "missing header \(upper)")
            XCTAssertTrue(b.waitForExistence(timeout: 5), "missing header \(lower)")
            bringIntoView(app, b)
            XCTAssertLessThan(a.frame.minY, b.frame.minY, "\(upper) should be above \(lower)")
        }
    }

    @MainActor
    func testBellFeedRowSitsUnderItsSection() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        openShortcuts(app)

        let header = element(app, "shortcuts.section.bellFeedAndReminders")
        let row = element(app, "shortcuts.row.toggleBellFeed")
        let next = element(app, "shortcuts.section.palettes")
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        bringIntoView(app, next)
        XCTAssertLessThan(header.frame.minY, row.frame.minY)
        XCTAssertLessThan(row.frame.minY, next.frame.minY)
    }

    /// UI-test launches have the Remote Terminals opt-in off, so the gated
    /// New Remote Terminal row is hidden (#0852).
    @MainActor
    func testNewRemoteTerminalRowHiddenWhileOptInOff() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        openShortcuts(app)

        XCTAssertTrue(element(app, "shortcuts.row.newTab").waitForExistence(timeout: 5))
        XCTAssertFalse(element(app, "shortcuts.row.newRemoteTerminal").exists)
        XCTAssertFalse(element(app, "shortcuts.row.createRemoteTerminal").exists)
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
