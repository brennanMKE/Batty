// ProjectsStartupTests.swift

import XCTest

/// Startup commands and the trust sheet (#0478, covering #0473). The
/// command a Project runs is `touch <marker>`, so the test waits on a file
/// the shell creates; nothing here waits on elapsed time.
nonisolated final class ProjectsStartupTests: ProjectsUITestCase {
    @MainActor
    private func sheet(in app: XCUIApplication) -> XCUIElement {
        element("project-startup-trust", in: app)
    }

    /// Each command reads as one element, `project-startup-trust.command.<n>`, whose label
    /// joins the Pane/Tab label, the folder and the command.
    @MainActor
    private func listsCommand(containing text: String, in app: XCUIApplication) -> Bool {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "project-startup-trust.command.", text
        )).firstMatch.exists
    }

    @MainActor
    private func sheetButton(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons[identifier]
    }

    @MainActor
    private func waitForSheet(in app: XCUIApplication) {
        XCTAssertTrue(sheet(in: app).waitForExistence(timeout: 10), "the startup-command trust sheet did not appear")
    }

    @MainActor
    private func clickSheetButton(_ identifier: String, _ title: String, in app: XCUIApplication) {
        let button = sheetButton(identifier, in: app)
        XCTAssertTrue(button.waitForExistence(timeout: 10), "no \(title) button in the trust sheet")
        button.click()
    }

    @MainActor
    func testTrustSheetGatesStartupCommandsAndRemembersApproval() throws {
        let root = try makeDirectory("runner-root"), web = try makeDirectory("web", in: root)
        let first = scratch.appending(path: "ran-first")
        let edited = scratch.appending(path: "ran-edited")
        let command = "touch \(BattyCLI.shellQuoted(first.path))"
        let project = ProjectFixture.project(
            name: "Runner",
            root: root,
            layout: ProjectFixture.terminal([ProjectFixture.tab("Server", directory: "web", command: command)]),
            preset: "singlePane",
            runStartupCommands: true
        )
        let (app, _) = try launchApp(projects: [project])
        defer { app.terminate() }

        // Open Without Running: the Session opens, the command does not run.
        openThroughPicker("Runner", in: app)
        waitForSheet(in: app)
        XCTAssertTrue(listsCommand(containing: first.lastPathComponent, in: app), "the trust sheet does not list the command")
        XCTAssertTrue(listsCommand(containing: root.lastPathComponent, in: app), "the trust sheet does not show the command's folder")
        XCTAssertNil(BattyCLI.topology().flatMap { sessions(named: "Runner", in: $0).first }, "a Session opened before the trust sheet was answered")
        clickSheetButton("project-startup-trust.open-without-running", "Open Without Running", in: app)
        var runner = try XCTUnwrap(waitForSessions(named: "Runner").first)
        XCTAssertTrue(waitFor({ !self.sheet(in: app).exists }, timeout: 5), "the sheet stayed up after Open Without Running")
        assertShellResponds(pane: runner.focusedPaneID, app: app)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path), "Open Without Running ran the startup command")
        XCTAssertNil(ProjectFixture.read(storeFile)?.first?["approvedCommandsHash"] as? String, "Open Without Running stored an approval")

        // Run Commands with the approval remembered.
        closeSession(runner.id)
        openThroughPicker("Runner", in: app)
        waitForSheet(in: app)
        let remember = app.checkBoxes["project-startup-trust.remember"]
        XCTAssertTrue(remember.waitForExistence(timeout: 5), "no remember toggle in the trust sheet")
        if !isChecked(remember) { remember.click() }
        XCTAssertTrue(isChecked(remember), "the remember toggle is off: \(remember.debugDescription)")
        clickSheetButton("project-startup-trust.run", "Run Commands", in: app)
        runner = try XCTUnwrap(waitForSessions(named: "Runner").first)
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: first.path, timeout: 60), "Run Commands did not run the startup command")
        assertShellResponds(pane: runner.focusedPaneID, app: app)
        XCTAssertNotNil(ProjectFixture.read(storeFile)?.first?["approvedCommandsHash"] as? String, "the approval was not stored")

        // Approved: opening again runs without asking.
        try FileManager.default.removeItem(at: first)
        closeSession(runner.id)
        openThroughPicker("Runner", in: app)
        runner = try XCTUnwrap(waitForSessions(named: "Runner").first)
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: first.path, timeout: 60), "the approved command did not run on the third open")
        XCTAssertFalse(sheet(in: app).exists, "the trust sheet appeared for an approved command set")

        // Without its folder the approved command runs nowhere (#1207), and the Tab says so.
        closeSession(runner.id)
        try FileManager.default.removeItem(at: first)
        try FileManager.default.removeItem(at: web)
        openThroughPicker("Runner", in: app)
        runner = try XCTUnwrap(waitForSessions(named: "Runner").first)
        XCTAssertTrue(waitingChip(in: app).waitForExistence(timeout: 10), "the Tab does not say that its command did not run")
        XCTAssertTrue(waitingChip(in: app).label.contains("folder, web,"), "the mark does not name the folder: \(waitingChip(in: app).label)")
        assertShellResponds(pane: runner.focusedPaneID, app: app)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path), "the command ran outside its folder")
        // Copy Startup Command, then Dismiss.
        chooseWaitingAction(position: 2, in: app)
        XCTAssertTrue(waitFor({ !self.waitingChip(in: app).exists }, timeout: 10), "the mark stayed after Dismiss")
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)

        // Editing the command brings the sheet back.
        openEditorFromFileMenu(in: app)
        click("project-editor.list.row.Runner", in: app)
        replaceText(in: "project-editor.tab.1.command", with: "touch \(BattyCLI.shellQuoted(edited.path))", app: app)
        click("project-editor.save", in: app)
        XCTAssertTrue(
            waitFor({ ProjectFixture.read(self.storeFile)?.first.map(ProjectFixture.commands(of:))?.first?.contains(edited.lastPathComponent) == true }, timeout: 10),
            "the edited command was not saved"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path), "Dismiss ran the command, or its folder's return did")
        closeEditor(in: app)

        closeSession(runner.id)
        openThroughPicker("Runner", in: app)
        waitForSheet(in: app)
        XCTAssertTrue(listsCommand(containing: edited.lastPathComponent, in: app), "the trust sheet does not list the edited command")
        clickSheetButton("project-startup-trust.open-without-running", "Open Without Running", in: app)
        _ = waitForSessions(named: "Runner")
        XCTAssertFalse(FileManager.default.fileExists(atPath: edited.path), "the unapproved edited command ran")
    }

    /// This Mac's own Belfry, played by the app, says that the Project already runs in it (#1136), so
    /// Batty asks about that first. In the trust sheet, Return is not bound to Run Commands, and
    /// Escape cancels the open.
    @MainActor
    func testTrustSheetEscapeCancelsTheOpenAndReturnRunsNothing() throws {
        let root = try makeDirectory("cancel-root")
        let marker = scratch.appending(path: "ran-cancelled")
        var project = ProjectFixture.project(
            name: "Cancelled",
            root: root,
            layout: ProjectFixture.terminal([ProjectFixture.tab("Server", command: "touch \(BattyCLI.shellQuoted(marker.path))")]),
            preset: "singlePane",
            runStartupCommands: true
        )
        project["remote"] = ["serverKeyHash": String(repeating: "3", count: 64), "serverName": "UITest Server", "rootPath": root.path]
        project["opensOn"] = "remote"
        let (app, _) = try launchApp(
            projects: [project],
            extraArguments: BattyUITestHarness.remoteTerminalsOptInArguments,
            extraEnvironment: [BattyUITestHarness.fakeGatewayEnvVar: "empty", "BATTY_UI_TEST_OWN_BELFRY_TERMINALS": "1"])
        defer { app.terminate() }

        let dialog = element("project-running", in: app)
        openThroughPicker("Cancelled", in: app)
        XCTAssertTrue(dialog.waitForExistence(timeout: 10), "Batty did not say that the Project already runs")
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !dialog.exists }, timeout: 5), "Return did not cancel")
        XCTAssertFalse(sheet(in: app).exists, "a cancelled open asked about the commands")
        openThroughPicker("Cancelled", in: app)
        XCTAssertTrue(dialog.waitForExistence(timeout: 10), "Batty did not say again that the Project already runs")
        clickSheetButton("project-running.separate-copy", "Open a Separate Copy", in: app)
        waitForSheet(in: app)
        XCTAssertFalse(app.checkBoxes["project-startup-trust.remember"].exists, "a separate copy offers to remember the approval")
        XCTAssertTrue(sheetButton("project-startup-trust.cancel", in: app).waitForExistence(timeout: 5), "no Cancel button in the trust sheet")

        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertFalse(
            waitFor({ !self.sheet(in: app).exists }, timeout: 2),
            "Return answered the trust sheet"
        )
        XCTAssertNil(BattyCLI.topology().flatMap { sessions(named: "Cancelled", in: $0).first }, "Return opened the Project")

        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.sheet(in: app).exists }, timeout: 5), "Escape did not dismiss the trust sheet")
        XCTAssertNil(BattyCLI.topology().flatMap { sessions(named: "Cancelled", in: $0).first }, "Escape opened the Project")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "a cancelled open ran the startup command")
        XCTAssertNil(ProjectFixture.read(storeFile)?.first?["approvedCommandsHash"] as? String, "a cancelled open stored an approval")

        // The server's items, and its list without a terminal: the toolbar gets its item only
        // while the popover is open.
        XCTAssertTrue(app.menuBars.firstMatch.menuItems["Open Project on Remote"].waitForExistence(timeout: 20), "the server's items aren't in the File menu")
        let file = try XCTUnwrap(BattyUITestHarness.openMenuBarMenu("File", anchor: "New Window", in: app), "the File menu did not open")
        for title in BattyUITestHarness.fileMenuRemoteTitles { XCTAssertTrue(file.menuItems[title].exists, "File has no \(title)") }
        app.typeKey(.escape, modifierFlags: [])
        let button = app.windows.firstMatch.buttons["toolbar.remote-terminals"]
        XCTAssertFalse(button.exists, "the toolbar has Remote Terminals, and nothing runs")
        let window = try XCTUnwrap(BattyUITestHarness.openMenuBarMenu("Window", anchor: "Show Reminders", in: app), "the Window menu did not open")
        window.menuItems[BattyUITestHarness.showRemoteTerminalsTitle].click()
        XCTAssertTrue(element("remote-terminals.empty", in: app).waitForExistence(timeout: 10), "the popover without terminals did not open")
        XCTAssertFalse(element("remote-terminals.list", in: app).exists, "the popover lists a terminal")
        XCTAssertTrue(button.exists, "the popover is open without its toolbar item")
    }

    /// `/bin/sh` is not zsh or bash, so Batty loads no shell integration into it and it never
    /// reports OSC 7: the situation of #0479. The deadline is real time (10 s), so waits
    /// here are expectation timeouts used as failure guards, not sleeps.
    ///
    /// The chip is one accessibility element, so its label carries the warning.
    @MainActor
    private func waitingChip(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "tab-chip.", "Startup command not run"
        )).firstMatch
    }

    /// Picks the menu's `position`th enabled item with the keyboard. The menu
    /// belongs to a part of the chip that is not an accessibility element, so
    /// XCUITest can't see its items.
    @MainActor
    private func chooseWaitingAction(position: Int, in app: XCUIApplication) {
        let chip = waitingChip(in: app)
        XCTAssertTrue(chip.waitForExistence(timeout: 60), "the startup-command waiting indicator never appeared")
        // The menu's center: 10 pt padding, the 14 pt close button, 6 pt
        // spacing, then half of the 14 pt menu, give or take a point.
        chip.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -38, dy: 0)).click()
        for _ in 0..<position { app.typeKey(.downArrow, modifierFlags: []) }
        app.typeKey(.return, modifierFlags: [])
    }

    @MainActor
    func testShellThatNeverReportsShowsWaitingIndicatorWithRunNowAndDismiss() throws {
        let root = try makeDirectory("silent-root")
        let marker = scratch.appending(path: "ran-silent")
        let command = "touch \(BattyCLI.shellQuoted(marker.path))"
        let project = ProjectFixture.project(
            name: "Silent",
            root: root,
            layout: ProjectFixture.terminal([ProjectFixture.tab("Server", command: command)]),
            preset: "singlePane",
            runStartupCommands: true
        )
        let (app, _) = try launchApp(projects: [project], extraArguments: ["-co.sstools.Batty.defaultShell", "/bin/sh"])
        defer { app.terminate() }

        openThroughPicker("Silent", in: app)
        waitForSheet(in: app)
        let remember = app.checkBoxes["project-startup-trust.remember"]
        if remember.waitForExistence(timeout: 5), !isChecked(remember) { remember.click() }
        clickSheetButton("project-startup-trust.run", "Run Commands", in: app)
        var silent = try XCTUnwrap(waitForSessions(named: "Silent").first)

        // Run Now types the command once.
        chooseWaitingAction(position: 1, in: app)
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: marker.path, timeout: 60), "Run Now did not run the startup command")
        XCTAssertTrue(waitFor({ !self.waitingChip(in: app).exists }, timeout: 10), "the indicator stayed after Run Now")
        assertShellResponds(pane: silent.focusedPaneID, app: app)

        // Dismiss types nothing.
        try FileManager.default.removeItem(at: marker)
        closeSession(silent.id)
        openThroughPicker("Silent", in: app)
        silent = try XCTUnwrap(waitForSessions(named: "Silent").first)
        chooseWaitingAction(position: 2, in: app)
        XCTAssertTrue(waitFor({ !self.waitingChip(in: app).exists }, timeout: 10), "the indicator stayed after Dismiss")
        assertShellResponds(pane: silent.focusedPaneID, app: app)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "Dismiss still ran the startup command")
    }

}
