// SessionPickerUITests.swift

import XCTest

/// The Session picker (⌘K): choose by typing, go back and forth, close it,
/// and type in the terminal afterwards.
///
/// Runs only through `tools/run-ui-tests-vm.sh`, never on a host Mac.
nonisolated final class SessionPickerUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    /// Session 1, Alpha and Beta, with Session 1 selected after Alpha.
    @MainActor
    private func launch() -> XCUIApplication {
        let app = BattyUITestHarness.launchBatty(script: [
            ["intent": "createSession", "name": "Alpha"],
            ["intent": "createSession", "name": "Beta"],
        ])
        XCTAssertNil(BattyUITestHarness.waitForDriverErrors(), "Driver script failed")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        selectSessionOneAfterAlpha(in: app)
        return app
    }

    @MainActor
    private func selectSessionOneAfterAlpha(in app: XCUIApplication) {
        app.typeKey("2", modifierFlags: .command)
        assertSelected("Alpha", in: app)
        app.typeKey("1", modifierFlags: .command)
        assertSelected("Session 1", in: app)
    }

    @MainActor
    private func assertSelected(_ title: String, in app: XCUIApplication, line: UInt = #line) {
        let row = BattyUITestHarness.sessionRow(named: title, in: app)
        XCTAssertTrue(waitFor({ (row.value as? String)?.hasPrefix("selected") == true }, timeout: 5), "\(title) isn't selected", line: line)
    }

    @MainActor
    private func picker(in app: XCUIApplication) -> XCUIElement {
        BattyUITestHarness.element("session-picker.root", in: app)
    }

    @MainActor
    private func open(in app: XCUIApplication, line: UInt = #line) {
        app.typeKey("k", modifierFlags: .command)
        XCTAssertTrue(picker(in: app).waitForExistence(timeout: 5), "⌘K opened no picker", line: line)
    }

    @MainActor
    private func assertCloses(in app: XCUIApplication, line: UInt = #line) {
        let picker = picker(in: app)
        XCTAssertTrue(waitFor({ !picker.exists }, timeout: 5), "the picker stayed", line: line)
    }

    /// Kept also when the test passes, for a look at the picker.
    @MainActor
    private func attachScreenshot(_ name: String, of app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The keyboard is in the front terminal: a command typed there runs.
    @MainActor
    private func assertTypingRuns(_ name: String, in app: XCUIApplication, line: UInt = #line) {
        let path = BattyUITestHarness.sentinelPath(named: name)
        app.typeText("touch '\(path)'")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: path, timeout: 10), "what was typed didn't reach the terminal", line: line)
    }

    @MainActor
    func testEveryWayToOpenChooseAndClose() throws {
        let shared = SharedLaunch(self, isReady: { $0.sheets.count == 0 && !self.picker(in: $0).exists }) { self.launch() }
        defer { shared.end() }
        shared.step("TypeAndReturnSwitchesAndTheTerminalHasTheKeyboard", typeAndReturnSwitchesAndTheTerminalHasTheKeyboard)
        shared.step("CommandKReturnGoesBackAndForth", commandKReturnGoesBackAndForth)
        shared.step("ArrowsMoveTheSelection", arrowsMoveTheSelection)
        shared.step("ClickSwitches", clickSwitches)
        shared.step("EscapeAndASecondCommandKCloseItAndGiveTheKeyboardBack", escapeAndASecondCommandKCloseItAndGiveTheKeyboardBack)
        shared.step("TheMenuItemAndThePaletteRowOpenIt", theMenuItemAndThePaletteRowOpenIt)
    }

    @MainActor
    private func typeAndReturnSwitchesAndTheTerminalHasTheKeyboard(_ app: XCUIApplication) throws {
        selectSessionOneAfterAlpha(in: app)
        open(in: app)
        attachScreenshot("session-picker-open", of: app)
        app.typeText("bet")
        let beta = BattyUITestHarness.element("session-picker.row.Beta", in: app)
        let alpha = BattyUITestHarness.element("session-picker.row.Alpha", in: app)
        XCTAssertTrue(waitFor({ beta.exists && !alpha.exists }, timeout: 5))
        app.typeKey(.return, modifierFlags: [])
        assertCloses(in: app)
        assertSelected("Beta", in: app)
        assertTypingRuns("session-picker-return", in: app)
    }

    @MainActor
    private func commandKReturnGoesBackAndForth(_ app: XCUIApplication) throws {
        selectSessionOneAfterAlpha(in: app)
        for title in ["Alpha", "Session 1", "Alpha"] {
            open(in: app)
            app.typeKey(.return, modifierFlags: [])
            assertCloses(in: app)
            assertSelected(title, in: app)
        }
    }

    /// Nothing waits for the picker, and nothing may reach the terminal.
    @MainActor
    func testKeysTypedRightAfterCommandKGoToThePicker() throws {
        let app = launch()
        defer { app.terminate() }
        app.typeKey("k", modifierFlags: .command)
        app.typeText("beta\r")
        assertSelected("Beta", in: app)
        assertCloses(in: app)
        app.typeKey("k", modifierFlags: .command)
        app.typeKey(.return, modifierFlags: [])
        assertSelected("Session 1", in: app)
        assertCloses(in: app)
        assertTypingRuns("session-picker-ahead", in: app)
    }

    @MainActor
    private func arrowsMoveTheSelection(_ app: XCUIApplication) throws {
        selectSessionOneAfterAlpha(in: app)
        open(in: app)
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        assertCloses(in: app)
        assertSelected("Beta", in: app)
    }

    @MainActor
    private func clickSwitches(_ app: XCUIApplication) throws {
        selectSessionOneAfterAlpha(in: app)
        open(in: app)
        let beta = BattyUITestHarness.element("session-picker.row.Beta", in: app)
        XCTAssertTrue(beta.waitForExistence(timeout: 5))
        beta.click()
        assertCloses(in: app)
        assertSelected("Beta", in: app)
    }

    @MainActor
    private func escapeAndASecondCommandKCloseItAndGiveTheKeyboardBack(_ app: XCUIApplication) throws {
        selectSessionOneAfterAlpha(in: app)
        open(in: app)
        app.typeKey(.escape, modifierFlags: [])
        assertCloses(in: app)
        assertSelected("Session 1", in: app)
        assertTypingRuns("session-picker-escape", in: app)

        open(in: app)
        app.typeKey("k", modifierFlags: .command)
        assertCloses(in: app)
        assertSelected("Session 1", in: app)
        assertTypingRuns("session-picker-again", in: app)
    }

    @MainActor
    private func theMenuItemAndThePaletteRowOpenIt(_ app: XCUIApplication) throws {
        selectSessionOneAfterAlpha(in: app)
        app.menuBars.menuBarItems["Session"].click()
        app.menuItems["Switch Session\u{2026}"].firstMatch.click()
        XCTAssertTrue(picker(in: app).waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        assertCloses(in: app)
        BattyUITestHarness.runPaletteRow("Switch Session", in: app)
        XCTAssertTrue(picker(in: app).waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        assertCloses(in: app)
    }

    @MainActor
    func testReturnGoesBackToTheOtherWindow() throws {
        let app = launch()
        defer { app.terminate() }
        let original = app.windows.firstMatch.identifier
        app.typeKey("n", modifierFlags: [.command, .shift])
        XCTAssertTrue(waitFor({
            let front = app.windows.element(boundBy: 0).identifier
            return app.windows.count >= 2 && !front.isEmpty && front != original
        }, timeout: 10), "the new window must become frontmost before keys are sent")
        open(in: app)
        app.typeKey(.return, modifierFlags: [])
        assertCloses(in: app)
        XCTAssertTrue(waitFor({ app.windows.element(boundBy: 0).identifier == original }, timeout: 5), "the first window didn't come forward")
        assertTypingRuns("session-picker-window", in: app)
    }
}
