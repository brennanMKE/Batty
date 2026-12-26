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

    /// Between two steps the editor is closed.
    @MainActor
    private func sharedLaunch() -> SharedLaunch {
        SharedLaunch(self, isReady: { $0.sheets.count == 0 && !self.editorWindow(in: $0).exists }) {
            try self.launchApp(projects: [try self.existingProject()]).app
        }
    }

    /// Without a draft or a selection of an earlier step.
    @MainActor
    private func openFreshEditor(in app: XCUIApplication) {
        openEditorFromFileMenu(in: app)
        assertBrowseState(in: app)
        XCTAssertFalse(element("project-editor.list.row.new", in: app).exists, "the editor opened with a draft")
    }

    // MARK: - 5. Project Editor

    /// The last step changes the stored Project.
    @MainActor
    func testOpeningTheEditorDraftsAndSaving() throws {
        let shared = sharedLaunch()
        defer { shared.end() }
        shared.step("BrowseNewProjectButtonStartsADraft", browseNewProjectButtonStartsADraft)
        shared.step("CommandNInProjectsWindowStartsNewProjectNotASession", commandNInProjectsWindowStartsNewProjectNotASession)
        shared.step("FileMenuProjectsOpensTheEditorOnTheStoredProjects", fileMenuProjectsOpensTheEditorOnTheStoredProjects)
        shared.step("CommandSSavesAndEscapeLeavesTheEditorOpen", commandSSavesAndEscapeLeavesTheEditorOpen)
    }

    @MainActor
    private func fileMenuProjectsOpensTheEditorOnTheStoredProjects(_ app: XCUIApplication) throws {
        openFreshEditor(in: app)
        XCTAssertTrue(element("project-editor.list.row.Existing", in: app).waitForExistence(timeout: 5), "the editor does not list the stored Project")

        let windowMenu = openMenu("Window", in: app)
        XCTAssertTrue(
            windowMenu.menuItems.matching(NSPredicate(format: "title == %@", "Projects")).firstMatch.exists
                || menuTitles(windowMenu).contains("Projects"),
            "the Window menu does not list the open Project Editor: \(menuTitles(windowMenu))"
        )
        closeMenus(app)

        // The Projects menu starts a Project from the Session behind the editor. An empty new one has one Pane.
        closeEditor(in: app)
        let session = try XCTUnwrap(BattyCLI.topology()?.selectedSession)
        XCTAssertEqual(session.panes.count, 1, "the Session has more than one Pane already")
        BattyCLI.runExpectingSuccess(["pane", "split", "--view", "system-metrics", "--pane", session.focusedPaneID.uuidString])
        let save = menuItem("Save Session as Project", in: openMenu("Projects", in: app))
        XCTAssertTrue(save.waitForExistence(timeout: 5), "the Projects menu has no Save Session as Project")
        save.click()
        XCTAssertTrue(editorWindow(in: app).waitForExistence(timeout: 10), "Save Session as Project did not open the editor")
        XCTAssertTrue(element("project-editor.list.row.new", in: app).waitForExistence(timeout: 5), "Save Session as Project started no Project")
        XCTAssertTrue(paneCard(2, in: app).waitForExistence(timeout: 10), "the new Project does not have the Session's two Panes")
        closeEditorDiscarding(in: app)
    }

    @MainActor
    private func browseNewProjectButtonStartsADraft(_ app: XCUIApplication) throws {
        openFreshEditor(in: app)
        assertBrowseState(in: app)
        element("project-editor.browse.new-project", in: app).click()
        XCTAssertTrue(element("project-editor.list.row.new", in: app).waitForExistence(timeout: 5), "no Untitled row")
        XCTAssertTrue(element("project-editor.name", in: app).waitForExistence(timeout: 5), "the new draft's fields are not shown")
        closeEditorDiscarding(in: app)
    }

    @MainActor
    private func commandNInProjectsWindowStartsNewProjectNotASession(_ app: XCUIApplication) throws {
        let sessionCount = try XCTUnwrap(BattyCLI.topology()).sessions.count

        openFreshEditor(in: app)
        assertBrowseState(in: app)
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(element("project-editor.list.row.new", in: app).waitForExistence(timeout: 5), "Cmd-N did not start a New Project")
        XCTAssertEqual(BattyCLI.topology()?.sessions.count, sessionCount, "Cmd-N in the Projects window opened a Session")
        closeEditorDiscarding(in: app)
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
    private func commandSSavesAndEscapeLeavesTheEditorOpen(_ app: XCUIApplication) throws {
        openFreshEditor(in: app)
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

        let revert = element("project-editor.revert", in: app)
        XCTAssertTrue(waitFor({ !revert.isEnabled }, timeout: 5), "Revert is enabled without an edit")
        click("project-editor.color.teal", in: app)
        dismissBanners(in: app)
        let shared = element("project-editor.shared", in: app)
        XCTAssertFalse(isChecked(shared), "the Project was seeded local")
        shared.click()
        XCTAssertTrue(waitFor({ self.isChecked(shared) }, timeout: 5), "the click did not check Shared")
        XCTAssertTrue(waitFor({ revert.isEnabled }, timeout: 5), "an edit did not enable Revert")
        revert.click()
        XCTAssertTrue(waitFor({ !revert.isEnabled }, timeout: 5), "Revert did not take the edit back")
        XCTAssertTrue(waitFor({ !self.isChecked(shared) }, timeout: 5), "Revert left Shared checked")
        XCTAssertEqual(ProjectFixture.read(storeFile)?.first?["color"] as? Int, 0, "Revert wrote the edit to the store")

        shared.click()
        let save = element("project-editor.save", in: app)
        XCTAssertTrue(waitFor({ save.isEnabled }, timeout: 5), "checking Shared did not enable Save")
        save.click()
        XCTAssertTrue(waitFor({ ProjectFixture.read(self.storeFile)?.first?["isShared"] as? Bool == true }, timeout: 10), "Save did not write isShared")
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

        // Update takes the Session as it is now to the editor.
        closeEditor(in: app)
        let session = try XCTUnwrap(waitForSessions(named: "Board").first)
        BattyCLI.runExpectingSuccess(["pane", "split", "--view", "system-metrics", "--pane", try XCTUnwrap(session.panes.first).id.uuidString])
        row.rightClick()
        let update = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Update \u{201C}Board")).firstMatch
        XCTAssertTrue(update.waitForExistence(timeout: 5), "the Sidebar menu has no Update item")
        update.click()
        XCTAssertTrue(paneCard(2, in: app).waitForExistence(timeout: 10), "the update does not show the Session's new Pane")
        let save = element("project-editor.save", in: app)
        XCTAssertTrue(waitFor({ save.isEnabled }, timeout: 10), "the update can't be saved")
        save.click()
        XCTAssertTrue(waitFor({ !save.isEnabled }, timeout: 10), "the update was not saved")
        let stored = try XCTUnwrap(ProjectFixture.read(storeFile)?.first)
        let root = (stored["layout"] as? [String: Any])?["root"] as? [String: Any]
        XCTAssertEqual((root?["children"] as? [[String: Any]])?.count, 2, "the new Pane was not stored")
        XCTAssertEqual(stored["color"] as? Int, 4, "the update put the old color back")

        closeEditor(in: app)
        row.rightClick()
        let saveAsNew = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Save as New Project")).firstMatch
        XCTAssertTrue(saveAsNew.waitForExistence(timeout: 5), "the Sidebar menu has no Save as New Project")
        saveAsNew.click()
        XCTAssertTrue(element("project-editor.list.row.new", in: app).waitForExistence(timeout: 10), "Save as New Project did not start a new Project")
        XCTAssertEqual(ProjectFixture.names(in: storeFile), ["Board"], "the draft was stored before Save")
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
        XCTAssertTrue(isChecked(element("project-editor.run-commands", in: app)), "the captured draft starts with the run toggle off")
        let save = element("project-editor.save", in: app)
        XCTAssertTrue(waitFor({ save.isEnabled }, timeout: 10), "Save stayed disabled: \(element("project-editor.save-error", in: app).debugDescription)")
        save.click()
        XCTAssertTrue(waitFor({ ProjectFixture.names(in: self.storeFile) == [name] }, timeout: 10), "Save did not store \(name)")
        XCTAssertEqual(ProjectFixture.read(storeFile)?.first?["runStartupCommandsOnOpen"] as? Bool, true)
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
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeFile.path), "projects.json exists before the first Save")
    }

    // MARK: - Background

    /// The file is written before the editor is clean again, and a dirty one asks.
    @MainActor
    private func closeSavedEditor(in app: XCUIApplication) {
        let save = element("project-editor.save", in: app)
        XCTAssertTrue(waitFor({ !save.isEnabled }, timeout: 5), "Save is still enabled")
        closeEditor(in: app)
    }

    /// A Pane counts its Tabs' own backgrounds, and a Tab's Custom starts from the
    /// Project's, so the order is Pane, Tab and then Project.
    @MainActor
    func testBackgroundAndThemeRowsOpenTheirSheets() throws {
        let shared = sharedLaunch()
        defer { shared.end() }
        shared.step("PaneBackgroundRowOpensThePaneSheet", paneBackgroundRowOpensThePaneSheet)
        shared.step("TabBackgroundRowOpensTheSheetShowingFollowProject", tabBackgroundRowOpensTheSheetShowingFollowProject)
        shared.step("ThemeRowOpensTheSheetShowingFollow", themeRowOpensTheSheetShowingFollow)
        shared.step("BackgroundRowOpensTheSheetShowingFollow", backgroundRowOpensTheSheetShowingFollow)
    }

    @MainActor
    private func backgroundRowOpensTheSheetShowingFollow(_ app: XCUIApplication) throws {
        let support = storeFile.deletingLastPathComponent()
        _ = try BackgroundImageFixture.write(named: "Harbor-copy", in: support.appending(path: "BackgroundImages"))

        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Existing", in: app)
        click("project-editor.background.edit", in: app)
        let follow = app.buttons["project-background-sheet.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5), "the Background row did not open its sheet")
        XCTAssertEqual(follow.value as? String, "selected")

        app.buttons["project-background-sheet.custom"].click()
        app.buttons["project-background-sheet.choose-image"].click()
        let picker = element("background-images.picker.root", in: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "Choose… did not open the picker")
        let myImages = app.radioButtons["My Images"].firstMatch
        XCTAssertTrue(myImages.waitForExistence(timeout: 5), "no My Images tab")
        myImages.click()
        let image = element("background-images.cell.Harbor-copy", in: app)
        XCTAssertTrue(image.waitForExistence(timeout: 10), "no cell for the image")
        image.doubleClick()
        XCTAssertTrue(waitFor({ !picker.exists }, timeout: 10), "the picker stayed open")
        XCTAssertTrue(waitFor({ app.buttons["project-background-sheet.no-image"].isEnabled }, timeout: 10), "the pick did not set an image")
        let done = app.buttons["project-background-sheet.done"]
        XCTAssertTrue(waitFor({ done.isEnabled }, timeout: 10), "the image was never copied")
        done.click()
        click("project-editor.run-commands", in: app)
        click("project-editor.save", in: app)
        XCTAssertTrue(
            waitFor({
                let background = ProjectFixture.read(self.storeFile)?.first?["background"] as? [String: Any]
                return (background?["imagePath"] as? String)?.hasPrefix(support.appending(path: "ProjectBackgrounds").path) == true
            }, timeout: 10),
            "Save did not write the picked image, copied into ProjectBackgrounds"
        )
        XCTAssertEqual(ProjectFixture.read(storeFile)?.first?["runStartupCommandsOnOpen"] as? Bool, true, "the toggle did not reach the Project")
    }

    @MainActor
    private func tabBackgroundRowOpensTheSheetShowingFollowProject(_ app: XCUIApplication) throws {
        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Existing", in: app)
        click("project-editor.tab.1.background.edit", in: app)
        let follow = app.buttons["project-tab-background-sheet.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5), "the Tab's Background row did not open its sheet")
        XCTAssertEqual(follow.value as? String, "selected")

        app.buttons["project-tab-background-sheet.custom"].click()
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
        closeSavedEditor(in: app)
    }

    @MainActor
    private func paneBackgroundRowOpensThePaneSheet(_ app: XCUIApplication) throws {
        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Existing", in: app)
        click("project-editor.pane.background.edit", in: app)
        let follow = app.buttons["project-pane-background-sheet.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5), "the Pane's Background row did not open its sheet")
        XCTAssertEqual(follow.value as? String, "selected")
        XCTAssertTrue(app.staticTexts["project-pane-background-sheet.source"].waitForExistence(timeout: 5))
        app.buttons["project-pane-background-sheet.cancel"].click()
        closeEditor(in: app)
    }

    // MARK: - Theme

    @MainActor
    private func themeRowOpensTheSheetShowingFollow(_ app: XCUIApplication) throws {
        openEditorFromFileMenu(in: app)
        selectProjectInEditor(named: "Existing", in: app)
        click("project-editor.theme.edit", in: app)
        let follow = app.buttons["project-theme-sheet.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5), "the Theme row did not open its sheet")
        XCTAssertEqual(follow.value as? String, "selected")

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
        closeSavedEditor(in: app)
    }
}
