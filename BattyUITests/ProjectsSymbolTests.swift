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

    /// A Project as 1.6.10 stored it: opens on a server, with no folder on this Mac. The
    /// server's folder is one that is here, so that it opens without a server (#1358).
    @MainActor
    func testAProjectThatHadAServerGetsAnotherSymbol() throws {
        let symbol = "point.3.filled.connected.trianglepath.dotted"
        let folder = try makeDirectory("server-root")
        var project = ProjectFixture.project(
            name: "Board", root: URL(filePath: "/no-local-folder"), layout: ProjectFixture.terminal(), preset: "singlePane", symbol: "terminal")
        project["remote"] = ["serverKeyHash": "aa11", "serverName": "cameron", "rootPath": folder.path]
        project["opensOn"] = "remote"
        let app = try launchApp(projects: [project]).app
        openThroughPicker("Board", in: app)
        waitForRowIcon("Board", "terminal.fill", in: app)

        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Board", in: app)
        let button = element("project-editor.symbol", in: app)
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        dismissBanners(in: app)
        button.click()
        XCTAssertTrue(element("project-editor.symbol.chip", in: app).waitForExistence(timeout: 5), "the Symbol picker did not open \(pickerDiagnostics(app))")
        app.typeText("\(symbol)\n")
        XCTAssertTrue(waitFor({ (button.value as? String) == symbol }, timeout: 5), "the Symbol button reads \(String(describing: button.value))")

        let save = element("project-editor.save", in: app)
        XCTAssertTrue(waitFor({ save.isEnabled }, timeout: 5), "Save is dimmed")
        save.click()
        waitForRowIcon("Board", symbol, in: app)
        let stored = try XCTUnwrap(ProjectFixture.read(storeFile)?.first)
        XCTAssertEqual(stored["symbolName"] as? String, symbol)
        XCTAssertEqual(stored["rootPath"] as? String, folder.path)
        XCTAssertNil(stored["remote"])
    }

    /// The last step saves, the others leave the stored Project alone.
    @MainActor
    func testKeysInTheSymbolPicker() throws {
        let shared = SharedLaunch(self, isReady: { $0.sheets.count == 0 && !self.editorWindow(in: $0).exists }) {
            try self.launchApp(projects: try self.seed(symbol: "terminal")).app
        }
        defer { shared.end() }
        shared.step("EscapeClosesThePickerWithoutChangingTheSymbol", escapeClosesThePickerWithoutChangingTheSymbol)
        shared.step("ReturnOnTheFocusedSymbolButtonOpensThePicker", returnOnTheFocusedSymbolButtonOpensThePicker)
        shared.step("TypingAFullSymbolNameAndPressingReturnChoosesItAndSavesTheName", typingAFullSymbolNameAndPressingReturnChoosesItAndSavesTheName)
    }

    @MainActor
    private func escapeClosesThePickerWithoutChangingTheSymbol(_ app: XCUIApplication) throws {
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
        closeEditorDiscarding(in: app)
    }

    @MainActor
    private func returnOnTheFocusedSymbolButtonOpensThePicker(_ app: XCUIApplication) throws {
        openEditorFromFileMenu(in: app)
        click("project-editor.list.row.Board", in: app)
        let button = element("project-editor.symbol", in: app)
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        XCTAssertTrue(waitFor({ (button.value as? String) == "Terminal" }, timeout: 5), "the Symbol button reads \(String(describing: button.value))")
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
        closeEditorDiscarding(in: app)
    }

    /// The open Session's row follows the save, and a plain Session's row doesn't.
    @MainActor
    private func typingAFullSymbolNameAndPressingReturnChoosesItAndSavesTheName(_ app: XCUIApplication) throws {
        let original = try XCTUnwrap(BattyCLI.topology()?.selectedSession)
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
