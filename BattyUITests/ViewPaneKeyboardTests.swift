// ViewPaneKeyboardTests.swift

import AppKit
import XCTest

/// With a view Pane focused, typing and ⌘V don't reach the terminal the user
/// left (#1144). The shell gets two functions first, `a` and `b`, that each
/// leave a file. What must not arrive is `a`; `b` is typed after it, so once
/// `b`'s file is there, `a` has had its turn.
nonisolated final class ViewPaneKeyboardTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    @MainActor
    private struct Shell {
        let app: XCUIApplication
        let strayFile = BattyUITestHarness.sentinelPath(named: "view-pane-a")
        let expectedFile = BattyUITestHarness.sentinelPath(named: "view-pane-b")

        /// One key at a time: `typeText` needs an element with the keyboard focus.
        func press(_ keys: String) {
            for key in keys { app.typeKey(String(key), modifierFlags: []) }
        }

        func pressReturn() {
            app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        }

        func expectOnlyTheSecondCommandRan(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
            press("b")
            pressReturn()
            XCTAssertTrue(BattyUITestHarness.waitForFile(at: expectedFile, timeout: 15), "the terminal didn't get the keyboard back", file: file, line: line)
            XCTAssertFalse(FileManager.default.fileExists(atPath: strayFile), "\(what) reached the terminal", file: file, line: line)
        }
    }

    @MainActor
    private func launch() -> Shell {
        let app = BattyUITestHarness.launchBatty()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window")
        let shell = Shell(app: app)
        let ready = BattyUITestHarness.sentinelPath(named: "view-pane-ready")
        terminal(in: app).click()
        app.typeText("a() { touch '\(shell.strayFile)'; }; b() { touch '\(shell.expectedFile)'; }; touch '\(ready)'\r")
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: ready, timeout: 20), "the shell never answered")
        return shell
    }

    @MainActor
    private func terminal(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'pane-terminal.'")).firstMatch
    }

    @MainActor
    private func openView(_ title: String, shows identifiers: [String], in app: XCUIApplication) {
        let paneMenu = app.menuBars.firstMatch.menuBarItems["Pane"]
        paneMenu.click()
        let item = paneMenu.menus.firstMatch.children(matching: .menuItem)[title]
        XCTAssertTrue(item.waitForExistence(timeout: 3), "Pane menu has no \(title) item")
        item.click()
        let view = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", identifiers)).firstMatch
        XCTAssertTrue(view.waitForExistence(timeout: 20), "\(title) did not open")
    }

    @MainActor
    private func openGitStatus(in app: XCUIApplication) {
        openView("Git Status", shows: ["git-status.snapshot", "git-status.not-a-repo"], in: app)
    }

    @MainActor
    private func closeViewPane(in app: XCUIApplication) {
        let close = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'pane-close-button.'")).firstMatch
        XCTAssertTrue(close.exists)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(BattyUITestHarness.waitFor({ !close.exists }, timeout: 5), "⌘W did not close the view Pane")
    }

    @MainActor
    func testTypingWithAViewPaneFocusedDoesNotReachTheTerminal() throws {
        let shell = launch()
        defer { shell.app.terminate() }
        openGitStatus(in: shell.app)
        shell.press("a")
        shell.pressReturn()
        closeViewPane(in: shell.app)
        shell.expectOnlyTheSecondCommandRan("typing in a focused Git Status Pane")
    }

    /// The Tab key moves the keyboard to the window's next key view.
    @MainActor
    func testTheTabKeyDoesNotLeadBackToTheTerminal() throws {
        let shell = launch()
        defer { shell.app.terminate() }
        openGitStatus(in: shell.app)
        for _ in 0..<3 {
            shell.app.typeKey(XCUIKeyboardKey.tab.rawValue, modifierFlags: [])
            shell.press("a")
            shell.pressReturn()
        }
        closeViewPane(in: shell.app)
        shell.expectOnlyTheSecondCommandRan("typing after the Tab key")
    }

    @MainActor
    func testPasteWithAViewPaneFocusedDoesNotReachTheTerminal() throws {
        let shell = launch()
        defer { shell.app.terminate() }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("a", forType: .string)
        openGitStatus(in: shell.app)
        shell.app.typeKey("v", modifierFlags: .command)
        closeViewPane(in: shell.app)
        // Runs a pasted `a`.
        shell.pressReturn()
        shell.expectOnlyTheSecondCommandRan("⌘V in a focused Git Status Pane")
    }

    @MainActor
    func testClickingTheTerminalBringsTheKeyboardBack() throws {
        let shell = launch()
        defer { shell.app.terminate() }
        openGitStatus(in: shell.app)
        shell.press("a")
        shell.pressReturn()
        terminal(in: shell.app).click()
        shell.expectOnlyTheSecondCommandRan("typing before the click")
    }

    /// On an empty part, so that no word is selected and no menu opens.
    @MainActor
    private func rightClick(_ terminal: XCUIElement) {
        terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.8)).rightClick()
    }

    @MainActor
    func testARightClickInAnotherTerminalFocusesItsPane() throws {
        let shell = launch()
        defer { shell.app.terminate() }
        let terminals = shell.app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'pane-terminal.'"))
        shell.app.typeKey("d", modifierFlags: .command)
        XCTAssertTrue(BattyUITestHarness.waitFor({ terminals.count == 2 && terminals.element(boundBy: 1).label == "focused" }, timeout: 10), "⌘D did not focus a second terminal")
        rightClick(terminals.element(boundBy: 0))
        XCTAssertTrue(BattyUITestHarness.waitFor({ terminals.element(boundBy: 0).label == "focused" }, timeout: 5), "the highlight stayed on the other Pane")
        XCTAssertEqual(terminals.element(boundBy: 1).label, "unfocused")
        // Only the first terminal's shell knows `b`.
        shell.expectOnlyTheSecondCommandRan("nothing")
    }

    @MainActor
    func testClickingTheViewPaneAfterARightClickInTheTerminalTakesTheKeyboard() throws {
        let shell = launch()
        defer { shell.app.terminate() }
        openGitStatus(in: shell.app)
        let terminal = terminal(in: shell.app)
        XCTAssertTrue(BattyUITestHarness.waitFor({ terminal.label == "unfocused" }, timeout: 5), "Git Status did not get the focus")
        rightClick(terminal)
        XCTAssertTrue(BattyUITestHarness.waitFor({ terminal.label == "focused" }, timeout: 5), "the highlight stayed on Git Status")
        shell.app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["git-status.snapshot", "git-status.not-a-repo"])).firstMatch.click()
        XCTAssertTrue(BattyUITestHarness.waitFor({ terminal.label == "unfocused" }, timeout: 5), "the click did not focus Git Status")
        shell.press("a")
        shell.pressReturn()
        closeViewPane(in: shell.app)
        shell.expectOnlyTheSecondCommandRan("typing after a click on Git Status")
    }

    @MainActor
    func testTypingInTheLogsFilterStaysThere() throws {
        let shell = launch()
        defer { shell.app.terminate() }
        openView("Logs", shows: ["logs-pane"], in: shell.app)
        let field = shell.app.textFields["logs.predicate"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the Logs Pane has no predicate field")
        field.click()
        shell.press("a")
        XCTAssertTrue(BattyUITestHarness.waitFor({ field.value as? String == "a" }, timeout: 5), "the filter shows \(String(describing: field.value))")
        shell.pressReturn()

        // A predicate that the real `log` can't parse shows its own message. Selectable text
        // has it as its value.
        field.click()
        field.typeText("(\r")
        let status = shell.app.staticTexts["logs.status"]
        XCTAssertTrue(BattyUITestHarness.waitFor({ (status.value as? String)?.contains("Bad predicate") == true }, timeout: 20),
                      "the status shows \(String(describing: status.value)), not log's refusal")
        terminal(in: shell.app).click()
        shell.expectOnlyTheSecondCommandRan("typing in the Logs filter")
    }
}
