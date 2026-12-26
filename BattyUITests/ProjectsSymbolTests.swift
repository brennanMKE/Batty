// ProjectsSymbolTests.swift

import XCTest

/// The Sidebar row icon and the Project symbol picker (#0482). A row's icon is read
/// from the row's accessibility value, see `ProjectsUITestCase.rowIcon`.
nonisolated final class ProjectsSymbolTests: ProjectsUITestCase {
    private func seed(symbol: String?) throws -> [[String: Any]] {
        [ProjectFixture.project(
            name: "Board",
            root: try makeDirectory("board-root"),
            layout: ProjectFixture.terminal(),
            preset: "singlePane",
            symbol: symbol
        )]
    }

    @MainActor
    private func pickerDiagnostics(_ app: XCUIApplication) -> String {
        let ids = BattyScreen.identifiers(withPrefix: "project-editor.symbol", in: app).sorted()
        return "ids=\(ids) sheets=\(app.sheets.count) tree=\(app.sheets.firstMatch.debugDescription)"
    }

    @MainActor
    func testEscapeClosesThePickerWithoutChangingTheSymbol() throws {
        let (app, _) = try launchApp(projects: try seed(symbol: "terminal"))
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        click("project-editor.list.row.Board", in: app)
        let button = element("project-editor.symbol", in: app)
        dismissBanners(in: app)
        button.click()
        XCTAssertTrue(element("project-editor.symbol.chip", in: app).waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])

        XCTAssertTrue(waitFor({ !self.element("project-editor.symbol.chip", in: app).exists }, timeout: 5), "Escape did not close the picker")
        XCTAssertEqual(button.value as? String, "Terminal")
    }

    @MainActor
    func testReturnOnTheFocusedSymbolButtonOpensThePicker() throws {
        let (app, _) = try launchApp(projects: try seed(symbol: "terminal"))
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        click("project-editor.list.row.Board", in: app)
        let button = element("project-editor.symbol", in: app)
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        dismissBanners(in: app)
        button.click()
        XCTAssertTrue(element("project-editor.symbol.chip", in: app).waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.element("project-editor.symbol.chip", in: app).exists }, timeout: 5))

        // Escape returns focus to the button, so Return reopens the picker.
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(element("project-editor.symbol.chip", in: app).waitForExistence(timeout: 5), "Return on the focused Symbol button did not open the picker")

        // Terminal is cell 1 of the Suggested symbols in a 9-wide grid; Chip is cell 18, two rows down in column 0.
        app.typeKey(XCUIKeyboardKey.leftArrow.rawValue, modifierFlags: [])
        for _ in 0..<2 { app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: []) }
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.element("project-editor.symbol.chip", in: app).exists }, timeout: 5), "Return did not choose a symbol")
        XCTAssertTrue(waitFor({ (button.value as? String) == "Chip" }, timeout: 5), "the arrow keys chose \(String(describing: button.value))")
    }

    /// The open Session's row follows the save, and a plain Session's row doesn't.
    @MainActor
    func testTypingAFullSymbolNameAndPressingReturnChoosesItAndSavesTheName() throws {
        let (app, initial) = try launchApp(projects: try seed(symbol: "terminal"))
        defer { app.terminate() }
        let original = try XCTUnwrap(initial?.selectedSession)
        openThroughPicker("Board", in: app)
        waitForRowIcon("Board", "terminal.fill", in: app)

        openEditorFromFileMenu(in: app)
        click("project-editor.list.row.Board", in: app)
        let button = element("project-editor.symbol", in: app)
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        dismissBanners(in: app)
        button.click()
        XCTAssertTrue(element("project-editor.symbol.chip", in: app).waitForExistence(timeout: 5), "the Symbol picker did not open \(pickerDiagnostics(app))")

        app.typeText("flame.circle.fill\n")
        XCTAssertTrue(waitFor({ !self.element("project-editor.symbol.chip", in: app).exists }, timeout: 5), "Return did not close the picker")
        XCTAssertTrue(waitFor({ (button.value as? String) == "flame.circle.fill" }, timeout: 5), "the Symbol button reads \(String(describing: button.value))")

        click("project-editor.save", in: app)
        let stored = try XCTUnwrap(ProjectFixture.read(storeFile)?.first)
        XCTAssertEqual(stored["symbolName"] as? String, "flame.circle.fill")
        waitForRowIcon("Board", "flame.circle.fill", in: app)
        waitForRowIcon(original.name, "circle.fill", in: app)
        XCTAssertEqual(stored["symbol"] as? String, "folder")
    }
}
