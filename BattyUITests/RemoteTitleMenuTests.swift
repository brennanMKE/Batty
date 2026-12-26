// RemoteTitleMenuTests.swift

import CoreGraphics
import XCTest

/// File › Open Project on Remote stays open while a remote terminal's title changes, as an
/// agent's does (#0976). Counts the menu windows on screen: the accessibility tree keeps the
/// items of a closed menu and is too slow to see a submenu close and open again.
nonisolated final class RemoteTitleMenuTests: ProjectsUITestCase {
    private enum RemoteTab {
        case focused, background
    }

    private static let submenuTitle = "Open Project on Remote"
    private static let projectName = "Menu One"
    /// Before the fix one title was enough to close the submenu.
    private static let titlesPerWatch = 30
    private static let samplesPerWatch = 300

    private var titleCountFile: String { scratch.appending(path: "remote-titles").path }

    private func titlesSent() -> Int {
        BattyCLI.readTrimmed(titleCountFile).flatMap(Int.init) ?? 0
    }

    private func openMenuCount() -> Int {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.filter { window in
            (window[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.popUpMenuWindow))
                && (window[kCGWindowOwnerName as String] as? String)?.hasPrefix("Batty") == true
        }.count
    }

    /// Waits for `count` menus on screen, then requires them in every sample until enough
    /// titles were sent, or enough samples taken when there are no titles.
    @MainActor
    private func assertMenusStayOpen(_ count: Int, whileTitlesChange: Bool, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(waitFor({ self.openMenuCount() == count }, timeout: 5), "\(what) did not open", file: file, line: line)
        let target = whileTitlesChange ? titlesSent() + Self.titlesPerWatch : 0
        let deadline = Date().addingTimeInterval(60)
        var samples = 0
        var closed = 0
        while titlesSent() < target || samples < Self.samplesPerWatch, Date() < deadline {
            samples += 1
            if openMenuCount() < count { closed += 1 }
            pause(0.004)
        }
        XCTAssertGreaterThanOrEqual(titlesSent(), target, "the titles stopped, so this proves nothing", file: file, line: line)
        XCTAssertEqual(closed, 0, "\(what) was closed in \(closed) of \(samples) samples", file: file, line: line)
    }

    @MainActor
    private func chooseProjectOnRemote(titles: Bool, tab: RemoteTab = .focused, twoServers: Bool = false, attaches: Bool = false) throws {
        let submenuTitle = attaches ? "Attach Project" : Self.submenuTitle
        // A running one that isn't saved here has the stand-in server's name.
        let projectName = attaches ? "UITest" : Self.projectName
        let project = ProjectFixture.project(name: Self.projectName, root: try makeDirectory("menu-one"), layout: ProjectFixture.terminal())
        var environment = [BattyUITestHarness.fakeGatewayEnvVar: "disconnected"]
        if titles { environment["BATTY_UI_TEST_REMOTE_TITLES"] = titleCountFile }
        if twoServers { environment["BATTY_UI_TEST_SECOND_SERVER"] = "1" }
        if attaches { environment.merge(["BATTY_UI_TEST_PROJECT_RUN": "running", "BATTY_UI_TEST_PROJECT_ID": UUID().uuidString]) { _, new in new } }
        let (app, _) = try launchApp(
            projects: [project], extraArguments: BattyUITestHarness.remoteTerminalsOptInArguments, extraEnvironment: environment)
        defer { app.terminate() }
        XCTAssertTrue(app.menuBars.firstMatch.menuItems[submenuTitle].waitForExistence(timeout: 20), "no \(submenuTitle)")

        XCTAssertTrue(BattyUITestHarness.openRemoteTerminals(app).exists, "the Remote Terminals popover did not open")
        let reconnect = BattyUITestHarness.element("remote-terminals.row.uitest-disconnected", in: app).buttons["remote-terminals.row.primary"]
        XCTAssertTrue(reconnect.waitForExistence(timeout: 10), "no terminal to reconnect")
        reconnect.click()
        let chip = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "on UITest Server, controller")).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 15), "no remote Tab")
        if titles {
            // Until a title names the Tab, an open menu has nothing to be kept from.
            XCTAssertTrue(
                waitFor({ !BattyScreen.identifiers(withPrefix: "tab-chip.remote-title-", in: app).isEmpty }, timeout: 15),
                "no Tab chip shows a remote title: \(BattyScreen.identifiers(withPrefix: "tab-chip.", in: app))")
        }
        if tab == .background {
            let (session, _) = try BattyCLI.newSession(at: try makeDirectory("local"))
            XCTAssertNotNil(BattyCLI.waitForTopology { $0.selectedSessionID == session.id }, "the local Session is not selected")
        }

        // Hovering, not clicking: the pointer rests where it is while the user reads.
        let submenuItem = openMenu("File", in: app).menuItems[submenuTitle]
        submenuItem.hover()
        assertMenusStayOpen(2, whileTitlesChange: titles, submenuTitle)
        var choice = menuItem(projectName, in: submenuItem.menus.firstMatch)
        if twoServers {
            choice.hover()
            assertMenusStayOpen(3, whileTitlesChange: titles, "the Project's server submenu")
            choice = choice.menus.firstMatch.menuItems["UITest Server"]
        }
        choice.click()
        XCTAssertEqual(waitForSessions(named: projectName).count, 1, "choosing the Project did not open it")
    }

    /// The control: without titles it stayed open before the fix too.
    @MainActor
    func testSubmenuStaysOpenWithoutTitles() throws {
        try chooseProjectOnRemote(titles: false)
    }

    @MainActor
    func testSubmenuStaysOpenWhileTheFocusedRemoteTabsTitleChanges() throws {
        try chooseProjectOnRemote(titles: true)
    }

    @MainActor
    func testSubmenuStaysOpenWhileABackgroundRemoteTabsTitleChanges() throws {
        try chooseProjectOnRemote(titles: true, tab: .background)
    }

    @MainActor
    func testServerSubmenuStaysOpenWhileTitlesChange() throws {
        try chooseProjectOnRemote(titles: true, twoServers: true)
    }

    /// File › Attach Project (#1133).
    @MainActor
    func testAnOpenAttachMenuStaysOpen() throws {
        try XCTSkipUnless(ProjectRunOpenUITests.isOnInBeta, "running Projects are off in this build")
        try chooseProjectOnRemote(titles: true, attaches: true)
    }
}
