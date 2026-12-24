// ProjectsEditorTests.swift

import XCTest

/// The Project Editor and Save Session as Project (#0478, covering #0474 and
/// #0476).
nonisolated final class ProjectsEditorTests: ProjectsUITestCase {
    private func existingProject() throws -> [String: Any] {
        ProjectFixture.project(
            name: "Existing",
            root: try makeDirectory("existing-root"),
            layout: ProjectFixture.split("horizontal", [ProjectFixture.terminal(), ProjectFixture.terminal()]),
            preset: "horizontalSplit"
        )
    }

    // MARK: - 5. Project Editor

    @MainActor
    func testFileMenuProjectsOpensTheEditorOnTheStoredProjects() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        XCTAssertTrue(element("project-editor.list.row.Existing", in: app).waitForExistence(timeout: 5), "the editor does not list the stored Project")

        let windowMenu = openMenu("Window", in: app)
        XCTAssertTrue(
            windowMenu.menuItems.matching(NSPredicate(format: "title == %@", "Projects")).firstMatch.exists
                || menuTitles(windowMenu).contains("Projects"),
            "the Window menu does not list the open Project Editor: \(menuTitles(windowMenu))"
        )
        closeMenus(app)
    }

    private func secondProject() throws -> [String: Any] {
        ProjectFixture.project(
            name: "Second", root: try makeDirectory("second-root"), layout: ProjectFixture.terminal(), preset: "singlePane"
        )
    }

    @MainActor
    func testFileMenuProjectsSelectsTheCurrentSessionsProject() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openThroughPicker("Existing", in: app)
        XCTAssertNotNil(waitForSessions(named: "Existing").first, "the Project did not open")
        openEditorFromFileMenu(in: app)
        XCTAssertTrue(
            waitFor({ (self.element("project-editor.name", in: app).value as? String) == "Existing" }, timeout: 5),
            "the editor did not select the current Session's Project"
        )
        XCTAssertFalse(element("project-editor.browse", in: app).exists, "the editor opened in browse state")
    }

    @MainActor
    func testFileMenuProjectsOpensInBrowseStateForAPlainSession() throws {
        let (app, _) = try launchApp(projects: [try existingProject(), try secondProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        assertBrowseState(in: app)
        XCTAssertFalse(paneCard(1, in: app).exists, "the browse state shows a Project's layout")
        XCTAssertFalse(element("project-editor.name", in: app).exists, "the browse state shows a Project's fields")
        selectProjectInEditor(named: "Second", in: app)
        XCTAssertFalse(element("project-editor.browse", in: app).exists)
    }

    @MainActor
    func testBrowseNewProjectButtonStartsADraft() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        assertBrowseState(in: app)
        element("project-editor.browse.new-project", in: app).click()
        XCTAssertTrue(element("project-editor.list.row.new", in: app).waitForExistence(timeout: 5), "no Untitled row")
        XCTAssertTrue(element("project-editor.name", in: app).waitForExistence(timeout: 5), "the new draft's fields are not shown")
    }

    @MainActor
    func testCommandNInProjectsWindowStartsNewProjectNotASession() throws {
        let (app, initial) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }
        let sessionCount = try XCTUnwrap(initial).sessions.count

        openEditorFromFileMenu(in: app)
        assertBrowseState(in: app)
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(element("project-editor.list.row.new", in: app).waitForExistence(timeout: 5), "Cmd-N did not start a New Project")
        XCTAssertEqual(BattyCLI.topology()?.sessions.count, sessionCount, "Cmd-N in the Projects window opened a Session")
    }

    /// Closing the last content window quits Batty unless the editor holds
    /// unsaved edits, so the edit comes first; Cmd-N then asks about it.
    @MainActor
    func testCommandNInProjectsWindowWithNoContentWindowStartsNewProject() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        let contentIdentifier = app.windows.firstMatch.identifier
        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Existing", in: app)
        replaceText(in: "project-editor.name", with: "Existing Changed", app: app)

        let content = app.windows.matching(NSPredicate(format: "identifier == %@", contentIdentifier)).firstMatch
        XCTAssertTrue(content.exists, "no content window")
        let windowMenu = openMenu("Window", in: app)
        let contentItem = menuItem("Session 1", in: windowMenu)
        XCTAssertTrue(contentItem.waitForExistence(timeout: 5), "the Window menu does not list the content window: \(menuTitles(windowMenu))")
        contentItem.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitFor({ !content.exists }, timeout: 10), "the content window did not close")

        openEditorFromFileMenu(in: app)
        app.typeKey("n", modifierFlags: .command)
        let sheet = editorWindow(in: app).sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Cmd-N did not reach the editor with no content window")
        sheet.buttons["Discard Changes"].click()
        XCTAssertTrue(element("project-editor.list.row.new", in: app).waitForExistence(timeout: 5), "Cmd-N did not start a New Project")
        XCTAssertEqual(BattyCLI.topology()?.sessions.count, 0, "Cmd-N opened a Session")
    }

    @MainActor
    func testReopeningProjectsKeepsTheCurrentDraft() throws {
        let (app, _) = try launchApp(projects: [try existingProject(), try secondProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Second", in: app)
        replaceText(in: "project-editor.name", with: "Second Edited", app: app)
        openEditorFromFileMenu(in: app)
        XCTAssertFalse(app.sheets.firstMatch.waitForExistence(timeout: 1), "reopening asked about unsaved changes")
        XCTAssertEqual(element("project-editor.name", in: app).value as? String, "Second Edited")
    }

    @MainActor
    func testEditorCreatesAProjectAndOpenOpensIt() throws {
        let root = try makeDirectory("fresh-root")
        _ = try BattyCLI.makeGitRepository(in: root, named: "repo")
        _ = try makeDirectory("sub", in: root)
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        click("project-editor.new-project", in: app)
        replaceText(in: "project-editor.name", with: "Fresh Grid", app: app)
        replaceText(in: "project-editor.root", with: root.path, app: app)
        click("project-editor.layout.twoByTwoGrid", in: app)
        XCTAssertTrue(paneCard(4, in: app).waitForExistence(timeout: 5), "the 2x2 layout did not give four Pane cards")
        XCTAssertFalse(paneCard(5, in: app).exists)

        clickPaneCard(2, in: app)
        click("project-editor.kind.git-status", in: app)
        replaceText(in: "project-editor.repository", with: "repo", app: app)

        clickPaneCard(1, in: app)
        click("project-editor.add-tab", in: app)
        replaceText(in: "project-editor.tab.2.title", with: "Second", app: app)
        replaceText(in: "project-editor.tab.2.directory", with: "sub", app: app)

        let open = element("project-editor.open", in: app)
        XCTAssertFalse(open.isEnabled, "Open is enabled for a Project that is not saved yet")
        let save = element("project-editor.save", in: app)
        XCTAssertTrue(waitFor({ save.isEnabled }, timeout: 10), "Save stayed disabled for a valid Project: \(element("project-editor.save-error", in: app).debugDescription)")
        save.click()
        XCTAssertTrue(waitFor({ open.isEnabled }, timeout: 10), "Open stayed disabled after Save: \(element("project-editor.save-error", in: app).debugDescription)")
        open.click()

        let session = try XCTUnwrap(waitForSessions(named: "Fresh Grid").first)
        let topology = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.visiblePanes.count == 4 })
        let opened = try XCTUnwrap(topology.session(session.id))
        XCTAssertEqual(opened.panes.map(\.kind), ["terminal", "git-status", "terminal", "terminal"])
        XCTAssertEqual(opened.panes.map(\.tabIDs.count), [2, 0, 1, 1])
        XCTAssertTrue(BattyUITestHarness.tabChip(named: "Second", in: app).waitForExistence(timeout: 10), "no Tab chip titled Second")
        XCTAssertTrue(BattyUITestHarness.sessionRow(named: "Fresh Grid", in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(Set(ProjectFixture.names(in: storeFile)), ["Existing", "Fresh Grid"])

        // The second Tab opens in the folder the editor gave it.
        BattyUITestHarness.tabChip(named: "Second", in: app).click()
        let pwdFile = scratch.appending(path: "pwd-second")
        runInTerminal("pwd > \(BattyCLI.shellQuoted(pwdFile.path))", pane: opened.panes[0].id, app: app)
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: pwdFile.path, timeout: 30), "the second Tab's shell did not respond")
        XCTAssertTrue(
            waitFor({ BattyCLI.readTrimmed(pwdFile.path)?.hasSuffix("/sub") == true }, timeout: 10),
            "the second Tab did not open in sub: \(BattyCLI.readTrimmed(pwdFile.path) ?? "nil")"
        )
    }

    /// Escape is not bound in the editor window, so it can't lose edits;
    /// Command-S saves and leaves the window open.
    @MainActor
    func testCommandSSavesAndEscapeLeavesTheEditorOpen() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        click("project-editor.list.row.Existing", in: app)
        replaceText(in: "project-editor.name", with: "Existing Renamed", app: app)

        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(editorWindow(in: app).exists, "Escape closed the editor")
        XCTAssertEqual(element("project-editor.name", in: app).value as? String, "Existing Renamed", "Escape dropped the edit")
        XCTAssertEqual(ProjectFixture.names(in: storeFile), ["Existing"], "Escape wrote the edit to the store")

        app.typeKey("s", modifierFlags: .command)
        XCTAssertTrue(
            waitFor({ ProjectFixture.names(in: self.storeFile) == ["Existing Renamed"] }, timeout: 10),
            "Command-S did not save: \(element("project-editor.save-error", in: app).debugDescription)"
        )
        XCTAssertTrue(editorWindow(in: app).exists, "Command-S closed the editor")
    }

    /// Saving never needs the root folder to be on this Mac.
    @MainActor
    func testAProjectWhoseFolderIsMissingCanBeRenamed() throws {
        let gone = try makeDirectory("unplugged-root")
        let project = ProjectFixture.project(name: "Unplugged", root: gone, layout: ProjectFixture.terminal(), preset: "singlePane")
        try FileManager.default.removeItem(at: gone)
        let (app, _) = try launchApp(projects: [project])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        click("project-editor.list.row.Unplugged", in: app)
        replaceText(in: "project-editor.name", with: "Unplugged Renamed", app: app)
        click("project-editor.save", in: app)

        XCTAssertTrue(
            waitFor({ ProjectFixture.names(in: self.storeFile) == ["Unplugged Renamed"] }, timeout: 10),
            "Save did not save a Project whose folder is missing: \(element("project-editor.save-error", in: app).debugDescription)"
        )
        XCTAssertEqual(ProjectFixture.read(storeFile)?.first?["rootPath"] as? String, project["rootPath"] as? String)
    }

    @MainActor
    func testRevertLeavesTheStoredProjectUnchanged() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        click("project-editor.list.row.Existing", in: app)
        let revert = element("project-editor.revert", in: app)
        XCTAssertTrue(revert.waitForExistence(timeout: 5), "no Revert button in the editor footer")
        XCTAssertFalse(revert.isEnabled, "Revert is enabled before any edit")
        replaceText(in: "project-editor.name", with: "Existing Changed", app: app)
        XCTAssertTrue(waitFor({ revert.isEnabled }, timeout: 5), "an edit did not enable Revert")
        revert.click()

        XCTAssertTrue(
            waitFor({ (self.element("project-editor.name", in: app).value as? String) == "Existing" }, timeout: 5),
            "Revert did not restore the stored name"
        )
        XCTAssertTrue(editorWindow(in: app).exists, "Revert closed the editor")
        XCTAssertEqual(ProjectFixture.names(in: storeFile), ["Existing"], "Revert wrote the edit to the store")
        closeEditor(in: app)

        openThroughPicker("Existing", in: app)
        let session = try XCTUnwrap(waitForSessions(named: "Existing").first)
        XCTAssertEqual(try XCTUnwrap(BattyCLI.topology()).session(session.id)?.panes.count, 2, "the reopened Project lost its layout")
        XCTAssertTrue(BattyCLI.topology()?.sessions.contains { $0.name == "Existing Changed" } != true)
    }

    // MARK: - 6. Save Session as Project

    @MainActor
    func testSidebarEditProjectOpensTheEditorAndASavedColorRetintsTheRow() throws {
        let board = ProjectFixture.project(name: "Board", root: try makeDirectory("board-root"), layout: ProjectFixture.terminal(), preset: "singlePane", color: 0)
        let (app, initial) = try launchApp(projects: [board])
        defer { app.terminate() }
        let plain = try XCTUnwrap(initial?.selectedSession)

        let plainRow = BattyUITestHarness.sessionRow(named: plain.name, in: app)
        XCTAssertTrue(plainRow.waitForExistence(timeout: 10))
        plainRow.rightClick()
        XCTAssertTrue(app.menuItems["Close"].waitForExistence(timeout: 5), "the plain row's menu did not open")
        XCTAssertFalse(app.menuItems["menu.sidebar.editProject"].exists, "a plain Session's row offers Edit Project...")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])

        openThroughPicker("Board", in: app)
        waitForRowTint("Board", "blue", in: app)
        let row = BattyUITestHarness.sessionRow(named: "Board", in: app)
        row.rightClick()
        let editItem = app.menuItems["menu.sidebar.editProject"]
        XCTAssertTrue(editItem.waitForExistence(timeout: 5), "the Sidebar menu has no Edit Project...: \(app.menuItems.allElementsBoundByIndex.map(\.title))")
        editItem.click()

        XCTAssertTrue(editorWindow(in: app).waitForExistence(timeout: 10), "Edit Project did not open the editor")
        let name = element("project-editor.name", in: app)
        XCTAssertTrue(waitFor({ (name.value as? String) == "Board" }, timeout: 5), "the editor selected \(String(describing: name.value))")
        dismissBanners(in: app)
        click("project-editor.color.teal", in: app)
        click("project-editor.save", in: app)

        waitForRowTint("Board", "teal", in: app)
        XCTAssertTrue(waitFor({ (ProjectFixture.read(self.storeFile)?.first?["color"] as? Int) == 4 }, timeout: 5), "the stored color is not teal")
    }

    @MainActor
    func testSavingInTheQuestionBeforeAnUpdateKeepsTheSymbol() throws {
        let board = ProjectFixture.project(name: "Board", root: try makeDirectory("board-root"), layout: ProjectFixture.terminal(), preset: "singlePane", symbol: "terminal")
        let (app, _) = try launchApp(projects: [board])
        defer { app.terminate() }

        openThroughPicker("Board", in: app)
        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Board", in: app)
        dismissBanners(in: app)
        let symbol = element("project-editor.symbol", in: app)
        XCTAssertTrue(symbol.waitForExistence(timeout: 5))
        symbol.click()
        XCTAssertTrue(element("project-editor.symbol.chip", in: app).waitForExistence(timeout: 5), "the Symbol picker did not open")
        app.typeText("flame.circle.fill\n")
        XCTAssertTrue(waitFor({ (symbol.value as? String) == "flame.circle.fill" }, timeout: 5), "the Symbol button reads \(String(describing: symbol.value))")

        let windowMenu = openMenu("Window", in: app)
        let contentItem = menuItem("Board", in: windowMenu)
        XCTAssertTrue(contentItem.waitForExistence(timeout: 5), "the Window menu does not list the content window: \(menuTitles(windowMenu))")
        contentItem.click()
        BattyUITestHarness.sessionRow(named: "Board", in: app).rightClick()
        let update = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Update \u{201C}Board")).firstMatch
        XCTAssertTrue(update.waitForExistence(timeout: 5), "the Sidebar menu has no Update item")
        update.click()

        let sheet = editorWindow(in: app).sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Update with unsaved edits did not ask")
        sheet.buttons["Save"].click()
        XCTAssertTrue(waitFor({ (ProjectFixture.read(self.storeFile)?.first?["symbolName"] as? String) == "flame.circle.fill" }, timeout: 10), "Save in the question did not store the symbol")
        XCTAssertTrue(waitFor({ (symbol.value as? String) == "flame.circle.fill" }, timeout: 5), "the update shows \(String(describing: symbol.value))")

        let save = element("project-editor.save", in: app)
        XCTAssertTrue(waitFor({ save.isEnabled }, timeout: 10), "the update can't be saved")
        save.click()
        XCTAssertTrue(waitFor({ !save.isEnabled }, timeout: 10), "the update was not saved")
        XCTAssertEqual(ProjectFixture.read(storeFile)?.first?["symbolName"] as? String, "flame.circle.fill", "the update put the old symbol back")
    }

    /// The Tab is added with the CLI while the Session is open, which keeps its
    /// own Tabs and is then older than the Project.
    @MainActor
    func testUpdateFromAnOlderSessionKeepsATabAddedMeanwhile() throws {
        let board = ProjectFixture.project(name: "Board", root: try makeDirectory("board-root"), layout: ProjectFixture.terminal(), preset: "singlePane", symbol: "terminal")
        let (app, _) = try launchApp(projects: [board])
        defer { app.terminate() }
        openThroughPicker("Board", in: app)
        XCTAssertNotNil(BattyCLI.waitForTopology(timeout: 10) { $0.sessions.contains { $0.name == "Board" } }, "Board did not open")

        let layout = #"{"preset":"singlePane","panes":[{"kind":"terminal","tabs":[{},{"title":"server"}]}]}"#
        _ = BattyCLI.runExpectingSuccess(["project", "edit", "Board", "--layout-json", layout])
        BattyUITestHarness.sessionRow(named: "Board", in: app).rightClick()
        let update = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Update \u{201C}Board")).firstMatch
        XCTAssertTrue(update.waitForExistence(timeout: 5), "the Sidebar menu has no Update item")
        update.click()

        XCTAssertTrue(element("project-editor.changed", in: app).waitForExistence(timeout: 10), "the update doesn't say that the Project was changed")
        let save = element("project-editor.save", in: app)
        XCTAssertTrue(waitFor({ save.isEnabled }, timeout: 10), "the update can't be saved")
        save.click()
        XCTAssertTrue(waitFor({ !save.isEnabled }, timeout: 10), "the update was not saved")
        let root = (ProjectFixture.read(storeFile)?.first?["layout"] as? [String: Any])?["root"] as? [String: Any]
        let tabs = (root?["pane"] as? [String: Any])?["tabs"] as? [[String: Any]]
        XCTAssertEqual(tabs?.map { $0["title"] as? String }, [nil, "server"], "the update removed the Tab")
    }

    @MainActor
    private func openEditor(onNew name: String) throws -> XCUIApplication {
        let board = ProjectFixture.project(name: name, root: try makeDirectory("board-root"), layout: ProjectFixture.terminal(), preset: "singlePane", symbol: "terminal")
        let (app, _) = try launchApp(projects: [board])
        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: name, in: app)
        dismissBanners(in: app)
        return app
    }

    @MainActor
    func testAChangeFromTheCLIShowsInTheOpenEditor() throws {
        let app = try openEditor(onNew: "Board")
        defer { app.terminate() }
        let name = element("project-editor.name", in: app)

        _ = BattyCLI.runExpectingSuccess(["project", "edit", "Board", "--name", "From the CLI"])
        XCTAssertTrue(waitFor({ (name.value as? String) == "From the CLI" }, timeout: 10), "the editor shows \(String(describing: name.value))")
        XCTAssertFalse(element("project-editor.changed", in: app).exists, "an unedited Project shows the line above the header")
        XCTAssertFalse(element("project-editor.save", in: app).isEnabled, "the change from the CLI counts as an edit")

        click("project-editor.color.teal", in: app)
        _ = BattyCLI.runExpectingSuccess(["project", "edit", "From the CLI", "--name", "Again"])
        XCTAssertTrue(waitFor({ (name.value as? String) == "Again" }, timeout: 10))
        XCTAssertTrue(element("project-editor.changed", in: app).waitForExistence(timeout: 5), "an edited Project doesn't say that it was changed")
        click("project-editor.save", in: app)
        XCTAssertTrue(waitFor({ (ProjectFixture.read(self.storeFile)?.first?["color"] as? Int) == 4 }, timeout: 5))
        XCTAssertEqual(ProjectFixture.names(in: storeFile), ["Again"])
    }

    /// Also through the unsaved-changes question, whose Save leads to the
    /// second one.
    @MainActor
    func testChangingTheSameNameTwiceAsksBeforeSaving() throws {
        let app = try openEditor(onNew: "Board")
        defer { app.terminate() }
        replaceText(in: "project-editor.name", with: "Mine", app: app)
        _ = BattyCLI.runExpectingSuccess(["project", "edit", "Board", "--name", "Theirs"])
        XCTAssertTrue(element("project-editor.changed", in: app).waitForExistence(timeout: 10))

        let sheet = editorWindow(in: app).sheets.firstMatch
        click("project-editor.save", in: app)
        XCTAssertTrue(sheet.buttons["Keep Mine"].waitForExistence(timeout: 10), "Save did not ask")
        XCTAssertTrue(sheet.buttons["Use the Saved Ones"].exists)
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(waitFor({ !sheet.exists }, timeout: 10))
        XCTAssertEqual(ProjectFixture.names(in: storeFile), ["Theirs"], "Cancel saved")

        click("project-editor.new-project", in: app)
        XCTAssertTrue(sheet.buttons["Discard Changes"].waitForExistence(timeout: 10), "New Project did not ask")
        sheet.buttons["Save"].click()
        XCTAssertTrue(sheet.buttons["Keep Mine"].waitForExistence(timeout: 10), "Save in the first question did not lead to the second")
        sheet.buttons["Keep Mine"].click()
        XCTAssertTrue(waitFor({ ProjectFixture.names(in: self.storeFile) == ["Mine"] }, timeout: 10), "Keep Mine did not save")
        XCTAssertTrue(waitFor({ (self.element("project-editor.name", in: app).value as? String) != "Mine" }, timeout: 5), "New Project did not follow")
    }

    @MainActor
    func testSidebarSaveAsProjectRoundTripsTheSessionShape() throws {
        let (app, _) = try launchApp(script: [
            ["intent": "createSession", "name": "Built"],
            ["intent": "splitHorizontal"],
            ["intent": "createTab"],
            ["intent": "renameActiveTab", "to": "Build"],
            ["intent": "createPane", "kind": "system-metrics"],
        ])
        defer { app.terminate() }

        let built = try XCTUnwrap(BattyCLI.waitForTopology(timeout: 20) { $0.sessions.first { $0.name == "Built" }?.visiblePanes.count == 3 }?.sessions.first { $0.name == "Built" })
        // Panes open at equal sizes, so the drag makes sizes a restore can be told apart from.
        let terminals = built.panes.filter { $0.kind == "terminal" }
        let leftmost = try XCTUnwrap(terminals.min { BattyScreen.terminalPane($0.id, in: app).frame.minX < BattyScreen.terminalPane($1.id, in: app).frame.minX })
        let leftFrame = BattyScreen.terminalPane(leftmost.id, in: app).frame
        let window = app.windows.firstMatch
        let origin = window.coordinate(withNormalizedOffset: .zero)
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: x - window.frame.minX, dy: y - window.frame.minY))
        }
        point(leftFrame.maxX + 3, leftFrame.midY).press(forDuration: 0.05, thenDragTo: point(leftFrame.maxX + 63, leftFrame.midY))

        func spread(_ topology: CLITopology) -> CGFloat {
            let widths = topology.session(built.id)?.panes.compactMap { $0.frame?.width } ?? []
            return (widths.max() ?? 0) - (widths.min() ?? 0)
        }
        let unequal = try XCTUnwrap(
            BattyCLI.waitForTopology(includeDimensions: true) { spread($0) > 40 },
            "dragging the divider did not make the Panes unequal (equal sizing would prove nothing)"
        )
        let before = try XCTUnwrap(unequal.session(built.id))
        let kinds = before.panes.map(\.kind)
        let beforeWidths = before.panes.map { $0.frame?.width }
        let tabCounts = before.panes.map(\.tabIDs.count)
        XCTAssertEqual(kinds.filter { $0 == "system-metrics" }.count, 1)
        XCTAssertEqual(tabCounts.filter { $0 == 2 }.count, 1, "exactly one Pane has the added Tab: \(tabCounts)")

        let row = BattyUITestHarness.sessionRow(named: "Built", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.rightClick()
        let saveItem = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Save as Project")).firstMatch
        XCTAssertTrue(saveItem.waitForExistence(timeout: 5), "the Sidebar menu has no Save as Project...: \(app.menuItems.allElementsBoundByIndex.map(\.title))")
        saveItem.click()

        XCTAssertTrue(editorWindow(in: app).waitForExistence(timeout: 10), "Save as Project did not open the editor")
        XCTAssertTrue(paneCard(3, in: app).waitForExistence(timeout: 5), "the draft does not have the Session's three Panes")
        XCTAssertFalse(paneCard(4, in: app).exists)
        XCTAssertTrue((ProjectFixture.read(storeFile) ?? []).isEmpty, "the draft was stored before Save")

        let name = try XCTUnwrap(element("project-editor.name", in: app).value as? String)
        XCTAssertFalse(name.isEmpty)
        let save = element("project-editor.save", in: app)
        XCTAssertTrue(waitFor({ save.isEnabled }, timeout: 10), "Save stayed disabled: \(element("project-editor.save-error", in: app).debugDescription)")
        save.click()
        XCTAssertTrue(waitFor({ ProjectFixture.names(in: self.storeFile) == [name] }, timeout: 10), "Save did not store \(name)")
        closeEditor(in: app)

        closeSession(built.id)
        openThroughPicker(name, in: app)
        let reopened = try XCTUnwrap(waitForSessions(named: name).first)
        let after = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(reopened.id)?.visiblePanes.count == 3 })
        let afterSession = try XCTUnwrap(after.session(reopened.id))
        XCTAssertEqual(afterSession.panes.map(\.kind), kinds, "Pane kinds differ after the round trip")
        XCTAssertEqual(afterSession.panes.map(\.tabIDs.count), tabCounts, "Tab counts differ after the round trip")
        XCTAssertTrue(BattyUITestHarness.tabChip(named: "Build", in: app).waitForExistence(timeout: 10), "the renamed Tab lost its title")

        func matchesBefore(_ widths: [CGFloat?]) -> Bool {
            widths.count == beforeWidths.count && zip(widths, beforeWidths).allSatisfy { a, b in
                switch (a, b) {
                case (nil, nil): true
                case let (a?, b?): abs(a - b) <= 8
                default: false
                }
            }
        }
        let restored = BattyCLI.waitForTopology(timeout: 20, includeDimensions: true) { topology in
            matchesBefore(topology.session(reopened.id)?.panes.map { $0.frame?.width } ?? [])
        }
        let lastWidths = BattyCLI.waitForTopology(includeDimensions: true) { _ in true }?.session(reopened.id)?.panes.map { $0.frame?.width }
        let sized = try XCTUnwrap(restored, "the reopened Project did not restore the Split sizes captured before saving: before \(beforeWidths), after \(String(describing: lastWidths))")
        let reopenedWidths = sized.session(reopened.id)?.panes.compactMap { $0.frame?.width } ?? []
        XCTAssertGreaterThan((reopenedWidths.max() ?? 0) - (reopenedWidths.min() ?? 0), 20, "the reopened Panes are equal; sizes were not restored")
        XCTAssertEqual(sized.session(reopened.id)?.panes.count, 3)
    }

    @MainActor
    func testCommandsOffHintTracksTheToggleWhenCommandsExist() throws {
        let withCommand = ProjectFixture.project(
            name: "Commanded",
            root: try makeDirectory("commanded-root"),
            layout: ProjectFixture.terminal([ProjectFixture.tab(command: "claude")]),
            runStartupCommands: false
        )
        let withoutCommand = ProjectFixture.project(
            name: "Bare",
            root: try makeDirectory("bare-root"),
            layout: ProjectFixture.terminal(),
            runStartupCommands: false
        )
        let (app, _) = try launchApp(projects: [withCommand, withoutCommand])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        let hint = element("project-editor.commands-off-hint", in: app)

        click("project-editor.list.row.Commanded", in: app)
        XCTAssertTrue(hint.waitForExistence(timeout: 5), "commands with the toggle off show no hint")
        click("project-editor.run-commands", in: app)
        XCTAssertTrue(waitFor({ !hint.exists }, timeout: 5), "the hint stayed after the toggle was turned on")
        click("project-editor.run-commands", in: app)
        XCTAssertTrue(hint.waitForExistence(timeout: 5), "the hint did not return when the toggle went off again")

        click("project-editor.list.row.Bare", in: app)
        XCTAssertTrue(element("project-editor.run-commands", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(waitFor({ !hint.exists }, timeout: 5), "a Project with no commands shows the hint")
    }

    @MainActor
    func testFooterStaysInsideTheWindowWithACustomLayout() throws {
        let custom = ProjectFixture.project(
            name: "Custom",
            root: try makeDirectory("custom-root"),
            layout: ProjectFixture.terminal(),
            runStartupCommands: false
        )
        let (app, _) = try launchApp(projects: [custom])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        click("project-editor.list.row.Custom", in: app)
        XCTAssertTrue(element("project-editor.layout.custom", in: app).waitForExistence(timeout: 5))

        var window = app.windows["project-editor"]
        if !window.exists {
            window = app.windows.containing(.any, identifier: "project-editor.save").firstMatch
        }
        XCTAssertTrue(window.waitForExistence(timeout: 5), "no Project Editor window")
        let windowFrame = window.frame
        for id in ["project-editor.run-commands", "project-editor.open", "project-editor.revert", "project-editor.save"] {
            let frame = element(id, in: app).frame
            XCTAssertTrue(windowFrame.contains(frame), "\(id) at \(frame) is outside the window \(windowFrame)")
        }
    }

    @MainActor
    func testSavedSessionProjectHasTheRunToggleOn() throws {
        let (app, _) = try launchApp(script: [["intent": "createSession", "name": "Toggled"]])
        defer { app.terminate() }

        let row = BattyUITestHarness.sessionRow(named: "Toggled", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.rightClick()
        let saveItem = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Save as Project")).firstMatch
        XCTAssertTrue(saveItem.waitForExistence(timeout: 5))
        saveItem.click()

        XCTAssertTrue(editorWindow(in: app).waitForExistence(timeout: 10))
        let toggle = element("project-editor.run-commands", in: app)
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertTrue(isChecked(toggle), "the captured draft starts with the run toggle off")
        let save = element("project-editor.save", in: app)
        XCTAssertTrue(waitFor({ save.isEnabled }, timeout: 10))
        save.click()
        XCTAssertTrue(waitFor({ (ProjectFixture.read(self.storeFile) ?? []).count == 1 }, timeout: 10))
        let stored = try XCTUnwrap(ProjectFixture.read(storeFile)?.first)
        XCTAssertEqual(stored["runStartupCommandsOnOpen"] as? Bool, true)
    }

    /// The root starts as the first Tab's folder, which leaves the second Tab
    /// outside until the folder above is typed.
    @MainActor
    func testTypingAHigherRootKeepsTheTabFolders() throws {
        let root = try makeDirectory("folders-root")
        for name in ["api", "web"] { _ = try makeDirectory(name, in: root) }
        let tabs = ["api", "web"].map { ProjectFixture.tab(directory: $0) }
        let project = ProjectFixture.project(name: "Folders", root: root, layout: ProjectFixture.terminal(tabs), preset: "singlePane")
        let (app, _) = try launchApp(projects: [project])
        defer { app.terminate() }

        openThroughPicker("Folders", in: app)
        XCTAssertNotNil(BattyCLI.waitForTopology(timeout: 10) { $0.sessions.contains { $0.name == "Folders" } }, "Folders did not open")
        BattyUITestHarness.sessionRow(named: "Folders", in: app).rightClick()
        let saveItem = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Save as New Project")).firstMatch
        XCTAssertTrue(saveItem.waitForExistence(timeout: 5), "the Sidebar menu has no Save as New Project")
        saveItem.click()

        XCTAssertTrue(editorWindow(in: app).waitForExistence(timeout: 10))
        let warning = element("project-editor.tab.2.directory.warning", in: app)
        XCTAssertTrue(warning.waitForExistence(timeout: 5), "the Tab outside the root has no warning")
        replaceText(in: "project-editor.root", with: root.path, app: app)
        for (number, folder) in [(1, "api"), (2, "web")] {
            let field = element("project-editor.tab.\(number).directory", in: app)
            XCTAssertTrue(waitFor({ (field.value as? String) == folder }, timeout: 5), "Tab \(number) is in \(String(describing: field.value))")
        }
        XCTAssertFalse(warning.exists, "the warning stayed although the folder fits now")
    }

    // MARK: - 7. Command Palette

    @MainActor
    func testCommandPaletteSaveSessionAsProjectOpensTheEditor() throws {
        let (app, _) = try launchApp()
        defer { app.terminate() }

        _ = openCommandPalette(in: app)
        app.typeText("Save Session as Project")
        let row = app.staticTexts["Save Session as Project\u{2026}"]
        XCTAssertTrue(row.waitForExistence(timeout: 5), "the palette has no Save Session as Project... row")
        row.click()
        XCTAssertTrue(editorWindow(in: app).waitForExistence(timeout: 10), "the palette row did not open the editor")
        XCTAssertTrue(element("project-editor.name", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue((ProjectFixture.read(storeFile) ?? []).isEmpty, "the draft was stored before Save")
    }

    // MARK: - Background

    @MainActor
    func testBackgroundRowOpensTheSheetShowingFollow() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Existing", in: app)
        click("project-editor.background.edit", in: app)
        let follow = app.buttons["project-background-sheet.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5), "the Background row did not open its sheet")
        XCTAssertEqual(follow.value as? String, "selected")
        app.buttons["project-background-sheet.cancel"].click()
    }

    @MainActor
    func testCustomBackgroundIsWrittenToTheProject() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Existing", in: app)
        click("project-editor.background.edit", in: app)
        let custom = app.buttons["project-background-sheet.custom"]
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        custom.click()
        app.buttons["project-background-sheet.done"].click()
        click("project-editor.save", in: app)

        XCTAssertTrue(
            waitFor({ ProjectFixture.read(self.storeFile)?.first?["background"] != nil }, timeout: 10),
            "Save did not write the Project's background"
        )
    }

    @MainActor
    func testTabBackgroundRowOpensTheSheetShowingFollowProject() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Existing", in: app)
        click("project-editor.tab.1.background.edit", in: app)
        let follow = app.buttons["project-tab-background-sheet.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5), "the Tab's Background row did not open its sheet")
        XCTAssertEqual(follow.value as? String, "selected")
        app.buttons["project-tab-background-sheet.cancel"].click()
    }

    @MainActor
    func testPaneBackgroundRowOpensThePaneSheet() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Existing", in: app)
        click("project-editor.pane.background.edit", in: app)
        let follow = app.buttons["project-pane-background-sheet.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5), "the Pane's Background row did not open its sheet")
        XCTAssertEqual(follow.value as? String, "selected")
        XCTAssertTrue(app.staticTexts["project-pane-background-sheet.source"].waitForExistence(timeout: 5))
        app.buttons["project-pane-background-sheet.cancel"].click()
    }

    @MainActor
    func testCustomTabBackgroundIsWrittenToTheProject() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Existing", in: app)
        click("project-editor.tab.1.background.edit", in: app)
        let custom = app.buttons["project-tab-background-sheet.custom"]
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        custom.click()
        app.buttons["project-tab-background-sheet.done"].click()
        click("project-editor.save", in: app)

        XCTAssertTrue(
            waitFor({
                let layout = ProjectFixture.read(self.storeFile)?.first?["layout"] as? [String: Any]
                let root = layout?["root"] as? [String: Any]
                guard let children = root?["children"] as? [[String: Any]], children.count == 2,
                      let pane0 = children[0]["pane"] as? [String: Any],
                      let pane1 = children[1]["pane"] as? [String: Any],
                      let tab0 = (pane0["tabs"] as? [[String: Any]])?.first,
                      let otherTab = (pane1["tabs"] as? [[String: Any]])?.first,
                      let background = tab0["background"] as? [String: Any]
                else { return false }
                return (background["terminalOpacity"] as? NSNumber)?.doubleValue == 1
                    && background["fit"] as? String == "cover"
                    && background["imagePath"] == nil
                    && pane0["background"] == nil
                    && otherTab["background"] == nil
            }, timeout: 10),
            "Save did not write the Tab's background"
        )
    }

    // MARK: - Theme

    @MainActor
    func testThemeRowOpensTheSheetShowingFollow() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Existing", in: app)
        click("project-editor.theme.edit", in: app)
        let follow = app.buttons["project-theme-sheet.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5), "the Theme row did not open its sheet")
        XCTAssertEqual(follow.value as? String, "selected")
        app.buttons["project-theme-sheet.cancel"].click()
    }

    @MainActor
    func testDarkThemeIsWrittenToTheProject() throws {
        let (app, _) = try launchApp(projects: [try existingProject()])
        defer { app.terminate() }

        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Existing", in: app)
        click("project-editor.theme.edit", in: app)
        let slot = app.radioButtons["Dark"]
        XCTAssertTrue(slot.waitForExistence(timeout: 5), "the Theme sheet has no Dark slot")
        slot.click()
        // The cards sit in a LazyVGrid sorted by name, so TokyoNight is not
        // created until the filter narrows the list.
        let filter = app.descendants(matching: .any)["project-theme-sheet.filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 5), "the Theme sheet has no filter")
        filter.click()
        filter.typeText("TokyoNight")
        let card = app.descendants(matching: .any)["project-theme-sheet.card.TokyoNight"]
        XCTAssertTrue(card.waitForExistence(timeout: 5), "filtering did not show the TokyoNight card")
        XCTAssertTrue(waitFor({ card.isHittable }, timeout: 5), "the TokyoNight card is not hittable")
        card.click()
        app.buttons["project-theme-sheet.done"].click()
        click("project-editor.save", in: app)

        XCTAssertTrue(
            waitFor({
                let theme = ProjectFixture.read(self.storeFile)?.first?["theme"] as? [String: Any]
                return theme?["dark"] as? String == "TokyoNight" && theme?["light"] == nil
            }, timeout: 10),
            "Save did not write the Project's Dark Theme alone"
        )
    }
}
