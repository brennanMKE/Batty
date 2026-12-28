// SessionReminderTests.swift

import XCTest

/// Session Reminders (#0514) and the Quick Reminder bar (#0631): keys, focus
/// and menus. Time never passes here: the app is launched with
/// `BATTY_UI_TEST_REMINDER_CLOCK=manual`, which freezes the Reminder clock.
/// The rest is in BattyKit's `RemindersViewTests` and
/// `AppStateStoreReminderTests`.
///
/// Runs only through `tools/run-ui-tests-vm.sh`, never on a host Mac.
nonisolated final class SessionReminderTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    // MARK: - Helpers

    @MainActor
    private func launch(script: [[String: Any]]) -> XCUIApplication {
        let app = BattyUITestHarness.launchBatty(
            script: script,
            extraEnvironment: ["BATTY_UI_TEST_REMINDER_CLOCK": "manual"])
        XCTAssertNil(BattyUITestHarness.waitForDriverErrors(), "Driver script failed")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        return app
    }

    /// The Sidebar cell merges its children into one element, so a row's
    /// Reminder state is part of the row's own value: "..., reminder pending:
    /// <time and note>" or "..., reminder due".
    @MainActor
    private func reminderState(_ title: String, in app: XCUIApplication) -> String? {
        let value = BattyUITestHarness.sessionRow(named: title, in: app).value as? String
        guard let range = value?.range(of: "reminder ") else { return nil }
        return String(value![range.lowerBound...])
    }

    @MainActor
    private func hasPendingReminder(_ title: String, in app: XCUIApplication) -> Bool {
        reminderState(title, in: app)?.hasPrefix("reminder pending") == true
    }

    /// The open row context menu. The menu bar's Session menu also has a
    /// "Remind Me…" item, which acts on the selected Session rather than the
    /// clicked row, so every lookup is scoped to the menu holding the
    /// context-menu-only "Reset Name" item.
    @MainActor
    private func rowContextMenu(in app: XCUIApplication) -> XCUIElementQuery {
        app.menus.containing(NSPredicate(format: "title == 'Reset Name'"))
    }

    @MainActor
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor
    private func bar(in app: XCUIApplication) -> XCUIElement { element("reminder-bar", in: app) }

    @MainActor
    private func barText(in app: XCUIApplication) -> XCUIElement { element("reminder-bar.text", in: app) }

    /// Chooses `item` from the row's context menu: "Remind Me…",
    /// "Edit Reminder…" or "Cancel Reminder".
    @MainActor
    private func chooseFromContextMenu(_ item: String, onRowNamed title: String, in app: XCUIApplication) {
        let row = BattyUITestHarness.sessionRow(named: title, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "session-row.\(title) must exist")
        row.rightClick()
        let entry = rowContextMenu(in: app).menuItems[item].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5), "The row's context menu must offer \(item)")
        entry.click()
    }

    /// Opens the Quick Reminder bar from the row's context menu.
    @MainActor
    private func openBarFromContextMenu(onRowNamed title: String, in app: XCUIApplication) {
        chooseFromContextMenu("Remind Me\u{2026}", onRowNamed: title, in: app)
        XCTAssertTrue(bar(in: app).waitForExistence(timeout: 5), "Remind Me… must open the Quick Reminder bar")
    }

    @MainActor
    private func openBarWithShortcut(in app: XCUIApplication) {
        app.typeKey("r", modifierFlags: [.command, .shift])
        XCTAssertTrue(bar(in: app).waitForExistence(timeout: 5), "⇧⌘R must open the Quick Reminder bar")
    }

    /// Types `text` into the bar (focus is already in its field) and
    /// commits it with Return.
    @MainActor
    private func setReminder(_ text: String, in app: XCUIApplication) {
        app.typeText(text)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.bar(in: app).exists }, timeout: 5), "Return must close the bar")
    }

    @MainActor
    private func selectRow(_ title: String, in app: XCUIApplication) {
        BattyUITestHarness.sessionRow(named: title, in: app).click()
        XCTAssertTrue(waitFor({ (BattyUITestHarness.sessionRow(named: title, in: app).value as? String)?.hasPrefix("selected") == true }, timeout: 5),
                      "\(title) must be selected")
    }

    /// From the row's context menu, so that the next step starts without one.
    @MainActor
    private func cancelReminder(on title: String, in app: XCUIApplication) {
        chooseFromContextMenu("Cancel Reminder", onRowNamed: title, in: app)
        XCTAssertTrue(waitFor({ self.reminderState(title, in: app) == nil }, timeout: 5), "Cancel Reminder must remove the Reminder")
    }

    /// Between two steps the bar and any sheet are closed, and Alpha has no Reminder.
    @MainActor
    private func sharedLaunch(script: [[String: Any]]) -> SharedLaunch {
        SharedLaunch(self, isReady: { app in
            app.sheets.count == 0 && !self.bar(in: app).exists && self.reminderState("Alpha", in: app) == nil
        }) { self.launch(script: script) }
    }

    // MARK: - Tests

    @MainActor
    func testSettingAReminderInTheBar() throws {
        let shared = sharedLaunch(script: [
            ["intent": "createSession", "name": "Alpha"],
            ["intent": "createSession", "name": "Beta"],
            ["intent": "createSession", "name": "Gamma"],
        ])
        defer { shared.end() }
        shared.step("RemindMeFromContextMenuShowsPendingBadge", remindMeFromContextMenuShowsPendingBadge)
        shared.step("ShiftCommandROpensTheBarReadyToType", shiftCommandROpensTheBarReadyToType)
        shared.step("CommandDigitChoosesItsRowWithTheTypedText", commandDigitChoosesItsRowWithTheTypedText)
        shared.step("PickDateAndTimeSetsTheReminder", pickDateAndTimeSetsTheReminder)
        shared.step("EscapeClosesTheBarAndSetsNothing", escapeClosesTheBarAndSetsNothing)
    }

    /// Remind Me… from the row's context menu opens the bar; typed text and
    /// Return set a Reminder that carries the text. The Session menu then
    /// offers to edit or cancel it, and Cancel Reminder does.
    @MainActor
    private func remindMeFromContextMenuShowsPendingBadge(_ app: XCUIApplication) throws {
        selectRow("Alpha", in: app)

        openBarFromContextMenu(onRowNamed: "Alpha", in: app)
        setReminder("check the deploy", in: app)

        XCTAssertTrue(waitFor({ self.hasPendingReminder("Alpha", in: app) }, timeout: 5),
                      "A pending Reminder must show in the row's value, got: \(String(describing: BattyUITestHarness.sessionRow(named: "Alpha", in: app).value))")
        XCTAssertTrue(reminderState("Alpha", in: app)?.contains("check the deploy") == true,
                      "The row must carry the text, got: \(String(describing: reminderState("Alpha", in: app)))")
        XCTAssertNil(reminderState("Session 1", in: app), "Only the Session that was targeted gets a Reminder")

        let menuBar = app.menuBars.firstMatch
        menuBar.menuBarItems["Session"].click()
        XCTAssertTrue(menuBar.menuItems["Edit Reminder\u{2026}"].waitForExistence(timeout: 5), "The Session menu must offer Edit Reminder… while one is pending")
        XCTAssertFalse(menuBar.menuItems["Remind Me\u{2026}"].exists)
        menuBar.menuItems["Cancel Reminder"].click()
        XCTAssertTrue(waitFor({ self.reminderState("Alpha", in: app) == nil }, timeout: 5), "Cancel Reminder must remove the Reminder")
    }

    /// ⇧⌘R opens the bar with the cursor already in its field: typing with
    /// no click, then Return, sets the Reminder with that text.
    @MainActor
    private func shiftCommandROpensTheBarReadyToType(_ app: XCUIApplication) throws {
        selectRow("Alpha", in: app)

        openBarWithShortcut(in: app)
        setReminder("ship the release", in: app)

        XCTAssertTrue(waitFor({ self.hasPendingReminder("Alpha", in: app) }, timeout: 5))
        XCTAssertTrue(reminderState("Alpha", in: app)?.contains("ship the release") == true,
                      "Typing without a click must land in the bar's field, got: \(String(describing: reminderState("Alpha", in: app)))")
        cancelReminder(on: "Alpha", in: app)
    }

    /// ⌘3 chooses In 30 Minutes with the typed text, and is not taken by the
    /// Session menu's ⌘3 "Session 3" item: the selected Session stays.
    @MainActor
    private func commandDigitChoosesItsRowWithTheTypedText(_ app: XCUIApplication) throws {
        selectRow("Alpha", in: app)

        openBarWithShortcut(in: app)
        app.typeText("thirty")
        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(waitFor({ !self.bar(in: app).exists }, timeout: 5), "⌘3 must commit and close the bar")

        XCTAssertTrue(waitFor({ self.hasPendingReminder("Alpha", in: app) }, timeout: 5))
        XCTAssertTrue(reminderState("Alpha", in: app)?.contains("thirty") == true)
        XCTAssertTrue((BattyUITestHarness.sessionRow(named: "Alpha", in: app).value as? String)?.hasPrefix("selected") == true,
                      "⌘3 in the bar must not switch Sessions")
        XCTAssertNil(reminderState("Beta", in: app), "⌘3 must not reach Session 3")
        cancelReminder(on: "Alpha", in: app)
    }

    /// ⌘6 opens Pick Date & Time…; Return takes the default time.
    @MainActor
    private func pickDateAndTimeSetsTheReminder(_ app: XCUIApplication) throws {
        selectRow("Alpha", in: app)

        openBarWithShortcut(in: app)
        app.typeText("picked")
        app.typeKey("6", modifierFlags: .command)
        XCTAssertTrue(element("reminder-bar.picker", in: app).waitForExistence(timeout: 5), "⌘6 must show the picker")
        XCTAssertTrue(element("reminder-bar.summary", in: app).exists)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.bar(in: app).exists }, timeout: 5), "Return must commit the picked time")

        XCTAssertTrue(waitFor({ self.hasPendingReminder("Alpha", in: app) }, timeout: 5))
        XCTAssertTrue(reminderState("Alpha", in: app)?.contains("picked") == true)
        cancelReminder(on: "Alpha", in: app)
    }

    /// Escape closes the bar and sets nothing.
    @MainActor
    private func escapeClosesTheBarAndSetsNothing(_ app: XCUIApplication) throws {
        selectRow("Alpha", in: app)

        openBarWithShortcut(in: app)
        app.typeText("never mind")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.bar(in: app).exists }, timeout: 5), "Escape must close the bar")
        XCTAssertNil(reminderState("Alpha", in: app))
    }

    /// The Command Palette's Remind Me… closes the palette and opens the bar,
    /// ready to type.
    @MainActor
    func testPaletteRemindMeSwapsIntoTheBar() throws {
        let app = launch(script: [["intent": "createSession", "name": "Alpha"]])
        defer { app.terminate() }

        app.typeKey("p", modifierFlags: [.command, .shift])
        let palette = element("command-palette.root", in: app)
        XCTAssertTrue(palette.waitForExistence(timeout: 5))
        palette.typeText("Remind Me")
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(bar(in: app).waitForExistence(timeout: 5), "Remind Me… in the palette must open the bar")
        XCTAssertFalse(palette.exists, "The palette must be closed")

        app.typeText("from the palette")
        XCTAssertEqual(barText(in: app).value as? String, "from the palette",
                       "Typing right after the bar opens must land in its field")
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.bar(in: app).exists }, timeout: 5), "Return must commit and close the palette-hosted bar")
        XCTAssertTrue(waitFor({ self.hasPendingReminder("Alpha", in: app) }, timeout: 5))
        XCTAssertTrue(reminderState("Alpha", in: app)?.contains("from the palette") == true)
    }

    /// With a program that Batty knows running, the field opens with
    /// "Check on <program>" selected, so typing replaces it.
    @MainActor
    func testSuggestionIsSelectedSoTypingReplacesIt() {
        let app = launch(script: [["intent": "createSession", "name": "Alpha"]])
        defer { app.terminate() }

        app.typeText("printf '\\033]2;claude\\a'; sleep 600\n")
        var lastValue: String?
        let suggested = waitFor({
            self.openBarWithShortcut(in: app)
            lastValue = self.barText(in: app).value as? String
            if lastValue == "Check on Claude Code" { return true }
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            _ = self.waitFor({ !self.bar(in: app).exists }, timeout: 5)
            return false
        }, timeout: 15)
        guard suggested else {
            XCTFail("The bar must suggest \"Check on Claude Code\", its field last held: \(String(describing: lastValue))")
            return
        }
        setReminder("replaced", in: app)
        XCTAssertTrue(waitFor({ self.hasPendingReminder("Alpha", in: app) }, timeout: 5))
        let state = reminderState("Alpha", in: app)
        XCTAssertTrue(state?.hasSuffix("\u{2014} replaced") == true, "Typing must replace the suggestion, got: \(String(describing: state))")
    }

    /// Opens the Rename Session sheet on `title`'s row and waits for its
    /// field to hold keyboard focus.
    @MainActor
    private func openRenameSheet(onRowNamed title: String, in app: XCUIApplication) -> XCUIElement {
        chooseFromContextMenu("Rename", onRowNamed: title, in: app)
        let field = element("rename-session.field", in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the Rename Session sheet must open")
        XCTAssertTrue(waitFor({ self.hasKeyboardFocus(field) }, timeout: 5), "the rename field must hold keyboard focus")
        return field
    }

    @MainActor
    private func hasKeyboardFocus(_ element: XCUIElement) -> Bool {
        element.exists && (element.value(forKey: "hasKeyboardFocus") as? Bool) == true
    }

    @MainActor
    func testTheBarStaysClosedWhileAnotherSheetIsUp() throws {
        let shared = sharedLaunch(script: [["intent": "createSession", "name": "Alpha"]])
        defer { shared.end() }
        shared.step("ShiftCommandRWhileAnotherSheetIsUpDoesNotOpenTheBar", shiftCommandRWhileAnotherSheetIsUpDoesNotOpenTheBar)
        shared.step("SessionMenuRemindMeWhileAnotherSheetIsUpDoesNothing", sessionMenuRemindMeWhileAnotherSheetIsUpDoesNothing)
    }

    /// ⇧⌘R over another sheet does nothing, now or after that sheet closes.
    @MainActor
    private func shiftCommandRWhileAnotherSheetIsUpDoesNotOpenTheBar(_ app: XCUIApplication) throws {
        let field = openRenameSheet(onRowNamed: "Alpha", in: app)

        app.typeKey("r", modifierFlags: [.command, .shift])
        XCTAssertFalse(bar(in: app).waitForExistence(timeout: 2), "⇧⌘R must not open the bar over another sheet")
        XCTAssertTrue(hasKeyboardFocus(field), "the rename field must keep keyboard focus")

        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !field.exists }, timeout: 5), "Escape must close the rename sheet")
        XCTAssertFalse(bar(in: app).waitForExistence(timeout: 2), "the bar must not appear once the sheet closes")

        openBarWithShortcut(in: app)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.bar(in: app).exists }, timeout: 5), "Escape must close the bar")
    }

    /// Session ▸ Remind Me… chosen over another sheet does nothing.
    @MainActor
    private func sessionMenuRemindMeWhileAnotherSheetIsUpDoesNothing(_ app: XCUIApplication) throws {
        let field = openRenameSheet(onRowNamed: "Alpha", in: app)
        let menuBar = app.menuBars.firstMatch

        menuBar.menuBarItems["Session"].click()
        let item = menuBar.menuItems["Remind Me\u{2026}"]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "the Session menu must offer Remind Me…")
        item.click()
        XCTAssertFalse(bar(in: app).waitForExistence(timeout: 2), "Remind Me… must not open the bar over another sheet")
        XCTAssertTrue(waitFor({ self.hasKeyboardFocus(field) }, timeout: 5), "the rename field must keep keyboard focus")
    }
}
