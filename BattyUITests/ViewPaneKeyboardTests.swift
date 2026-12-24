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
        terminal(in: shell.app).click()
        shell.expectOnlyTheSecondCommandRan("typing in the Logs filter")
    }
}
