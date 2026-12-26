// ProjectRunRelaunchUITests.swift

import XCTest

/// A Session of a Project that its server keeps running, after a quit and a new launch (#1132).
/// The stand-in server lives in the app, so each launch says what became of the Project.
nonisolated final class ProjectRunRelaunchUITests: ProjectsUITestCase {
    private static let server = "UITest Server"
    /// `UITestGatewayFixture.pin(for: .empty)`.
    private static let pin = String(repeating: "3", count: 64)
    private static let projectID = UUID()
    private static let ended = "This Project isn't running on UITest Server any more. Open it again to start it."

    /// The layout file is the test's own, in the folder that `setUpWithError` makes.
    @MainActor
    private func launch(_ answer: String, saving isFirst: Bool = false) throws -> XCUIApplication {
        try XCTSkipUnless(ProjectRunOpenUITests.isOnInBeta, "running Projects are off in this build")
        var project = ProjectFixture.project(
            name: "Site", root: try makeDirectory("site"), layout: ProjectFixture.terminal([ProjectFixture.tab("Server"), ProjectFixture.tab("Tests")]),
            preset: "singlePane", id: Self.projectID)
        project["remote"] = ["serverKeyHash": Self.pin, "serverName": Self.server, "rootPath": "/srv/uitest"]
        project["opensOn"] = "remote"
        return try launchApp(
            projects: isFirst ? [project] : nil,
            extraArguments: BattyUITestHarness.remoteTerminalsOptInArguments + [BattyUITestHarness.keepTerminalsRunningKeyArgument, "YES"],
            extraEnvironment: [
                BattyUITestHarness.layoutFileEnvVar: scratch.appending(path: "terminal-layout.json").path,
                BattyUITestHarness.fakeGatewayEnvVar: "empty", "BATTY_UI_TEST_PROJECT_RUN": answer, "BATTY_UI_TEST_PROJECT_ID": Self.projectID.uuidString,
            ]).app
    }

    /// Opens the Project that already runs, and returns its Session.
    @MainActor
    private func openRunning(in app: XCUIApplication) throws -> CLITopology.Session {
        attachThroughPicker("Site", in: app)
        let session = try XCTUnwrap(waitForSessions(named: "Site").first)
        for name in ["Server", "Tests", "Added"] { assertTab(name, in: app) }
        return session
    }

    @MainActor
    private func quit(_ app: XCUIApplication) {
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "Cmd-Q did not quit Batty")
    }

    @MainActor
    private func assertTab(_ name: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(BattyUITestHarness.tabChip(named: name, in: app).waitForExistence(timeout: 15), "no Tab called \(name)", file: file, line: line)
    }

    /// Nothing asks and nothing warns: a relaunch starts nothing.
    @MainActor
    private func assertNoQuestion(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        for one in ["project-startup-trust", "project-opening"] { XCTAssertFalse(element(one, in: app).exists, "\(one) is up", file: file, line: line) }
        XCTAssertFalse(app.buttons["Try Again"].firstMatch.exists || app.buttons["OK"].firstMatch.exists, "an alert is up", file: file, line: line)
    }

    @MainActor
    func testARelaunchShowsTheProjectsTabsAgain() throws {
        let app = try launch("running", saving: true)
        let session = try openRunning(in: app)
        let tabs = session.pane(session.focusedPaneID)?.tabIDs
        quit(app)

        // Another Mac added a terminal meanwhile: its Tab is the last one and isn't selected.
        let relaunched = try launch("grown")
        defer { relaunched.terminate() }
        for name in ["Server", "Tests", "Added", "Elsewhere"] { assertTab(name, in: relaunched) }
        let restored = try XCTUnwrap(waitForSessions(named: "Site").first)
        let before = try XCTUnwrap(session.pane(session.focusedPaneID)), pane = try XCTUnwrap(restored.pane(session.focusedPaneID))
        XCTAssertEqual(restored.id, session.id)
        XCTAssertEqual(pane.tabIDs.count, 4)
        XCTAssertEqual(Array(pane.tabIDs.prefix(3)), tabs)
        XCTAssertEqual(pane.activeTabID, before.activeTabID)
        assertNoQuestion(in: relaunched)
        // It is still that Project's Session, so an Open leads to it.
        openThroughPicker("Site", in: relaunched)
        XCTAssertEqual(waitForSessions(named: "Site").map(\.id), [session.id])
        assertNoQuestion(in: relaunched)
    }

    @MainActor
    func testARelaunchAfterTheProjectEndedSaysSo() throws {
        let app = try launch("running", saving: true)
        let session = try openRunning(in: app)
        quit(app)

        let relaunched = try launch("ended")
        defer { relaunched.terminate() }
        // A static text has its words in `value`.
        let strips = relaunched.descendants(matching: .any).matching(identifier: "pane-status-strip.\(session.focusedPaneID)")
        let says = strips.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", Self.ended, Self.ended)).firstMatch
        let isSaid = says.waitForExistence(timeout: 20)
        let strip = strips.firstMatch
        XCTAssertTrue(isSaid, "the Tab doesn't say that the Project isn't running, but: \(strip.exists ? "\(strip.label) / \(String(describing: strip.value))" : "nothing")")
        let restored = try XCTUnwrap(waitForSessions(named: "Site").first)
        XCTAssertEqual(restored.id, session.id)
        XCTAssertEqual(restored.pane(session.focusedPaneID)?.tabIDs, session.pane(session.focusedPaneID)?.tabIDs)
        assertNoQuestion(in: relaunched)
    }

    @MainActor
    func testATabClosedBeforeTheRelaunchStaysClosed() throws {
        let app = try launch("running", saving: true)
        let session = try openRunning(in: app)
        let pane = try XCTUnwrap(session.pane(session.focusedPaneID))
        XCTAssertEqual(pane.tabIDs.count, 3)
        BattyUITestHarness.tabChip(named: "Tests", in: app).click()
        let shown = BattyCLI.waitForTopology { $0.pane(pane.id).map { $0.activeTabID != pane.activeTabID } == true }
        let closed = try XCTUnwrap(shown?.pane(pane.id)?.activeTabID, "a click didn't show the other Tab")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.pane(pane.id)?.tabIDs == pane.tabIDs.filter { $0 != closed } }, "Cmd-W did not close the Tab")
        quit(app)

        // The new terminal's Tab shows that Batty has compared the Session with the server.
        let relaunched = try launch("grown")
        defer { relaunched.terminate() }
        for name in ["Server", "Added", "Elsewhere"] { assertTab(name, in: relaunched) }
        XCTAssertFalse(BattyUITestHarness.tabChip(named: "Tests", in: relaunched).exists, "the closed Tab came back")
        XCTAssertEqual(try XCTUnwrap(waitForSessions(named: "Site").first).pane(pane.id)?.tabIDs.count, 3)
    }
}
