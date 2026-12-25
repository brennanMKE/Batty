// ProjectRunOpenUITests.swift

import XCTest

/// Opening a Project on a server that keeps it running (#1023), with the stand-in server's
/// scripted answers (`UITestGatewayOptions.ProjectRun` in BattyKit).
nonisolated final class ProjectRunOpenUITests: ProjectsUITestCase {
    /// `FeatureFlags.projectRuns` in Batty Beta. Nothing can force a flag on, so these tests skip
    /// themselves in a build where `FeatureFlags.shipping(_:)` has it off.
    static let isOnInBeta = true

    private static let server = "UITest Server"
    /// `UITestGatewayFixture.pin(for: .empty)`.
    private static let pin = String(repeating: "3", count: 64)

    @MainActor
    private func launch(_ answer: String, tabs: [[String: Any]], runsCommands: Bool = true) throws -> XCUIApplication {
        try XCTSkipUnless(Self.isOnInBeta, "running Projects are off in this build")
        var project = ProjectFixture.project(
            name: "Site", root: try makeDirectory("site"), layout: ProjectFixture.terminal(tabs), preset: "singlePane", runStartupCommands: runsCommands)
        project["remote"] = ["serverKeyHash": Self.pin, "serverName": Self.server, "rootPath": "/srv/uitest"]
        project["opensOn"] = "remote"
        return try launchApp(
            projects: [project], extraArguments: BattyUITestHarness.remoteTerminalsOptInArguments,
            extraEnvironment: [BattyUITestHarness.fakeGatewayEnvVar: "empty", "BATTY_UI_TEST_PROJECT_RUN": answer]).app
    }

    /// A button of the alert, whatever element type the alert has.
    @MainActor
    private func alertButton(_ title: String, in app: XCUIApplication) -> XCUIElement { app.buttons[title].firstMatch }

    /// The alert's text, once it is up.
    @MainActor
    private func waitForAlert(containing text: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let shown = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", text, text)).firstMatch
        XCTAssertTrue(shown.waitForExistence(timeout: 15), "no alert that says \(text)", file: file, line: line)
    }

    @MainActor
    private func assertNothingOpened(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(BattyCLI.topology().flatMap { sessions(named: "Site", in: $0).first }, "a Session opened", file: file, line: line)
        XCTAssertFalse(element("project-startup-trust", in: app).exists, "the question about commands is up", file: file, line: line)
    }

    @MainActor
    func testAnUnreachableServerSaysSoAndOpensNothing() throws {
        let app = try launch("unreachable", tabs: [ProjectFixture.tab("Server", command: "make serve")])
        defer { app.terminate() }
        openThroughPicker("Site", in: app)
        waitForAlert(containing: "Can't reach \(Self.server).", in: app)
        waitForAlert(containing: "Nothing was opened or started.", in: app)
        assertNothingOpened(in: app)
        // The one next step asks the server again.
        alertButton("Try Again", in: app).click()
        waitForAlert(containing: "Can't reach \(Self.server).", in: app)
        alertButton("Cancel", in: app).click()
        XCTAssertTrue(waitFor({ !self.alertButton("Try Again", in: app).exists }, timeout: 5), "the alert stayed up after Cancel")
        assertNothingOpened(in: app)
    }

    /// A window shows one sheet at a time: "Opening…", the question, "Opening…" again, then the
    /// alert, since the stand-in doesn't answer a start.
    @MainActor
    func testTheSheetsOfASlowServerFollowEachOther() throws {
        let app = try launch("slow", tabs: [ProjectFixture.tab("Server", command: "make serve")])
        defer { app.terminate() }
        let opening = element("project-opening", in: app), question = element("project-startup-trust", in: app)
        for answer in ["project-startup-trust.cancel", "project-startup-trust.run"] {
            openThroughPicker("Site", in: app)
            XCTAssertTrue(opening.waitForExistence(timeout: 10), "no sheet says that the Project is opening")
            XCTAssertTrue(question.waitForExistence(timeout: 10), "the question about commands didn't come")
            XCTAssertTrue(waitFor({ !opening.exists }, timeout: 5), "the first sheet stayed up")
            element(answer, in: app).click()
            XCTAssertTrue(waitFor({ !question.exists }, timeout: 5), "the question stayed up")
        }
        XCTAssertTrue(opening.waitForExistence(timeout: 10), "no sheet while the server is asked again")
        waitForAlert(containing: "Batty got no clear answer from \(Self.server)", in: app)
        XCTAssertTrue(waitFor({ !opening.exists }, timeout: 5), "the sheet stayed up behind the alert")
        alertButton("OK", in: app).click()
        assertNothingOpened(in: app)
        // Cancel in the first sheet.
        openThroughPicker("Site", in: app)
        XCTAssertTrue(opening.waitForExistence(timeout: 10), "no sheet says that the Project is opening")
        element("project-opening.cancel", in: app).click()
        XCTAssertTrue(waitFor({ !opening.exists }, timeout: 5), "Cancel left the sheet up")
        assertNothingOpened(in: app)
    }

    @MainActor
    func testACommandThatIsTooLongNamesItsTab() throws {
        let app = try launch("idle", tabs: [
            ProjectFixture.tab("Server", command: "make serve"), ProjectFixture.tab("Tests", command: String(repeating: "x", count: 1001)),
        ])
        defer { app.terminate() }
        openThroughPicker("Site", in: app)
        waitForAlert(containing: "The startup command of \u{201C}Tests\u{201D} is too long to run on \(Self.server).", in: app)
        assertNothingOpened(in: app)
        XCTAssertTrue(alertButton("Open Without Running", in: app).exists)
        alertButton("Edit Project\u{2026}", in: app).click()
        let name = element("project-editor.name", in: app)
        XCTAssertTrue(name.waitForExistence(timeout: 10), "Edit Project… didn't open the Project Editor")
        XCTAssertTrue(waitFor({ name.value as? String == "Site" }, timeout: 5), "the editor holds \(String(describing: name.value))")
    }

    @MainActor
    func testAnAttachShowsOneTabForEachTerminal() throws {
        // Saved with one Tab; three run.
        let app = try launch("running", tabs: [ProjectFixture.tab("Server", command: "make serve")])
        defer { app.terminate() }
        openThroughPicker("Site", in: app)
        let session = try XCTUnwrap(waitForSessions(named: "Site").first)
        XCTAssertFalse(element("project-startup-trust", in: app).exists, "Batty asked about commands that it doesn't run")
        XCTAssertFalse(alertButton("Try Again", in: app).exists || alertButton("OK", in: app).exists, "an alert is up")
        XCTAssertEqual(session.pane(session.focusedPaneID)?.tabIDs.count, 3)
        for name in ["Server", "Tests", "Added"] {
            XCTAssertTrue(BattyUITestHarness.tabChip(named: name, in: app).waitForExistence(timeout: 10), "no Tab called \(name)")
        }
        // Again: the same Session.
        openThroughPicker("Site", option: true, in: app)
        XCTAssertEqual(waitForSessions(named: "Site").map(\.id), [session.id])
    }
}
