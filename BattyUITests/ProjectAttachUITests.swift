// ProjectAttachUITests.swift

import XCTest

/// File › Attach Project, Attach in the Open Project picker, Detach Project (#1133) and End Project (#1022), with the stand-in server, on which a Project
/// runs that isn't saved on this Mac. That the menus have nothing new when nothing runs is in
/// `MenuBarSnapshotTests`.
///
/// Runs only through `tools/run-ui-tests-vm.sh`, never on a host Mac.
nonisolated final class ProjectAttachUITests: ProjectsUITestCase {
    /// As the stand-in names the Project (`UITestGatewayFixture`).
    private static let name = "UITest"
    private static let submenu = "Attach Project"
    private static let detach = "Detach Project"
    private static let end = "End Project on"

    @MainActor
    private func launch(_ answer: String) throws -> XCUIApplication {
        try XCTSkipUnless(ProjectRunOpenUITests.isOnInBeta, "running Projects are off in this build")
        let app = try launchApp(
            projects: [], extraArguments: BattyUITestHarness.remoteTerminalsOptInArguments,
            extraEnvironment: [BattyUITestHarness.fakeGatewayEnvVar: "empty", "BATTY_UI_TEST_PROJECT_RUN": answer, "BATTY_UI_TEST_PROJECT_ID": UUID().uuidString]).app
        XCTAssertTrue(app.menuBars.firstMatch.menuItems["Open Project on Remote"].waitForExistence(timeout: 20), "the server's items aren't in the File menu")
        return app
    }

    /// The menu is filled from the server's terminal list, which Batty reads at launch.
    @MainActor
    private func attachFromTheFileMenu(in app: XCUIApplication, isOpen: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.menuBars.firstMatch.menuItems[Self.submenu].waitForExistence(timeout: 20), "File has no \(Self.submenu)", file: file, line: line)
        let item = openMenu("File", in: app).menuItems[Self.submenu]
        item.click()
        let submenu = item.menus.firstMatch
        let row = menuItem(Self.name, in: submenu)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "no row for the running Project: \(menuTitles(submenu))", file: file, line: line)
        XCTAssertEqual(isChecked(row), isOpen, "the check mark", file: file, line: line)
        row.click()
    }

    /// The sheet closes first, and then it attaches. The rest of the picker is in
    /// `ProjectPickerRunningTests` and `ProjectPickerRunningViewTests`.
    @MainActor
    private func attachFromThePicker(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        element("session-sidebar.open-project-button", in: app).click()
        XCTAssertTrue(element("project-picker.running-row.\(Self.name)", in: app).waitForExistence(timeout: 10), "no row for the running Project", file: file, line: line)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.element("project-picker.root", in: app).exists }, timeout: 5), "the picker stayed up", file: file, line: line)
    }

    @MainActor
    private func sidebarMenu(in app: XCUIApplication) -> XCUIElementQuery {
        let row = BattyUITestHarness.sessionRow(named: Self.name, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "no Session \(Self.name) in the Sidebar")
        row.rightClick()
        let menus = app.menus.containing(NSPredicate(format: "title == 'Reset Name'"))
        XCTAssertTrue(menus.menuItems["Rename"].firstMatch.waitForExistence(timeout: 5), "the Session's menu didn't open")
        return menus
    }

    @MainActor
    private func detachFromTheSidebar(in app: XCUIApplication) {
        let menu = sidebarMenu(in: app)
        XCTAssertTrue(menu.menuItems[Self.detach].firstMatch.exists, "no \(Self.detach) in the Session's menu")
        XCTAssertFalse(menu.menuItems["Close"].firstMatch.exists, "Close is there beside \(Self.detach)")
        menu.menuItems[Self.detach].firstMatch.click()
    }

    /// Return, which may be meant for a terminal, does nothing, and Cancel ends nothing.
    @MainActor
    private func endFromTheSidebar(in app: XCUIApplication) {
        let title = element("end-project.title", in: app)
        func ask() {
            sidebarMenu(in: app).menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", Self.end)).firstMatch.click()
            XCTAssertTrue(title.waitForExistence(timeout: 10), "Batty didn't ask")
        }
        ask()
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(title.exists, "Return answered the question")
        element("end-project.cancel", in: app).click()
        XCTAssertTrue(waitFor({ !title.exists }, timeout: 5), "the question stayed up")
        XCTAssertEqual(waitForSessions(named: Self.name).count, 1)
        ask()
        // It takes no click at first.
        let confirm = element("end-project.confirm", in: app)
        XCTAssertTrue(waitFor({ confirm.isEnabled }, timeout: 5), "End stayed off")
        confirm.click()
    }

    @MainActor
    private func assertDetached(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotNil(BattyCLI.waitForTopology { self.sessions(named: Self.name, in: $0).isEmpty }, "the Session is still there", file: file, line: line)
    }

    @MainActor
    private func assertTabs(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        for name in ["Server", "Tests", "Added"] {
            XCTAssertTrue(BattyUITestHarness.tabChip(named: name, in: app).waitForExistence(timeout: 10), "no Tab called \(name)", file: file, line: line)
        }
    }

    @MainActor
    func testAttachFromTheFileMenu() throws {
        let app = try launch("running")
        defer { app.terminate() }
        attachFromTheFileMenu(in: app)
        let session = try XCTUnwrap(waitForSessions(named: Self.name).first)
        assertTabs(in: app)
        XCTAssertFalse(element("project-startup-trust", in: app).exists, "Batty asked about commands")
        // Again: it is open, and comes to the front.
        let (other, _) = try BattyCLI.newSession(at: try makeDirectory("local"))
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.selectedSessionID == other.id }, "the local Session is not selected")
        attachFromTheFileMenu(in: app, isOpen: true)
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.selectedSessionID == session.id }, "the open Project didn't come to the front")
        XCTAssertEqual(waitForSessions(named: Self.name).map(\.id), [session.id])
        // From the File menu, too.
        let file = openMenu("File", in: app)
        XCTAssertTrue(file.menuItems[Self.detach].exists, "File has no \(Self.detach)")
        file.menuItems[Self.detach].click()
        assertDetached(in: app)
        XCTAssertTrue(waitFor({ !app.menuBars.firstMatch.menuItems[Self.detach].exists }, timeout: 5), "File still has \(Self.detach)")
    }

    @MainActor
    func testDetachFromTheSidebarAndEndAfterAnAttachFromThePicker() throws {
        let app = try launch("running")
        defer { app.terminate() }
        for fromThePicker in [false, true] {
            if fromThePicker { attachFromThePicker(in: app) } else { attachFromTheFileMenu(in: app) }
            XCTAssertEqual(waitForSessions(named: Self.name).count, 1)
            assertTabs(in: app)
            if fromThePicker { endFromTheSidebar(in: app) } else { detachFromTheSidebar(in: app) }
            assertDetached(in: app)
        }
        XCTAssertTrue(waitFor({ !app.menuBars.firstMatch.menuItems[Self.submenu].exists }, timeout: 20), "File still has \(Self.submenu), and nothing runs")
    }

    @MainActor
    func testDetachAsksAboutABusyLocalTab() throws {
        let app = try launch("running")
        defer { app.terminate() }
        attachFromTheFileMenu(in: app)
        XCTAssertEqual(waitForSessions(named: Self.name).count, 1)
        assertTabs(in: app)
        openMenu("Tab", in: app).menuItems["New Local Tab"].click()
        XCTAssertNotNil(BattyCLI.waitForTopology { self.sessions(named: Self.name, in: $0).first.flatMap { $0.pane($0.focusedPaneID) }?.tabIDs.count == 4 }, "no local Tab")
        let runs = scratch.appending(path: "runs").path
        app.typeText("touch '\(runs)'; exec sleep 600\n")
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: runs, timeout: 20), "the command didn't run")

        let question = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Detaching will end that process.", "Detaching will end that process.")).firstMatch
        detachFromTheSidebar(in: app)
        XCTAssertTrue(question.waitForExistence(timeout: 5), "Batty didn't ask")
        app.sheets.buttons["Cancel"].firstMatch.click()
        XCTAssertTrue(waitFor({ !question.exists }, timeout: 5), "the question stayed up")
        XCTAssertEqual(waitForSessions(named: Self.name).count, 1)
        detachFromTheSidebar(in: app)
        XCTAssertTrue(question.waitForExistence(timeout: 5), "Batty didn't ask again")
        app.sheets.buttons["Detach"].firstMatch.click()
        assertDetached(in: app)
    }
}
