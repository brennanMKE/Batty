// ProjectsStartupTests.swift

import CryptoKit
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
        let root = try makeDirectory("runner-root")
        let first = scratch.appending(path: "ran-first")
        let edited = scratch.appending(path: "ran-edited")
        let command = "touch \(BattyCLI.shellQuoted(first.path))"
        let project = ProjectFixture.project(
            name: "Runner",
            root: root,
            layout: ProjectFixture.terminal([ProjectFixture.tab("Server", command: command)]),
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

        // Editing the command brings the sheet back.
        openEditorFromFileMenu(in: app)
        click("project-editor.list.row.Runner", in: app)
        replaceText(in: "project-editor.tab.1.command", with: "touch \(BattyCLI.shellQuoted(edited.path))", app: app)
        click("project-editor.save", in: app)
        XCTAssertTrue(
            waitFor({ ProjectFixture.read(self.storeFile)?.first.map(ProjectFixture.commands(of:))?.first?.contains(edited.lastPathComponent) == true }, timeout: 10),
            "the edited command was not saved"
        )
        closeEditor(in: app)

        closeSession(runner.id)
        openThroughPicker("Runner", in: app)
        waitForSheet(in: app)
        XCTAssertTrue(listsCommand(containing: edited.lastPathComponent, in: app), "the trust sheet does not list the edited command")
        clickSheetButton("project-startup-trust.open-without-running", "Open Without Running", in: app)
        _ = waitForSessions(named: "Runner")
        XCTAssertFalse(FileManager.default.fileExists(atPath: edited.path), "the unapproved edited command ran")
    }

    /// What Batty stores for **Don't ask again** on the server: one command in
    /// the root folder of a Project that opens there.
    private func serverApproval(root: String, command: String, server: String, folder: String) -> String {
        func fields(_ values: [String]) -> String { values.map { "\($0.utf8.count):\($0)\u{1F}" }.joined() }
        let text = fields([root]) + "\u{1E}" + fields(["0", "0", ".", command]) + "\u{1E}\u{1D}" + fields([server, folder, "remote"])
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Remote Terminals is off by default, so a Project that names a server
    /// opens on this Mac, where its command isn't approved (#1208).
    @MainActor
    func testAServersProjectOpenedHereAsksOnceMoreAndSaysWhy() throws {
        let root = try makeDirectory("server-root")
        let marker = scratch.appending(path: "ran-here")
        let command = "touch \(BattyCLI.shellQuoted(marker.path))"
        var project = ProjectFixture.project(
            name: "Served",
            root: root,
            layout: ProjectFixture.terminal([ProjectFixture.tab("Server", command: command)]),
            preset: "singlePane",
            runStartupCommands: true
        )
        project["remote"] = ["serverKeyHash": "aa11", "serverName": "gordon", "rootPath": "~/Developer/served"]
        project["opensOn"] = "remote"
        let approval = serverApproval(root: root.path, command: command, server: "aa11", folder: "~/Developer/served")
        project["approvedCommandsHash"] = approval
        let (app, _) = try launchApp(projects: [project])
        defer { app.terminate() }

        openThroughPicker("Served", in: app)
        waitForSheet(in: app)
        let reason = element("project-startup-trust.here", in: app)
        XCTAssertTrue(reason.waitForExistence(timeout: 5), "the sheet doesn't say why the Project opens here")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "the command ran before it was allowed here")
        clickSheetButton("project-startup-trust.run", "Run Commands", in: app)
        let served = try XCTUnwrap(waitForSessions(named: "Served").first)
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: marker.path, timeout: 60), "Run Commands did not run the startup command")
        XCTAssertEqual(ProjectFixture.read(storeFile)?.first?["approvedCommandsHash"] as? String, approval, "the server's approval changed")
        XCTAssertNotNil(ProjectFixture.read(storeFile)?.first?["approvedHereHash"] as? String, "the approval for this Mac was not stored")

        try FileManager.default.removeItem(at: marker)
        closeSession(served.id)
        openThroughPicker("Served", in: app)
        _ = try XCTUnwrap(waitForSessions(named: "Served").first)
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: marker.path, timeout: 60), "the approved command did not run on the second open")
        XCTAssertFalse(sheet(in: app).exists, "the trust sheet appeared for a command set that is approved here")
    }

    /// This Mac's own Belfry, played by the app, says that the Project already runs in it (#1136).
    @MainActor
    func testAProjectRunningInThisMacsBelfryOpensOnlyAsASeparateCopy() throws {
        let root = try makeDirectory("own-root")
        let marker = scratch.appending(path: "ran-own")
        var project = ProjectFixture.project(
            name: "Own",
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

        for key in [XCUIKeyboardKey.escape, .return] {
            openThroughPicker("Own", in: app)
            XCTAssertTrue(dialog.waitForExistence(timeout: 10), "Batty did not say that the Project already runs")
            app.typeKey(key.rawValue, modifierFlags: [])
            XCTAssertTrue(waitFor({ !dialog.exists }, timeout: 5), "the key did not cancel")
            XCTAssertFalse(sheet(in: app).exists, "a cancelled open asked about the commands")
            XCTAssertNil(BattyCLI.topology().flatMap { sessions(named: "Own", in: $0).first }, "a cancelled open opened the Project")
        }

        openThroughPicker("Own", in: app)
        XCTAssertTrue(dialog.waitForExistence(timeout: 10), "Batty did not say that the Project already runs")
        clickSheetButton("project-running.separate-copy", "Open a Separate Copy", in: app)
        waitForSheet(in: app)
        XCTAssertFalse(app.checkBoxes["project-startup-trust.remember"].exists, "a separate copy offers to remember the approval")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "the command ran before it was allowed")
        clickSheetButton("project-startup-trust.run", "Run Commands", in: app)
        _ = try XCTUnwrap(waitForSessions(named: "Own").first)
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: marker.path, timeout: 60), "Run Commands did not run the startup command")
    }

    /// Return is not bound to Run Commands, and Escape cancels the open.
    @MainActor
    func testTrustSheetEscapeCancelsTheOpenAndReturnRunsNothing() throws {
        let root = try makeDirectory("cancel-root")
        let marker = scratch.appending(path: "ran-cancelled")
        let project = ProjectFixture.project(
            name: "Cancelled",
            root: root,
            layout: ProjectFixture.terminal([ProjectFixture.tab("Server", command: "touch \(BattyCLI.shellQuoted(marker.path))")]),
            preset: "singlePane",
            runStartupCommands: true
        )
        let (app, _) = try launchApp(projects: [project])
        defer { app.terminate() }

        openThroughPicker("Cancelled", in: app)
        waitForSheet(in: app)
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

    /// An approved command whose Tab folder is gone types nothing in the root (#1207).
    @MainActor
    func testACommandWithoutItsFolderIsNotRun() throws {
        let root = try makeDirectory("moved-root")
        let web = root.appending(path: "web")
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        let marker = scratch.appending(path: "ran-moved")
        let project = ProjectFixture.project(
            name: "Moved",
            root: root,
            layout: ProjectFixture.terminal([ProjectFixture.tab("Server", directory: "web", command: "touch \(BattyCLI.shellQuoted(marker.path))")]),
            preset: "singlePane",
            runStartupCommands: true
        )
        let (app, _) = try launchApp(projects: [project])
        defer { app.terminate() }

        openThroughPicker("Moved", in: app)
        waitForSheet(in: app)
        let remember = app.checkBoxes["project-startup-trust.remember"]
        XCTAssertTrue(remember.waitForExistence(timeout: 5), "no remember toggle in the trust sheet")
        if !isChecked(remember) { remember.click() }
        clickSheetButton("project-startup-trust.run", "Run Commands", in: app)
        var moved = try XCTUnwrap(waitForSessions(named: "Moved").first)
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: marker.path, timeout: 60), "the command did not run in its folder")
        closeSession(moved.id)

        try FileManager.default.removeItem(at: marker)
        try FileManager.default.removeItem(at: web)
        openThroughPicker("Moved", in: app)
        moved = try XCTUnwrap(waitForSessions(named: "Moved").first)
        XCTAssertFalse(sheet(in: app).exists, "the approval was lost")
        XCTAssertTrue(waitingChip(in: app).waitForExistence(timeout: 10), "the Tab does not say that its command did not run")
        XCTAssertTrue(waitingChip(in: app).label.contains("web"), "the mark does not name the folder: \(waitingChip(in: app).label)")
        assertShellResponds(pane: moved.focusedPaneID, app: app)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "the command ran outside its folder")

        // Copy, then Dismiss.
        chooseWaitingAction(position: 2, in: app)
        XCTAssertTrue(waitFor({ !self.waitingChip(in: app).exists }, timeout: 10), "the mark stayed after Dismiss")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "Dismiss ran the startup command")
    }
}
