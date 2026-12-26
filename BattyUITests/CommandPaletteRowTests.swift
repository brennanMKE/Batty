// CommandPaletteRowTests.swift

import XCTest

/// Command Palette rows that act on the palette's own Window: each is chosen
/// by typing its title and pressing Return.
///
/// Runs only through `tools/run-ui-tests-vm.sh`, never on a host Mac.
nonisolated final class CommandPaletteRowTests: XCTestCase {
    private static let railRange: ClosedRange<CGFloat> = 40...100

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    @MainActor
    private func launch() -> XCUIApplication {
        let app = BattyUITestHarness.launchBatty()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        return app
    }

    /// With a committed Theme, which one step looks for.
    @MainActor
    private func launchWithTheme() -> XCUIApplication {
        let app = BattyUITestHarness.launchBatty(script: [["intent": "applyTheme", "name": "Dracula"]])
        XCTAssertNil(BattyUITestHarness.waitForDriverErrors(), "Driver script failed")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        return app
    }

    @MainActor
    private func closeWithEscape(_ identifiers: String..., in app: XCUIApplication) {
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor({ identifiers.allSatisfy { !self.element($0, in: app).exists } }, timeout: 5), "Escape must close \(identifiers[0])")
    }

    @MainActor
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        BattyUITestHarness.element(identifier, in: app)
    }

    @MainActor
    private func run(_ title: String, in app: XCUIApplication) {
        BattyUITestHarness.runPaletteRow(title, in: app)
    }

    /// It opens, and is still there after the Window took the keyboard back.
    @MainActor
    private func assertOpensAndStays(_ title: String, in app: XCUIApplication, _ isOpen: @escaping @MainActor () -> Bool) {
        XCTAssertFalse(isOpen(), "\(title): it is open already")
        run(title, in: app)
        XCTAssertTrue(waitFor({ isOpen() }, timeout: 5), "\(title) opened nothing")
        XCTAssertFalse(waitFor({ !isOpen() }, timeout: 2), "\(title) opened, then closed again")
    }

    /// The Bell Feed comes last and stays open.
    @MainActor
    func testRowsActInThePalettesWindow() throws {
        let shared = SharedLaunch(self) { self.launchWithTheme() }
        defer { shared.end() }
        shared.step("ToggleSidebarRowHidesTheSidebar", toggleSidebarRowHidesTheSidebar)
        shared.step("SidebarStyleRowSwitchesTheStyle", sidebarStyleRowSwitchesTheStyle)
        shared.step("OpenQuicklyRowOpensIt", openQuicklyRowOpensIt)
        shared.step("LayoutPickerRowOpensIt", layoutPickerRowOpensIt)
        shared.step("ThemeSelectorRowOpensIt", themeSelectorRowOpensIt)
        shared.step("RemindersRowOpensThePopover", remindersRowOpensThePopover)
        shared.step("BellFeedRowOpensTheBellFeed", bellFeedRowOpensTheBellFeed)
    }

    @MainActor
    private func toggleSidebarRowHidesTheSidebar(_ app: XCUIApplication) throws {
        let width = try XCTUnwrap(BattyUITestHarness.sidebarWidth(in: app))
        run("Toggle Sidebar", in: app)
        XCTAssertTrue(waitFor({ BattyUITestHarness.isSidebarCollapsed(in: app, expandedWidth: width) }, timeout: 5))
        run("Toggle Sidebar", in: app)
        XCTAssertTrue(waitFor({ BattyUITestHarness.isSidebarExpanded(in: app, expandedWidth: width) }, timeout: 5))
    }

    @MainActor
    private func sidebarStyleRowSwitchesTheStyle(_ app: XCUIApplication) throws {
        XCTAssertTrue(waitFor({ (BattyUITestHarness.sidebarWidth(in: app) ?? 0) > Self.railRange.upperBound }, timeout: 5), "the Sidebar shows no names yet")
        run("Show Symbols Only", in: app)
        XCTAssertTrue(waitFor({ BattyUITestHarness.sidebarWidth(in: app).map(Self.railRange.contains) == true }, timeout: 5))
        run("Show Session Names", in: app)
        XCTAssertTrue(waitFor({ (BattyUITestHarness.sidebarWidth(in: app) ?? 0) > Self.railRange.upperBound }, timeout: 5))
    }

    @MainActor
    private func bellFeedRowOpensTheBellFeed(_ app: XCUIApplication) throws {
        assertOpensAndStays("Toggle Bell Feed", in: app) {
            self.element("bell-feed.list", in: app).exists || app.staticTexts["No bell events"].exists
        }
    }

    @MainActor
    private func openQuicklyRowOpensIt(_ app: XCUIApplication) throws {
        assertOpensAndStays("Open Quickly", in: app) { self.element("open-quickly.root", in: app).exists }
        closeWithEscape("open-quickly.root", in: app)
    }

    @MainActor
    private func layoutPickerRowOpensIt(_ app: XCUIApplication) throws {
        assertOpensAndStays("Open Layout Picker", in: app) { self.element("layout-picker.root", in: app).exists }
        closeWithEscape("layout-picker.root", in: app)
    }

    /// Then its keys: Escape after two previews leaves the committed Theme
    /// marked, and the shortcut opens it again.
    @MainActor
    private func themeSelectorRowOpensIt(_ app: XCUIApplication) throws {
        let root = element("theme-selector.root", in: app)
        assertOpensAndStays("Open Theme Selector", in: app) { root.exists }
        let marked = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'theme-card.' AND value == 'active'"))
        func onlyDraculaIsMarked() -> Bool {
            marked.count == 1 && marked.firstMatch.identifier == "theme-card.Dracula.preview"
        }
        XCTAssertTrue(waitFor({ onlyDraculaIsMarked() }, timeout: 5), "the committed Theme must be marked on open")

        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor({ !root.exists }, timeout: 5), "Escape must close the Theme Selector")
        app.typeKey("t", modifierFlags: [.command, .shift])
        XCTAssertTrue(root.waitForExistence(timeout: 5), "Command-Shift-T must open the Theme Selector")
        XCTAssertTrue(waitFor({ onlyDraculaIsMarked() }, timeout: 5), "a cancelled preview must not move the mark")
        closeWithEscape("theme-selector.root", in: app)
    }

    @MainActor
    private func remindersRowOpensThePopover(_ app: XCUIApplication) throws {
        assertOpensAndStays("Show Reminders", in: app) {
            self.element("reminders.empty", in: app).exists || self.element("reminders.list", in: app).exists
        }
        closeWithEscape("reminders.empty", "reminders.list", in: app)
    }

    @MainActor
    func testRowActsOnlyInItsOwnWindow() throws {
        let app = launch()
        defer { app.terminate() }
        let original = app.windows.firstMatch.identifier
        XCTAssertFalse(original.isEmpty, "the first window needs a stable identifier")
        app.typeKey("n", modifierFlags: [.command, .shift])
        XCTAssertTrue(waitFor({
            let front = app.windows.element(boundBy: 0).identifier
            return app.windows.count >= 2 && !front.isEmpty && front != original
        }, timeout: 10), "the new window must become frontmost before keys are sent")
        let added = app.windows.element(boundBy: 0).identifier
        let first = BattyUITestHarness.window(withIdentifier: original, in: app)
        let second = BattyUITestHarness.window(withIdentifier: added, in: app)
        let firstWidth = try XCTUnwrap(BattyUITestHarness.sidebarWidth(in: first))
        let secondWidth = try XCTUnwrap(BattyUITestHarness.sidebarWidth(in: second))

        run("Toggle Sidebar", in: app)
        XCTAssertTrue(waitFor({ BattyUITestHarness.isSidebarCollapsed(in: second, expandedWidth: secondWidth) }, timeout: 5))
        XCTAssertTrue(BattyUITestHarness.isSidebarExpanded(in: first, expandedWidth: firstWidth), "the other Window's Sidebar stays")
    }
}
