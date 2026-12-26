// RemindersPopoverTests.swift

import XCTest

/// The Reminders toolbar button and popover (#0640). The app is launched
/// with `BATTY_UI_TEST_REMINDER_CLOCK=manual`, so time passes only through
/// the test-only Command Palette entries.
///
/// Runs only through `tools/run-ui-tests-vm.sh`, never on a host Mac.
nonisolated final class RemindersPopoverTests: XCTestCase {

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

    @MainActor
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor
    private func bar(in app: XCUIApplication) -> XCUIElement { element("reminder-bar", in: app) }

    @MainActor
    private func barText(in app: XCUIApplication) -> XCUIElement { element("reminder-bar.text", in: app) }

    @MainActor
    private func barRow(_ suffix: String, in app: XCUIApplication) -> XCUIElement {
        element("reminder-bar.row.\(suffix)", in: app)
    }

    @MainActor
    private func rowContextMenu(in app: XCUIApplication) -> XCUIElementQuery {
        app.menus.containing(NSPredicate(format: "title == 'Reset Name'"))
    }

    @MainActor
    private func chooseFromContextMenu(_ item: String, onRowNamed title: String, in app: XCUIApplication) {
        let row = BattyUITestHarness.sessionRow(named: title, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "session-row.\(title) must exist")
        row.rightClick()
        let entry = rowContextMenu(in: app).menuItems[item].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5), "The row's context menu must offer \(item)")
        entry.click()
    }

    /// Sets a Reminder on `title` from its row: `digit` 1 is 5 minutes, 4 is 1 hour.
    @MainActor
    private func setReminder(on title: String, text: String, digit: String, in app: XCUIApplication) {
        chooseFromContextMenu("Remind Me\u{2026}", onRowNamed: title, in: app)
        XCTAssertTrue(bar(in: app).waitForExistence(timeout: 5), "Remind Me… must open the Quick Reminder bar")
        app.typeText(text)
        app.typeKey(digit, modifierFlags: .command)
        XCTAssertTrue(waitFor({ !self.bar(in: app).exists }, timeout: 5), "⌘\(digit) must commit and close the bar")
        XCTAssertTrue(waitFor({ self.reminderState(title, in: app)?.hasPrefix("reminder pending") == true }, timeout: 5),
                      "\(title) must have a pending Reminder")
    }

    @MainActor
    private func reminderState(_ title: String, in app: XCUIApplication) -> String? {
        let value = BattyUITestHarness.sessionRow(named: title, in: app).value as? String
        guard let range = value?.range(of: "reminder ") else { return nil }
        return String(value![range.lowerBound...])
    }

    @MainActor
    private func selectRow(_ title: String, in app: XCUIApplication) {
        BattyUITestHarness.sessionRow(named: title, in: app).click()
        XCTAssertTrue(waitFor({ (BattyUITestHarness.sessionRow(named: title, in: app).value as? String)?.hasPrefix("selected") == true }, timeout: 5),
                      "\(title) must be selected")
    }

    @MainActor
    private func isSelected(_ title: String, in app: XCUIApplication) -> Bool {
        (BattyUITestHarness.sessionRow(named: title, in: app).value as? String)?.hasPrefix("selected") == true
    }

    @MainActor
    private func advanceClock(_ phrase: String, in app: XCUIApplication) {
        app.typeKey("p", modifierFlags: [.command, .shift])
        let palette = element("command-palette.root", in: app)
        XCTAssertTrue(palette.waitForExistence(timeout: 5))
        palette.typeText("UI Test: Advance Reminder Clock by \(phrase)")
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !palette.exists }, timeout: 5), "The palette must close after running the entry")
    }

    @MainActor
    private func hasKeyboardFocus(_ element: XCUIElement) -> Bool {
        element.exists && (element.value(forKey: "hasKeyboardFocus") as? Bool) == true
    }

    @MainActor
    private func openRenameSheet(onRowNamed title: String, in app: XCUIApplication) -> XCUIElement {
        chooseFromContextMenu("Rename", onRowNamed: title, in: app)
        let field = element("rename-session.field", in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the Rename Session sheet must open")
        XCTAssertTrue(waitFor({ self.hasKeyboardFocus(field) }, timeout: 5), "the rename field must hold keyboard focus")
        return field
    }

    @MainActor
    private func remindersButton(in app: XCUIApplication) -> XCUIElement {
        element("toolbar.reminders", in: app)
    }

    @MainActor
    private func remindersValue(in app: XCUIApplication) -> String? {
        remindersButton(in: app).value as? String
    }

    @MainActor
    private func popoverIsOpen(in app: XCUIApplication) -> Bool {
        element("reminders.list", in: app).exists || element("reminders.empty", in: app).exists
    }

    @MainActor
    private func openReminders(in app: XCUIApplication) {
        let button = remindersButton(in: app)
        XCTAssertTrue(button.waitForExistence(timeout: 5), "toolbar.reminders must exist")
        button.click()
        XCTAssertTrue(waitFor({ self.popoverIsOpen(in: app) }, timeout: 5), "The Reminders popover must open")
    }

    @MainActor
    private func closeReminders(in app: XCUIApplication) {
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.popoverIsOpen(in: app) }, timeout: 5), "Escape must close the Reminders popover")
    }

    /// Escape closes the bar and sets nothing.
    @MainActor
    private func closeBar(in app: XCUIApplication) {
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.bar(in: app).exists }, timeout: 5), "Escape must close the bar")
    }

    @MainActor
    private func dueValue(_ title: String, in app: XCUIApplication) -> String? {
        element("reminders-due.\(title)", in: app).value as? String
    }

    // MARK: - Tests

    /// Between two steps the popover, the bar and any sheet are closed, and
    /// there is no Reminder.
    @MainActor
    func testOpeningThePopoverAndTheBar() throws {
        let shared = SharedLaunch(self, isReady: { app in
            app.sheets.count == 0 && !self.popoverIsOpen(in: app) && !self.bar(in: app).exists && self.remindersValue(in: app) == "none"
        }) { self.launch(script: [["intent": "createSession", "name": "Alpha"]]) }
        defer { shared.end() }
        shared.step("RemindersButtonOpensThePopoverWithUpcoming", remindersButtonOpensThePopoverWithUpcoming)
        shared.step("OptionCommandRTogglesTheRemindersPopover", optionCommandRTogglesTheRemindersPopover)
        shared.step("OptionCommandRWhileAnotherSheetIsUpDoesNotOpenThePopover", optionCommandRWhileAnotherSheetIsUpDoesNotOpenThePopover)
        shared.step("NewReminderFromTheHeaderOpensTheBar", newReminderFromTheHeaderOpensTheBar)
        shared.step("EmptyStateOffersNewReminder", emptyStateOffersNewReminder)
    }

    @MainActor
    private func remindersButtonOpensThePopoverWithUpcoming(_ app: XCUIApplication) throws {
        XCTAssertEqual(remindersValue(in: app), "none")

        setReminder(on: "Alpha", text: "check CI", digit: "1", in: app)
        XCTAssertTrue(waitFor({ self.remindersValue(in: app) == "1 upcoming" }, timeout: 5),
                      "button value: \(String(describing: remindersValue(in: app)))")

        openReminders(in: app)
        let row = element("reminders-upcoming.Alpha", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Alpha must be listed under Upcoming")
        XCTAssertTrue((row.value as? String)?.hasPrefix("reminder pending: Reminder at") == true,
                      "row value: \(String(describing: row.value))")
        let dueRows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'reminders-due.'"))
        XCTAssertEqual(dueRows.count, 0, "Nothing has fired yet")

        row.hover()
        let edit = element("reminders-upcoming.edit.Alpha", in: app)
        XCTAssertTrue(edit.waitForExistence(timeout: 5), "An Upcoming row must show Edit")
        edit.click()
        XCTAssertTrue(waitFor({ !self.popoverIsOpen(in: app) }, timeout: 5), "Edit must close the popover")
        XCTAssertTrue(bar(in: app).waitForExistence(timeout: 5), "Edit must open the Quick Reminder bar")
        XCTAssertEqual(barText(in: app).value as? String, "check CI", "Edit mode must prefill the text")
        XCTAssertTrue(waitFor({ self.hasKeyboardFocus(self.barText(in: app)) }, timeout: 5), "The bar's field must take focus")
        XCTAssertTrue(barRow("keep", in: app).exists, "Edit mode must offer Keep")
        barRow("remove", in: app).click()
        XCTAssertTrue(waitFor({ !self.bar(in: app).exists }, timeout: 5), "Remove Reminder must close the bar")
        XCTAssertTrue(waitFor({ self.reminderState("Alpha", in: app) == nil }, timeout: 5), "Remove Reminder must cancel it")
    }

    @MainActor
    private func optionCommandRTogglesTheRemindersPopover(_ app: XCUIApplication) throws {
        app.typeKey("r", modifierFlags: [.command, .option])
        XCTAssertTrue(waitFor({ self.popoverIsOpen(in: app) }, timeout: 5), "⌥⌘R must open the popover")
        app.typeKey("r", modifierFlags: [.command, .option])
        XCTAssertTrue(waitFor({ !self.popoverIsOpen(in: app) }, timeout: 5), "⌥⌘R must close the open popover")
        app.typeKey("r", modifierFlags: [.command, .option])
        XCTAssertTrue(waitFor({ self.popoverIsOpen(in: app) }, timeout: 5), "⌥⌘R must reopen the popover")
        closeReminders(in: app)
    }

    @MainActor
    private func optionCommandRWhileAnotherSheetIsUpDoesNotOpenThePopover(_ app: XCUIApplication) throws {
        let field = openRenameSheet(onRowNamed: "Alpha", in: app)

        app.typeKey("r", modifierFlags: [.command, .option])
        XCTAssertFalse(waitFor({ self.popoverIsOpen(in: app) }, timeout: 2), "⌥⌘R must not open the popover over a sheet")
        XCTAssertTrue(hasKeyboardFocus(field), "the rename field must keep keyboard focus")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !field.exists }, timeout: 5), "Escape must close the rename sheet")
    }

    @MainActor
    private func newReminderFromTheHeaderOpensTheBar(_ app: XCUIApplication) throws {
        selectRow("Alpha", in: app)

        openReminders(in: app)
        element("reminders.new", in: app).click()
        XCTAssertTrue(waitFor({ !self.popoverIsOpen(in: app) }, timeout: 5), "New Reminder… must close the popover")
        XCTAssertTrue(bar(in: app).waitForExistence(timeout: 5), "New Reminder… must open the Quick Reminder bar")
        XCTAssertTrue(waitFor({ self.hasKeyboardFocus(self.barText(in: app)) }, timeout: 5), "The bar's field must take focus")
        closeBar(in: app)
    }

    @MainActor
    private func emptyStateOffersNewReminder(_ app: XCUIApplication) throws {
        openReminders(in: app)
        XCTAssertTrue(element("reminders.empty", in: app).exists, "No Reminders must show the empty state")
        let new = element("reminders.empty.new", in: app)
        XCTAssertTrue(new.waitForExistence(timeout: 5), "The empty state must offer New Reminder")
        new.click()
        XCTAssertTrue(bar(in: app).waitForExistence(timeout: 5), "The empty state's button must open the bar")
        XCTAssertTrue(waitFor({ self.hasKeyboardFocus(self.barText(in: app)) }, timeout: 5), "The bar's field must take focus")
        closeBar(in: app)
    }

    /// The popover opens with focus on New Reminder…, not the List; the keys must still act.
    /// At the end a click on a Due row opens its Session.
    @MainActor
    func testKeysRemindAgainEditAndCancelFromTheList() throws {
        let app = launch(script: [
            ["intent": "createSession", "name": "Alpha"],
            ["intent": "createSession", "name": "Beta"],
            ["intent": "createSession", "name": "Gamma"],
        ])
        defer { app.terminate() }
        setReminder(on: "Alpha", text: "fire", digit: "1", in: app)
        setReminder(on: "Beta", text: "later", digit: "4", in: app)
        selectRow("Gamma", in: app)
        advanceClock("five minutes", in: app)

        openReminders(in: app)
        XCTAssertTrue(element("reminders-due.Alpha", in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(dueValue("Alpha", in: app), "reminder due, unread", "Opening the popover must mark nothing read")
        app.typeKey("r", modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.element("reminders-due.Alpha", in: app).exists }, timeout: 5),
                      "R must remind again on the selected Due row")
        XCTAssertTrue(element("reminders-upcoming.Alpha", in: app).waitForExistence(timeout: 5))

        // Upcoming is now Alpha (15 min) then Beta (1 hour); the selection
        // moved to the row that took the Due row's place.
        app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
        app.typeKey("e", modifierFlags: [])
        XCTAssertTrue(bar(in: app).waitForExistence(timeout: 5), "E must open the bar on the selected Upcoming row")
        XCTAssertEqual(barText(in: app).value as? String, "later", "E must edit Beta's Reminder")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.bar(in: app).exists }, timeout: 5))

        openReminders(in: app)
        app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.element("reminders-upcoming.Beta", in: app).exists }, timeout: 5),
                      "Delete must cancel the selected Upcoming row")
        XCTAssertTrue(element("reminders-upcoming.Alpha", in: app).exists)

        closeReminders(in: app)
        advanceClock("fifteen minutes", in: app)
        XCTAssertTrue(waitFor({ self.remindersValue(in: app) == "1 unread due" }, timeout: 5),
                      "button value: \(String(describing: remindersValue(in: app)))")
        XCTAssertTrue(waitFor({ self.reminderState("Alpha", in: app) == "reminder due" }, timeout: 5), "Alpha's Sidebar row must say due")
        openReminders(in: app)
        let due = element("reminders-due.Alpha", in: app)
        XCTAssertTrue(due.waitForExistence(timeout: 5), "Alpha must be listed under Due")
        closeReminders(in: app)
        XCTAssertEqual(remindersValue(in: app), "1 unread due", "Closing the popover must mark nothing read")
        openReminders(in: app)
        element("reminders.mark-all-read", in: app).click()
        XCTAssertTrue(waitFor({ self.dueValue("Alpha", in: app) == "reminder due, read" }, timeout: 5),
                      "due row value: \(String(describing: dueValue("Alpha", in: app)))")
        due.click()
        XCTAssertTrue(waitFor({ !self.popoverIsOpen(in: app) }, timeout: 5), "Open Session must close the popover")
        XCTAssertTrue(waitFor({ self.isSelected("Alpha", in: app) }, timeout: 5), "Open Session must select Alpha")
        XCTAssertTrue(waitFor({ self.remindersValue(in: app) == "none" }, timeout: 5), "The visit must remove the fired Reminder")
        XCTAssertTrue(waitFor({ self.reminderState("Alpha", in: app) == nil }, timeout: 5), "The visit must clear the Sidebar row")

        // Return right after the shortcut is the popover's. Had it run the
        // command, the rest of the line would be a command of its own.
        let paths = ["reminders-return-1", "reminders-return-2"].map { BattyUITestHarness.sentinelPath(named: $0) }
        app.typeText("touch '\(paths[0])'")
        app.typeKey("r", modifierFlags: [.command, .option])
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.popoverIsOpen(in: app) }, timeout: 5), "⌥⌘R must open the popover")
        closeReminders(in: app)
        app.typeText(" '\(paths[1])'")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: paths[1], timeout: 10), "Return right after ⌥⌘R ran the command, or the line was lost")
    }
}
