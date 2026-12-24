// ProjectsEditorQuitTests.swift

import XCTest

/// Quitting and closing with unsaved Project Editor edits (#0481). UI-test
/// mode normally skips the editor's quit question so XCUITest's teardown
/// `terminate()` cannot hang on it; the quit test turns it back on with
/// `BATTY_UI_TEST_PROMPT_EDITOR_ON_QUIT=1` and ends by answering Discard, so
/// the app quits on its own and teardown has nothing to hang on.
nonisolated final class ProjectsEditorQuitTests: ProjectsUITestCase {
    private func existingProject() throws -> [String: Any] {
        ProjectFixture.project(
            name: "Existing",
            root: try makeDirectory("existing-root"),
            layout: ProjectFixture.split("horizontal", [ProjectFixture.terminal(), ProjectFixture.terminal()]),
            preset: "horizontalSplit"
        )
    }

    @MainActor
    private func editExistingName(in app: XCUIApplication) {
        openEditorFromFileMenu(in: app)
        click("project-editor.list.row.Existing", in: app)
        replaceText(in: "project-editor.name", with: "Existing Changed", app: app)
    }

    @MainActor
    private func editorSheet(in app: XCUIApplication) -> XCUIElement {
        editorWindow(in: app).sheets.firstMatch
    }

    @MainActor
    func testQuitWithUnsavedEditsAsksAndCancelKeepsTheAppAndTheEdit() throws {
        let (app, _) = try launchApp(
            projects: [try existingProject()],
            extraEnvironment: ["BATTY_UI_TEST_PROMPT_EDITOR_ON_QUIT": "1"]
        )
        defer { app.terminate() }

        editExistingName(in: app)
        app.typeKey("q", modifierFlags: .command)

        let sheet = editorSheet(in: app)
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Cmd-Q with unsaved edits did not ask")
        XCTAssertTrue(sheet.buttons["Save"].exists, "no Save button")
        XCTAssertTrue(sheet.buttons["Discard Changes"].exists, "no Discard Changes button")
        XCTAssertTrue(sheet.buttons["Cancel"].exists, "no Cancel button")

        sheet.buttons["Cancel"].click()
        XCTAssertTrue(waitFor({ !self.editorSheet(in: app).exists }, timeout: 10), "Cancel did not dismiss the question")
        XCTAssertEqual(app.state, .runningForeground, "Cancel did not cancel the quit")
        XCTAssertEqual(element("project-editor.name", in: app).value as? String, "Existing Changed", "Cancel lost the edit")
        XCTAssertEqual(ProjectFixture.names(in: storeFile), ["Existing"], "Cancel wrote the edit to the store")

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(editorSheet(in: app).waitForExistence(timeout: 10), "the second Cmd-Q did not ask")
        editorSheet(in: app).buttons["Discard Changes"].click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "Discard did not let the quit continue")
        XCTAssertEqual(ProjectFixture.names(in: storeFile), ["Existing"], "Discard wrote the edit to the store")
    }

    /// Save in the quit's question leads to the one about a conflict. Every
    /// answer to it lets the quit go on or cancels it. While it is up, Batty
    /// goes on: a CLI command gets its answer.
    @MainActor
    func testQuitThenSaveThenTheConflictQuestionAnswersTheQuit() throws {
        let (app, _) = try launchApp(
            projects: [try existingProject()],
            extraEnvironment: ["BATTY_UI_TEST_PROMPT_EDITOR_ON_QUIT": "1"]
        )
        defer { app.terminate() }
        let name = element("project-editor.name", in: app)
        let keepMine = app.buttons["Keep Mine"].firstMatch

        @MainActor
        func quitAndSave() {
            app.typeKey("q", modifierFlags: .command)
            let sheet = editorSheet(in: app)
            XCTAssertTrue(sheet.buttons["Discard Changes"].waitForExistence(timeout: 10), "Cmd-Q with unsaved edits did not ask")
            sheet.buttons["Save"].click()
            XCTAssertTrue(keepMine.waitForExistence(timeout: 10), "Save did not lead to the question about the conflict")
        }

        editExistingName(in: app)
        _ = BattyCLI.runExpectingSuccess(["project", "edit", "Existing", "--name", "Theirs"])
        XCTAssertTrue(element("project-editor.changed", in: app).waitForExistence(timeout: 10))

        quitAndSave()
        let topology = BattyCLI.topology()
        XCTAssertTrue(keepMine.exists, "the question went away before it was answered")
        XCTAssertEqual(topology?.sessions.count, 1, "a CLI command got no answer while the question was up")
        app.buttons["Cancel"].firstMatch.click()
        XCTAssertTrue(waitFor({ !keepMine.exists }, timeout: 10), "Cancel did not dismiss the question")
        XCTAssertEqual(app.state, .runningForeground, "Cancel did not cancel the quit")
        XCTAssertEqual(name.value as? String, "Existing Changed", "Cancel lost the edit")

        quitAndSave()
        app.buttons["Use the Saved Ones"].firstMatch.click()
        XCTAssertTrue(waitFor({ (name.value as? String) == "Theirs" }, timeout: 10), "the saved name isn't shown")
        XCTAssertEqual(app.state, .runningForeground, "Use the Saved Ones did not cancel the quit")

        replaceText(in: "project-editor.name", with: "Mine", app: app)
        _ = BattyCLI.runExpectingSuccess(["project", "edit", "Theirs", "--name", "Theirs Again"])
        XCTAssertTrue(element("project-editor.changed", in: app).waitForExistence(timeout: 10))
        quitAndSave()
        keepMine.click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "Keep Mine did not let the quit continue")
        XCTAssertEqual(ProjectFixture.names(in: storeFile), ["Mine"])
    }

    @MainActor
    func testClosingTheLastContentWindowKeepsTheAppWhileTheEditorHasUnsavedEditsAndCmdWClosesTheEditor() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        let contentIdentifier = app.windows.firstMatch.identifier
        editExistingName(in: app)
        let content = app.windows.matching(NSPredicate(format: "identifier == %@", contentIdentifier)).firstMatch
        XCTAssertTrue(content.exists, "no content window")
        let windowMenu = openMenu("Window", in: app)
        let contentItem = menuItem("Session 1", in: windowMenu)
        XCTAssertTrue(contentItem.waitForExistence(timeout: 5), "the Window menu does not list the content window: \(menuTitles(windowMenu))")
        contentItem.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitFor({ !content.exists }, timeout: 10), "the content window did not close")

        XCTAssertEqual(app.state, .runningForeground, "the app quit with unsaved editor edits")
        XCTAssertTrue(editorWindow(in: app).exists, "the editor went away with the content window")
        XCTAssertNotNil(BattyCLI.topology(), "the app stopped answering")

        let menu = openMenu("Tab", in: app)
        let close = menuItem("Close", in: menu)
        XCTAssertTrue(close.waitForExistence(timeout: 5), "no Close item in the Tab menu: \(menuTitles(menu))")
        XCTAssertTrue(close.isEnabled, "Close is disabled with only the editor open")
        closeMenus(app)

        app.typeKey("w", modifierFlags: .command)
        let sheet = editorSheet(in: app)
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Cmd-W with unsaved edits did not ask")
        sheet.buttons["Discard Changes"].click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "closing the editor did not finish the held quit")
        XCTAssertEqual(ProjectFixture.names(in: storeFile), ["Existing"], "Discard wrote the edit to the store")
    }

    @MainActor
    func testNewWindowDuringAHeldQuitOpensAWorkingWindowAndTheQuitFollowsItsClose() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        let contentIdentifier = app.windows.firstMatch.identifier
        editExistingName(in: app)
        let content = app.windows.matching(NSPredicate(format: "identifier == %@", contentIdentifier)).firstMatch
        let windowMenu = openMenu("Window", in: app)
        let contentItem = menuItem("Session 1", in: windowMenu)
        XCTAssertTrue(contentItem.waitForExistence(timeout: 5), "the Window menu does not list the content window: \(menuTitles(windowMenu))")
        contentItem.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitFor({ !content.exists }, timeout: 10), "the content window did not close")
        XCTAssertEqual(BattyCLI.topology()?.sessions.count, 0, "the closed window left a Session behind")

        let fileMenu = openMenu("File", in: app)
        let newWindow = menuItem("New Window", in: fileMenu)
        XCTAssertTrue(newWindow.waitForExistence(timeout: 5), "no New Window item: \(menuTitles(fileMenu))")
        newWindow.click()
        guard let opened = BattyCLI.waitForTopology(timeout: 20, { $0.sessions.count == 1 }) else {
            XCTFail("New Window during the held quit did not produce one Session")
            return
        }
        XCTAssertEqual(opened.sessions[0].panes.map(\.kind), ["terminal"], "the new window has no terminal Pane")
        let newContent = app.windows.matching(NSPredicate(format: "identifier != %@ AND identifier != ''", editorWindow(in: app).identifier)).firstMatch
        XCTAssertTrue(newContent.waitForExistence(timeout: 10), "the new content window is not on screen")

        click("project-editor.name", in: app)
        app.typeKey("w", modifierFlags: .command)
        let sheet = editorSheet(in: app)
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Cmd-W with unsaved edits did not ask")
        sheet.buttons["Discard Changes"].click()
        XCTAssertTrue(waitFor({ !self.editorWindow(in: app).exists }, timeout: 10), "Discard did not close the editor")
        XCTAssertEqual(app.state, .runningForeground, "closing the editor quit the app with a content window open")

        newContent.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "closing the new window did not quit the app")
    }

    /// With Keep terminals running on, a Window opened while the editor holds
    /// the quit is what comes back at the next launch, not the closed one.
    @MainActor
    func testWindowOpenedDuringAHeldQuitComesBackAfterARelaunch() throws {
        let environment = [BattyUITestHarness.layoutFileEnvVar: scratch.appending(path: "terminal-layout.json").path]
        let keepRunning = [BattyUITestHarness.keepTerminalsRunningKeyArgument, "YES"]
        let (app, _) = try launchApp(projects: [try existingProject()], extraArguments: keepRunning, extraEnvironment: environment)
        defer { app.terminate() }

        let first = try XCTUnwrap(BattyCLI.waitForTopology(timeout: 20) { $0.sessions.count == 1 }?.sessions.first?.id)
        let contentIdentifier = app.windows.firstMatch.identifier
        editExistingName(in: app)
        let content = app.windows.matching(NSPredicate(format: "identifier == %@", contentIdentifier)).firstMatch
        let windowMenu = openMenu("Window", in: app)
        let contentItem = menuItem("Session 1", in: windowMenu)
        XCTAssertTrue(contentItem.waitForExistence(timeout: 5), "the Window menu does not list the content window: \(menuTitles(windowMenu))")
        contentItem.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitFor({ !content.exists }, timeout: 10), "the content window did not close")

        let fileMenu = openMenu("File", in: app)
        menuItem("New Window", in: fileMenu).click()
        let opened = try XCTUnwrap(BattyCLI.waitForTopology(timeout: 20) { $0.sessions.count == 1 }?.sessions.first?.id)
        XCTAssertNotEqual(opened, first)
        BattyCLI.runExpectingSuccess(["session", "rename", "Held Quit Work", "--session", opened.uuidString])

        click("project-editor.name", in: app)
        app.typeKey("w", modifierFlags: .command)
        let sheet = editorSheet(in: app)
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Cmd-W with unsaved edits did not ask")
        sheet.buttons["Discard Changes"].click()
        XCTAssertTrue(waitFor({ !self.editorWindow(in: app).exists }, timeout: 10), "Discard did not close the editor")
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "Cmd-Q did not quit the app")

        let (relaunched, topology) = try launchApp(extraArguments: keepRunning, extraEnvironment: environment)
        defer { relaunched.terminate() }
        let restored = try XCTUnwrap(topology)
        // The closed Window's terminal kept running, so it may follow in a
        // Session of its own; the layout is the new Window's.
        XCTAssertEqual(restored.sessions.first?.id, opened, "the wrong Window came back")
        XCTAssertEqual(restored.sessions.first?.name, "Held Quit Work")
    }

    @MainActor
    func testCmdWWithASheetOverTheEditorLeavesTheSheetAndTheEditorAlone() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        editExistingName(in: app)
        click("project-editor.new-project", in: app)
        let sheet = editorSheet(in: app)
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "New Project with unsaved edits did not ask")

        app.typeKey("w", modifierFlags: .command)
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(waitFor({ !self.editorSheet(in: app).exists }, timeout: 10), "Cancel did not dismiss the question")
        XCTAssertTrue(editorWindow(in: app).exists, "Cmd-W behind the sheet closed the editor")
        XCTAssertEqual(element("project-editor.name", in: app).value as? String, "Existing Changed", "the edit was lost")
    }

    @MainActor
    func testCmdWAndCmdQWhileTheRootFolderPanelIsUpLeaveThePanelEditorAndAppAlone() throws {
        let (app, _) = try launchApp(
            projects: [try existingProject()],
            extraEnvironment: ["BATTY_UI_TEST_PROMPT_EDITOR_ON_QUIT": "1"]
        )
        defer { app.terminate() }

        editExistingName(in: app)
        click("project-editor.root.choose", in: app)
        let panel = editorSheet(in: app)
        XCTAssertTrue(panel.waitForExistence(timeout: 10), "Choose... did not present the folder panel as a sheet on the editor")

        app.typeKey("w", modifierFlags: .command)
        app.typeKey("q", modifierFlags: .command)

        XCTAssertEqual(app.state, .runningForeground, "Cmd-Q with the folder panel up quit the app")
        XCTAssertTrue(editorWindow(in: app).exists, "Cmd-W with the folder panel up closed the editor")
        XCTAssertTrue(panel.exists, "Cmd-W or Cmd-Q dismissed the folder panel")
        XCTAssertNotNil(BattyCLI.topology(), "the app stopped answering")

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.editorSheet(in: app).exists }, timeout: 10), "Escape did not dismiss the folder panel")
        XCTAssertEqual(element("project-editor.name", in: app).value as? String, "Existing Changed", "the edit was lost")
        XCTAssertEqual(ProjectFixture.names(in: storeFile), ["Existing"], "the edit was written to the store")
    }
}
