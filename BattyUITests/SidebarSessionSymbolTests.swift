// SidebarSessionSymbolTests.swift

import XCTest

nonisolated final class SidebarSessionSymbolTests: ProjectsUITestCase {
    @MainActor
    private func openSymbolSheet(for title: String, in app: XCUIApplication) {
        let row = BattyUITestHarness.sessionRow(named: title, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "no Sidebar row \(title)")
        row.rightClick()
        let item = app.menuItems["menu.sidebar.setSymbol"]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no Set Symbol...: \(app.menuItems.allElementsBoundByIndex.map(\.title))")
        item.click()
        XCTAssertTrue(element("session-symbol.filter", in: app).waitForExistence(timeout: 10), "the symbol sheet did not open")
    }

    @MainActor
    private func chooseLeaf(for title: String, in app: XCUIApplication) {
        openSymbolSheet(for: title, in: app)
        let filter = element("session-symbol.filter", in: app)
        filter.click()
        filter.typeText("leaf.fill")
        click("session-symbol.name.leaf.fill", in: app)
    }

    @MainActor
    func testSetSymbolReplacesDot() throws {
        let (app, initial) = try launchApp()
        defer { app.terminate() }
        let name = try XCTUnwrap(initial?.selectedSession?.name)
        waitForRowIcon(name, "circle.fill", in: app)
        let before = BattyUITestHarness.sessionRow(named: name, in: app).frame.height

        chooseLeaf(for: name, in: app)

        waitForRowIcon(name, "leaf.fill", in: app)
        XCTAssertEqual(BattyUITestHarness.sessionRow(named: name, in: app).frame.height, before, "the row changed height")
    }

    @MainActor
    func testResetSymbolRestoresDot() throws {
        let (app, initial) = try launchApp()
        defer { app.terminate() }
        let name = try XCTUnwrap(initial?.selectedSession?.name)
        chooseLeaf(for: name, in: app)
        waitForRowIcon(name, "leaf.fill", in: app)

        BattyUITestHarness.sessionRow(named: name, in: app).rightClick()
        let reset = app.menuItems["menu.sidebar.resetSymbol"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5), "no Reset Symbol")
        reset.click()
        waitForRowIcon(name, "circle.fill", in: app)
    }

    @MainActor
    func testCancelLeavesTheDot() throws {
        let (app, initial) = try launchApp()
        defer { app.terminate() }
        let name = try XCTUnwrap(initial?.selectedSession?.name)
        openSymbolSheet(for: name, in: app)
        click("session-symbol.cancel", in: app)
        waitForRowIcon(name, "circle.fill", in: app)

        BattyUITestHarness.sessionRow(named: name, in: app).rightClick()
        XCTAssertTrue(app.menuItems["menu.sidebar.setSymbol"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.menuItems["menu.sidebar.resetSymbol"].exists, "Reset Symbol shown with no symbol")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
    }

    @MainActor
    func testProjectRowMenuHasNoSetSymbol() throws {
        let board = ProjectFixture.project(name: "Board", root: try makeDirectory("board-root"), layout: ProjectFixture.terminal(), preset: "singlePane", color: 0)
        let (app, _) = try launchApp(projects: [board])
        defer { app.terminate() }
        openThroughPicker("Board", in: app)
        let row = BattyUITestHarness.sessionRow(named: "Board", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.rightClick()
        XCTAssertTrue(app.menuItems["menu.sidebar.editProject"].waitForExistence(timeout: 5), "no Edit Project...")
        XCTAssertFalse(app.menuItems["menu.sidebar.setSymbol"].exists, "a Project row offers Set Symbol...")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
    }
}
