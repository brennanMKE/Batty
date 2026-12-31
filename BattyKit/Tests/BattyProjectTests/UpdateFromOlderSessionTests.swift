// UpdateFromOlderSessionTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

/// Update Project from a Session that is older than a change to its Project
/// (#1173): what only one side changed is kept, and a conflict is asked about.
@MainActor
struct UpdateFromOlderSessionTests {
    @MainActor
    private struct World {
        let fixture: ProjectBackgroundFixture
        let store: AppStateStore
        let backend: LocalOnlyProjectSyncBackend
        let id: UUID
        let session: SessionRuntime

        var tabs: [TabRuntime] { session.tree.allPanes.flatMap(\.tabs) }
        var firstPane: PaneRuntime { session.tree.root.firstLeafPane }

        func stored() throws -> Project { try #require(store.projectStore.project(id: id)) }

        /// A change saved on another Mac. `applying` false is one that was
        /// merged while no Session was there to receive it.
        func receive(applying: Bool = true, _ change: (inout Project) -> Void) throws {
            let before = try stored()
            var after = before
            change(&after)
            var record = after.syncRecord(home: NSHomeDirectory())
            record.modifiedAt = max(before.modifiedAt ?? .distantPast, Date()).addingTimeInterval(60)
            backend.receive([id: .record(record)])
            let apply = store.projectStore.onRemoteMerge
            if !applying { store.projectStore.onRemoteMerge = nil }
            store.projectStore.mergeRemote()
            store.projectStore.onRemoteMerge = apply
            #expect(try stored().layout == ProjectDraft.normalized(after).layout, "the change merged")
        }

        func editor(selecting: UUID? = nil) -> ProjectEditorViewModel {
            let model = ProjectEditorViewModel(
                store: store.projectStore, initialSelection: selecting, folders: .allPresent(), backgrounds: store.projectBackgrounds)
            ProjectEditorWindowController.connectSaves(of: model, to: store)
            return model
        }

        /// The editor as Update Project opens it.
        func update() -> ProjectEditorViewModel {
            let model = editor()
            model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .update(id), store: store)))
            return model
        }

        /// `cd` in a Tab's shell.
        func enter(_ folder: String, tab index: Int) {
            tabs[index].applyReportedWorkingDirectory(fixture.root.appendingPathComponent(folder).path)
        }

        func closeTab(_ index: Int) { firstPane.removeTab(id: firstPane.tabs[index].id) }

        func addTab(_ title: String, in folder: String? = nil) {
            let path = folder.map { fixture.root.appendingPathComponent($0).path } ?? fixture.root.path
            firstPane.tabs.append(TabRuntime(titleOverride: title, workingDirectory: path, hostBridgeFactory: .disabled))
        }
    }

    private static let build = ProjectTab(title: "build", workingDirectory: "api", startupCommand: "make")
    private static let shell = ProjectTab(title: "shell", workingDirectory: "web")
    private static let server = ProjectTab(title: "server", workingDirectory: "web", startupCommand: "npm start")
    private static let logs = ProjectTab(title: "logs")

    private static func layout(_ tabs: [ProjectTab], git: Bool = false) -> ProjectLayout {
        guard git else { return ProjectLayout(root: .pane(.terminal(tabs: tabs)), preset: .singlePane) }
        return ProjectLayout(
            root: .split(direction: .horizontal, children: [.pane(.terminal(tabs: tabs)), .pane(ProjectPane(kind: .gitStatus))]),
            preset: .horizontalSplit, splitFractions: [[0.7, 0.3]])
    }

    /// A Shared Project and its open Session.
    private func world(_ layout: ProjectLayout? = nil, change: (inout Project) -> Void = { _ in }) throws -> World {
        let fixture = try ProjectBackgroundFixture()
        for folder in ["api", "web"] {
            try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let store = fixture.appStore()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        store.projectSyncBackendFactory = { backend }
        var project = fixture.project(name: "Site", background: projectBackgroundValue(path: nil), layout: layout ?? Self.layout([Self.build, Self.shell]))
        project.symbol = .chip
        project.isShared = true
        project.theme = .both("Nord")
        change(&project)
        try store.projectStore.upsert(project)
        let session = try store.openProject(id: project.id, mode: .openNew, contentFactory: noContent).session
        return World(fixture: fixture, store: store, backend: backend, id: project.id, session: session)
    }

    private func tabs(_ project: Project?) -> [ProjectTab] { project?.layout.panes.flatMap(\.tabs) ?? [] }

    private func answer(_ model: ProjectEditorViewModel, _ choice: ProjectEditorConflictChoice) throws {
        model.resolveConflict(choice, for: try #require(model.pendingConflict))
    }

    // MARK: - Only one side changed something

    /// The issue's steps.
    @Test func anUpdateKeepsThePaneAndTabAddedOnTheOtherMac() throws {
        let w = try world()
        try w.receive { $0.layout = Self.layout([Self.build, Self.shell, Self.logs], git: true) }
        let model = w.update()
        #expect(tabs(model.draft?.makeProject()) == [Self.build, Self.shell, Self.logs])
        #expect(model.notice == .changedSinceOpened)
        let saved = try #require(model.save())
        #expect(model.pendingConflict == nil)
        #expect(saved.layout.panes.map(\.kind) == [.terminal, .gitStatus])
        #expect(tabs(saved) == [Self.build, Self.shell, Self.logs])
        #expect(saved.layout.splitFractions == [[0.7, 0.3]])
    }

    @Test func anUpdateKeepsWhatTheEditorAddedOnThisMac() throws {
        let w = try world()
        let editor = w.editor(selecting: w.id)
        editor.addTab()
        editor.setTabTitle(2, "server")
        #expect(editor.save() != nil)
        for _ in 0..<2 {
            #expect(try #require(w.update().save()).layout.panes[0].tabs.map(\.title) == ["build", "shell", "server"])
        }
    }

    @Test func aTitleHereAndATabThereAreBothKept() throws {
        let w = try world()
        w.tabs[1].titleOverride = "mine"
        try w.receive { $0.layout = Self.layout([Self.server, Self.build, Self.shell]) }
        let model = w.update()
        #expect(model.notice == .changedSinceOpened)
        let saved = try #require(model.save())
        #expect(tabs(saved) == [Self.server, Self.build, ProjectTab(title: "mine", workingDirectory: "web")])
        // The Session's title is saved now, so nothing is in conflict later.
        let again = w.update()
        #expect(again.openConflicts.isEmpty)
        #expect(tabs(try #require(again.save())) == tabs(saved))
    }

    @Test func aTabAddedHereIsSavedWithoutAQuestion() throws {
        let w = try world()
        w.addTab("extra", in: "api")
        let model = w.update()
        #expect(model.notice == nil)
        #expect(tabs(try #require(model.save())) == [Self.build, Self.shell, ProjectTab(title: "extra", workingDirectory: "api")])
    }

    /// The Session follows a changed command, which is no edit of its own.
    @Test func aTabAddedHereAndACommandThereAreBothKept() throws {
        let w = try world()
        w.addTab("extra", in: "api")
        var changed = Self.build
        changed.startupCommand = "make test"
        try w.receive { $0.layout = Self.layout([changed, Self.shell]) }
        #expect(w.tabs[0].projectStartupCommand == "make test", "test setup: the Session followed")
        let saved = try #require(w.update().save())
        #expect(tabs(saved) == [changed, Self.shell, ProjectTab(title: "extra", workingDirectory: "api")])
    }

    /// The Tabs are unsure then, and the Session forgets a command that the
    /// Project no longer has. That is no edit either.
    @Test func aTabRemovedThereStaysRemoved() throws {
        let w = try world()
        try w.receive { $0.layout = Self.layout([Self.shell]) }
        let model = w.update()
        #expect(model.openConflicts.isEmpty)
        #expect(tabs(try #require(model.save())) == [Self.shell])
    }

    @Test func untitledTabsThatLookAlikeFollowTheOtherMac() throws {
        let w = try world(Self.layout([ProjectTab(startupCommand: "a"), ProjectTab(startupCommand: "b")]))
        let theirs = [ProjectTab(startupCommand: "a"), ProjectTab(startupCommand: "b2")]
        try w.receive { $0.layout = Self.layout(theirs) }
        try w.receive { $0.layout = Self.layout(theirs + [Self.logs]) }
        let model = w.update()
        #expect(model.openConflicts.isEmpty)
        #expect(tabs(try #require(model.save())) == theirs + [Self.logs])
    }

    @Test func aSyncedNameColorOrBackgroundIsNoConflict() throws {
        for applying in [true, false] {
            let w = try world()
            let other = secondBackgroundValue(path: nil)
            try w.receive(applying: applying) {
                $0.name = "Theirs"
                $0.color = .orange
                $0.background = other
                $0.theme = .both("Dracula")
            }
            let model = w.update()
            #expect(model.openConflicts.isEmpty, "applying \(applying)")
            let saved = try #require(model.save())
            #expect(saved.name == "Theirs" && saved.color == .orange && saved.background == other && saved.theme == .both("Dracula"), "applying \(applying)")
        }
    }

    /// The Session shows what was synced, so changing it after that is the
    /// user's own edit of the newest value.
    @Test func aThemeChangedHereAfterASyncedOneIsSaved() throws {
        let w = try world()
        try w.receive { $0.theme = .both("Dracula") }
        #expect(w.session.themeOverride == .both("Dracula"))
        w.session.themeOverride = .both("Solarized Light")
        #expect(try #require(w.update().save()).theme == .both("Solarized Light"))
    }

    @Test func aSyncedMuteAndPaneListAreKept() throws {
        let w = try world()
        try w.receive {
            $0.notificationsMuted = true
            $0.paneListExpanded = true
        }
        #expect(!w.session.notificationsMuted && !w.session.isPaneListExpanded, "test setup: an open Session keeps its own")
        let saved = try #require(w.update().save())
        #expect(saved.notificationsMuted && saved.paneListExpanded)
    }

    @Test func aCustomColorSavedMeanwhileIsKept() throws {
        func paint(_ project: inout Project, _ hex: String) {
            let resolved = ProjectAppearance.resolve(color: project.color, customHex: hex)
            (project.color, project.customColorHex) = (resolved.color, resolved.customHex)
        }
        let w = try world { paint(&$0, "#1E90FF") }
        try w.receive(applying: false) { paint(&$0, "#D2691E") }
        let theirs = try w.stored()
        let model = w.update()
        #expect(model.openConflicts.isEmpty)
        let saved = try #require(model.save())
        #expect(saved.customColorHex == "#D2691E" && saved.color == theirs.color)
    }

    // MARK: - Both changed the layout

    private func bothChanged() throws -> World {
        let w = try world()
        w.closeTab(1)
        try w.receive { $0.layout = Self.layout([Self.build, Self.shell, Self.server, Self.logs], git: true) }
        return w
    }

    @Test func bothChangedTheStructureAsksAndStoresNothing() throws {
        let w = try bothChanged()
        let before = try w.stored()
        let model = w.update()
        #expect(model.notice == .conflictSinceOpened([.layout]))
        #expect(model.save() == nil)
        #expect(model.pendingConflict?.groups == [.layout])
        try answer(model, .cancel)
        #expect(try w.stored() == before)
        #expect(model.save() == nil)
        try answer(model, .keepMine)
        #expect(tabs(try w.stored()) == [Self.build])
        #expect(try w.stored().layout.paneCount == 1)
    }

    @Test func theQuestionNamesWhatWouldGo() throws {
        let w = try bothChanged()
        let model = w.update()
        model.save()
        let conflict = try #require(model.pendingConflict)
        #expect(conflict.source == .olderSession)
        #expect(conflict.lostCommands == ["npm start"])
        #expect(ProjectEditorViewModel.title(for: conflict) == "\u{201C}Site\u{201D} has changed since this Session was opened")
        let message = ProjectEditorViewModel.message(for: conflict)
        #expect(message.contains("Keep Mine removes 1 Pane (Git Status) and 3 Tabs from the saved Project: \u{201C}shell\u{201D}, \u{201C}server\u{201D}, \u{201C}logs\u{201D}."))
        #expect(message.contains("npm start"))
    }

    @Test func useTheSavedOnesKeepsAskingNextTime() throws {
        let w = try bothChanged()
        let theirs = try w.stored()
        let model = w.update()
        model.save()
        try answer(model, .useSaved)
        #expect(model.draft?.layout.paneCount == 2)
        #expect(try w.stored() == theirs, "nothing is saved by it")
        #expect(try #require(model.save()).layout.isSameDefinition(as: theirs.layout))
        #expect(w.session.projectBase?.project.layout.tabCount == 2)

        let again = w.update()
        #expect(again.save() == nil)
        #expect(again.pendingConflict?.groups == [.layout])
    }

    /// The Session followed the command, so the folder is the only edit.
    @Test func aFolderHereAndACommandTheSessionWasGivenAsksNothing() throws {
        let w = try world()
        var changed = Self.build
        changed.startupCommand = "make test"
        try w.receive { $0.layout = Self.layout([changed, Self.shell]) }
        w.enter("web", tab: 0)
        let model = w.update()
        #expect(model.openConflicts.isEmpty)
        let saved = try #require(model.save())
        #expect(tabs(saved) == [ProjectTab(title: "build", workingDirectory: "web", startupCommand: "make test"), Self.shell])
    }

    /// A command typed in the editor, then `cd` in that Tab. With two untitled
    /// Tabs in one folder nothing but the place tells them apart.
    @Test(arguments: [true, false])
    func aCommandAddedInTheEditorThenAnotherFolderAsksNothing(titled: Bool) throws {
        let w = try world(Self.layout(titled ? [Self.logs] : [ProjectTab(), ProjectTab()]))
        let editor = w.editor(selecting: w.id)
        editor.setTabCommand(0, "claude")
        #expect(editor.save() != nil)
        #expect(w.tabs[0].projectStartupCommand == "claude", "test setup: the Session followed")
        w.enter("web", tab: 0)
        let model = w.update()
        #expect(model.openConflicts.isEmpty)
        let saved = tabs(model.save())
        #expect(saved.map(\.workingDirectory) == (titled ? ["web"] : ["web", "."]))
        #expect(saved.map(\.startupCommand) == (titled ? ["claude"] : ["claude", nil]))
    }

    @Test func aCommandClearedThereStaysClearedInAnotherFolder() throws {
        let w = try world()
        var cleared = Self.build
        cleared.startupCommand = nil
        try w.receive { $0.layout = Self.layout([cleared, Self.shell]) }
        w.enter("web", tab: 0)
        w.addTab("extra", in: "api")
        let model = w.update()
        #expect(model.openConflicts.isEmpty)
        let saved = tabs(model.save())
        #expect(saved.map(\.title) == ["build", "shell", "extra"])
        #expect(saved[0] == ProjectTab(title: "build", workingDirectory: "web"))
        #expect(saved.allSatisfy { $0.startupCommand == nil })
    }

    /// The Session never got the other Mac's command. `change` is that command.
    private func folderHereCommandThere(_ change: String?) throws -> (World, ProjectTab) {
        let w = try world()
        w.enter("web", tab: 0)
        var changed = Self.build
        changed.startupCommand = change
        try w.receive(applying: false) { $0.layout = Self.layout([changed, Self.shell]) }
        return (w, changed)
    }

    @Test func aFolderHereAndACommandThereAsks() throws {
        let (w, changed) = try folderHereCommandThere("make test")
        let model = w.update()
        #expect(model.save() == nil)
        #expect(model.pendingConflict?.groups == [.tabFolderAndCommand(slot: 0, tab: 0)])
        #expect(model.pendingConflict?.lostCommands == ["make test"])
        try answer(model, .useSaved)
        #expect(tabs(model.draft?.makeProject()) == [changed, Self.shell])
        #expect(model.save() != nil)
        // The save gave the Session the command. Its folder is still its own edit.
        let next = w.update()
        #expect(next.openConflicts.isEmpty)
        #expect(tabs(next.draft?.makeProject())[0] == ProjectTab(title: "build", workingDirectory: "web", startupCommand: "make test"))
    }

    @Test func keepMineStoresTheTabAsCaptured() throws {
        let (w, _) = try folderHereCommandThere("make test")
        let model = w.update()
        #expect(model.save() == nil)
        try answer(model, .keepMine)
        #expect(tabs(try w.stored()) == [ProjectTab(title: "build", workingDirectory: "web", startupCommand: "make"), Self.shell])
    }

    /// The conflict follows its Tab to another place, which in the Session is
    /// another Tab.
    @Test func useTheSavedOnesAfterTheTabMovedStillAsksNextTime() throws {
        let (w, changed) = try folderHereCommandThere("make test")
        let model = w.update()
        #expect(model.openConflicts == [.tabFolderAndCommand(slot: 0, tab: 0)])
        try w.receive(applying: false) { $0.layout = Self.layout([Self.server, changed, Self.shell]) }
        #expect(model.openConflicts == [.tabFolderAndCommand(slot: 0, tab: 1)], "test setup: it moved")
        model.save()
        try answer(model, .useSaved)
        #expect(tabs(try #require(model.save())) == [Self.server, changed, Self.shell])
        #expect(tabs(w.session.projectBase?.project) == [Self.build, Self.shell])
        #expect(!w.update().openConflicts.isEmpty)
    }

    // MARK: - What the next Update compares with

    @Test func aTabAddedInTheEditorSurvivesTheNextUpdate() throws {
        let w = try world()
        let model = w.update()
        model.addTab()
        model.setTabTitle(2, "typed")
        model.setTabCommand(2, "htop")
        #expect(model.save() != nil)
        for _ in 0..<2 {
            #expect(tabs(try #require(w.update().save())) == [Self.build, Self.shell, ProjectTab(title: "typed", startupCommand: "htop")])
        }
    }

    @Test func aTitleGivenInTheEditorSurvivesTheNextUpdate() throws {
        let w = try world()
        let model = w.update()
        model.setTabTitle(1, "typed")
        #expect(model.save() != nil)
        #expect(tabs(try #require(w.update().save())).map(\.title) == ["build", "typed"])
    }

    @Test func aSecondUpdateComparesWithTheFirst() throws {
        let w = try world()
        w.addTab("extra", in: "api")
        #expect(w.update().save() != nil)
        #expect(w.session.projectBase?.project.layout.tabCount == 3)
        try w.receive { $0.layout = Self.layout([Self.build, Self.shell]) }
        let model = w.update()
        #expect(model.openConflicts.isEmpty, "the other Mac removed it, and the Session changed nothing since")
        #expect(tabs(try #require(model.save())) == [Self.build, Self.shell])
    }

    @Test func aSyncedChangeDoesNotMoveTheBase() throws {
        let w = try world()
        let before = try #require(w.session.projectBase?.project.layout)
        try w.receive { $0.layout = Self.layout([Self.build, Self.shell, Self.logs]) }
        #expect(w.session.projectBase?.project.layout == before)
    }

    /// Only the layout is saved by the CLI, so the Session's Theme is still
    /// one the next Update saves.
    @Test func aCLIEditLeavesTheRestToTheNextUpdate() async throws {
        let w = try world()
        w.session.themeOverride = .both("Dracula")
        w.addTab("extra", in: "api")
        guard case .success = await w.store.editProjectForXPC(ProjectWriteRequest(target: "Site", layout: .fromSession(w.session.id))) else {
            Issue.record("refused"); return
        }
        #expect(try w.stored().theme == .both("Nord"))
        #expect(try #require(w.update().save()).theme == .both("Dracula"))
    }

    // MARK: - What isn't an edit

    private func resize(_ session: SessionRuntime, to ratio: Double) {
        if case .split(let id, _, _, _, _) = session.tree.root { session.tree.updateRatio(forSplitID: id, to: ratio) }
    }

    @Test func sizesMovedByTheWindowAreNoEdit() throws {
        for (ratio, expected) in [(0.685, [[0.4, 0.6]]), (0.55, [[0.55, 0.45]])] {
            let w = try world(Self.layout([Self.build], git: true))
            resize(w.session, to: ratio)
            try w.receive { $0.layout.splitFractions = [[0.4, 0.6]] }
            let model = w.update()
            #expect(model.openConflicts.isEmpty)
            #expect(try #require(model.save()).layout.splitFractions == expected)
        }
    }

    /// Nothing else changed, so the user's own small change is saved.
    @Test func aSmallResizeAloneIsStillSaved() throws {
        let w = try world(Self.layout([Self.build], git: true))
        resize(w.session, to: 0.69)
        #expect(try #require(w.update().save()).layout.splitFractions == [[0.69, 0.31]])
    }

    @Test func aFolderThatCouldNotBeMeasuredIsNoEdit() throws {
        let w = try world()
        w.tabs[0].applyReportedWorkingDirectory("/opt/elsewhere")
        var moved = Self.build
        moved.workingDirectory = "web/app"
        try w.receive { $0.layout = Self.layout([moved, Self.shell]) }
        let model = w.update()
        #expect(model.openConflicts.isEmpty)
        #expect(model.draft?.captureNotes[.tabDirectory(slot: 0, tab: 0)] == nil)
        #expect(tabs(try #require(model.save())) == [moved, Self.shell])
    }

    @Test func aOneOffServerIsNotPartOfTheBase() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let stored = try #require(f.store.projectStore.project(id: f.project.id))
        let oneOff = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "~/one-off")
        let session = try f.store.openProject(id: stored.id, onServer: oneOff).session
        #expect(session.remoteOverride == oneOff)
        #expect(session.projectBase?.project.rootPath == stored.rootPath)
        #expect(session.projectBase?.project.remote == nil && session.projectBase?.formerRemote == nil)
    }

    @Test func linkingToAnotherProjectReplacesTheBase() throws {
        let w = try world()
        let model = w.editor()
        model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: w.session, destination: .newProject, store: w.store)))
        model.setName("Copy")
        let saved = try #require(model.save())
        #expect(saved.id != w.id && w.session.projectID == saved.id)
        #expect(w.session.projectBase?.project.id == saved.id)
        #expect(w.session.projectBase?.project.name == "Copy")
        w.session.unlinkProject()
        #expect(w.session.projectBase == nil)
    }

    // MARK: - Without a base

    @Test func withoutABaseALossAsks() throws {
        let w = try world()
        try w.receive { $0.layout = Self.layout([Self.build, Self.shell, Self.logs]) }
        w.session.projectBase = nil
        let model = w.update()
        #expect(model.notice == .unknownSession)
        #expect(model.save() == nil)
        let conflict = try #require(model.pendingConflict)
        #expect(conflict.source == .unknownSession)
        #expect(ProjectEditorViewModel.message(for: conflict).contains("Batty can\u{2019}t tell whether this Session or the saved Project is newer."))
        #expect(conflict.layoutLoss.tabs == ["logs"])
        try answer(model, .keepMine)
        #expect(tabs(try w.stored()) == [Self.build, Self.shell])
        #expect(w.session.projectBase != nil, "the next Update can tell")
    }

    @Test func withoutABaseAnEqualStructureSavesAsBefore() throws {
        let w = try world()
        w.tabs[1].titleOverride = "mine"
        w.session.projectBase = nil
        let model = w.update()
        #expect(model.notice == nil)
        #expect(tabs(try #require(model.save())).map(\.title) == ["build", "mine"])
    }

    // MARK: - Panes over a relaunch (#1223)

    private static func layout(with pane: ProjectPane) -> ProjectLayout {
        ProjectLayout(root: .split(direction: .horizontal, children: [.pane(.terminal(tabs: [build, shell])), .pane(pane)]),
                      preset: .horizontalSplit, splitFractions: [[0.7, 0.3]])
    }

    private func unknownPane() throws -> ProjectPane {
        var pane = try #require(try UnknownPaneKindFixture.layout().panes.last)
        pane.isHidden = false
        return pane
    }

    private func bytes(_ pane: ProjectPane?) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(try #require(pane))
    }

    private func restored(_ w: World) throws -> World {
        let (store, session) = try relaunch(w)
        return World(fixture: w.fixture, store: store, backend: w.backend, id: w.id, session: session)
    }

    @Test func updateAfterARelaunchKeepsAnUnknownPane() throws {
        let pane = try unknownPane()
        let w = try restored(world(Self.layout(with: pane)))
        let before = try w.stored()
        w.tabs[1].titleOverride = "mine"
        let saved = try #require(w.update().save())
        #expect(tabs(saved).map(\.title) == ["build", "mine"])
        #expect(try bytes(saved.layout.panes.last) == bytes(before.layout.panes.last))
        #expect(saved.layout.splitFractions == [[0.7, 0.3]])
    }

    @Test func aPaneThatWasNotRestoredCausesNoQuestion() throws {
        let pane = try unknownPane()
        let w = try world(Self.layout(with: pane))
        try w.receive(applying: false) {
            $0.layout = ProjectLayout(root: .split(direction: .horizontal, children: [.pane(.terminal(tabs: [Self.build, Self.shell, Self.logs])), .pane(pane)]),
                                      preset: .horizontalSplit, splitFractions: [[0.7, 0.3]])
        }
        let model = try restored(w).update()
        #expect(model.openConflicts.isEmpty)
        let saved = try #require(model.save())
        #expect(tabs(saved) == [Self.build, Self.shell, Self.logs])
        #expect(saved.layout.panes.map(\.kind) == [.terminal, .unavailable])
    }

    @Test func closingARestoredPlaceholderRemovesItFromTheProject() throws {
        let w = try restored(world(Self.layout(with: unknownPane())))
        let placeholder = try #require(w.session.tree.allPanes.last)
        #expect(placeholder.kind == .unavailable)
        #expect(!w.session.tree.removePane(id: placeholder.id), "the tree isn't empty")
        let model = w.update()
        #expect(model.openConflicts.isEmpty)
        #expect(try #require(model.save()).layout.panes.map(\.kind) == [.terminal])
    }

    /// Restored by hand, without the live content: that would ask `lms`.
    @Test func updateAfterARelaunchKeepsTheLMStudioDashboard() throws {
        let w = try world(Self.layout(with: ProjectPane(kind: .lmStudioDashboard)))
        let snapshot = try #require(HostLayoutSnapshot.decode(try HostLayoutSnapshot.capture(windows: w.store.windows) { _ in nil }.encoded()))
        let stored = try #require(snapshot.restorable.flatMap(\.sessions).first { $0.id == w.session.id })
        let session = try #require(HostLayoutRestorer.makeSession(stored, makeViewContent: { _, _ in nil }) { stored, _ in
            TabRuntime(id: stored.id, titleOverride: stored.titleOverride, workingDirectory: stored.workingDirectory, hostBridgeFactory: .disabled)
        })
        session.setProjectBase(w.session.projectBase?.project)
        let store = AppStateStore(
            sessions: [session], nameCache: SessionNameCache(fileURL: nil, debounce: .zero), preferences: w.fixture.testDefaults.defaults,
            projectsFileURL: w.fixture.projectsFile, backgroundGate: .acceptingEveryImage(defaults: w.fixture.testDefaults.defaults))
        store.projectBackgrounds = w.fixture.library
        let after = World(fixture: w.fixture, store: store, backend: w.backend, id: w.id, session: session)
        after.tabs[1].titleOverride = "mine"
        let saved = try #require(after.update().save())
        #expect(tabs(saved).map(\.title) == ["build", "mine"])
        #expect(saved.layout.panes.map(\.kind) == [.terminal, .lmStudioDashboard])
    }

    // MARK: - Tabs held back while Remote Terminals was off (#1223)

    /// `w` after a relaunch with Remote Terminals off, where the Tabs from
    /// `first` on were on a server.
    private func relaunchHoldingTabs(_ w: World, from first: Int = 1) throws -> World {
        var snapshot = HostLayoutSnapshot.capture(windows: w.store.windows) { _ in nil }
        #expect(snapshot.windowsWithViews == nil, "test setup: terminals only")
        var full = snapshot.windows
        func edit(_ windows: inout [HostLayoutSnapshot.Window], _ change: (inout HostLayoutSnapshot.Pane) -> Void) throws {
            let index = try #require(windows[0].sessions.firstIndex { $0.id == w.session.id })
            windows[0].sessions[index].layout.updatePane(id: w.firstPane.id, change)
        }
        try edit(&full) { pane in
            for index in pane.tabs.indices where index >= first {
                pane.tabs[index].workingDirectory = nil
                pane.tabs[index].remote = HostLayoutSnapshot.RemoteTab(serverPin: "aa11bb22", terminalID: "t\(index)", role: "controller")
            }
        }
        try edit(&snapshot.windows) { $0.tabs.removeSubrange(first...) }
        snapshot.windowsWithRemote = full
        w.fixture.testDefaults.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero),
            preferences: w.fixture.testDefaults.defaults,
            projectsFileURL: w.fixture.projectsFile,
            backgroundGate: .acceptingEveryImage(defaults: w.fixture.testDefaults.defaults),
            layoutSnapshot: HostLayoutSnapshot.decode(try snapshot.encoded()))
        store.projectBackgrounds = w.fixture.library
        let session = try #require(store.windows.flatMap(\.sessions).first { $0.projectID == w.id })
        #expect(session.tree.allPanes[0].tabs.count == first, "test setup: the rest was held back")
        #expect(session.projectBase != nil)
        return World(fixture: w.fixture, store: store, backend: w.backend, id: w.id, session: session)
    }

    @Test func updateWithRemoteTerminalsOffAsksAndUseTheSavedOnesKeepsTheTabs() throws {
        let w = try relaunchHoldingTabs(world())
        w.addTab("extra", in: "api")
        let before = try w.stored()
        for _ in 0..<2 {
            let model = w.update()
            #expect(model.notice == .tabsNotReopened)
            #expect(model.save() == nil)
            let conflict = try #require(model.pendingConflict)
            #expect(conflict.source == .tabsNotReopened && conflict.groups == [.layout])
            #expect(conflict.layoutLoss == ProjectLayoutLoss(tabs: ["shell"]))
            let message = ProjectEditorViewModel.message(for: conflict)
            #expect(message.contains("Remote Terminals was off") && !message.contains("Changed both"))
            #expect(try w.stored().layout.isSameDefinition(as: before.layout))
            // Then the next Update asks again.
            try answer(model, .useSaved)
            #expect(tabs(try #require(model.save())) == [Self.build, Self.shell])
        }
    }

    @Test func keepMineRemovesTheHeldTabsAndIsNotAskedAgain() throws {
        let w = try relaunchHoldingTabs(world())
        let model = w.update()
        model.save()
        try answer(model, .keepMine)
        #expect(tabs(try w.stored()) == [Self.build])
        w.tabs[0].titleOverride = "mine"
        let again = w.update()
        #expect(again.notice == nil)
        #expect(tabs(try #require(again.save())).map(\.title) == ["mine"])
    }

    /// The Tab was taken out of the Project on another Mac.
    @Test func updateWithRemoteTerminalsOffAndNothingMissingAsksNothing() throws {
        let old = try world()
        try old.receive(applying: false) { $0.layout = Self.layout([Self.build]) }
        let w = try relaunchHoldingTabs(old)
        let model = w.update()
        #expect(model.openConflicts.isEmpty)
        #expect(tabs(try #require(model.save())) == [Self.build])
    }

    /// The saved Project has none of the Tabs that were held back, so the
    /// question isn't about them.
    @Test func aConflictThatLosesNothingIsNotBlamedOnTheHeldTabs() throws {
        let old = try world()
        try old.receive(applying: false) { $0.layout = Self.layout([ProjectTab(title: Self.build.title, workingDirectory: "web", startupCommand: Self.build.startupCommand)]) }
        let w = try relaunchHoldingTabs(old)
        let model = w.update()
        #expect(model.notice == .conflictSinceOpened([.layout]))
        #expect(model.save() == nil)
        let conflict = try #require(model.pendingConflict)
        #expect(conflict.source == .olderSession && conflict.layoutLoss.isEmpty)
        #expect(ProjectEditorViewModel.message(for: conflict).contains("Changed both"))
    }

    // MARK: - Tabs that couldn't be saved at a quit (#1278)

    /// `w` as after a relaunch that couldn't bring `build` back, with a Tab in
    /// its place that the user opened since.
    private func lackingBuild(_ w: World, opened: String? = nil) throws {
        if let opened {
            w.firstPane.tabs.insert(TabRuntime(workingDirectory: w.fixture.root.appendingPathComponent(opened).path, hostBridgeFactory: .disabled), at: 0)
        }
        w.closeTab(opened == nil ? 0 : 1)
        w.session.lacksUnsavedTabs = true
    }

    /// The new Tab has the folder of the missing one, so the saved layout fits
    /// the Session's in every place.
    @Test func useTheSavedOnesStillAsksWhenANewTabIsInThePlace() throws {
        let w = try world()
        try lackingBuild(w, opened: "api")
        for _ in 0..<2 {
            let model = w.update()
            #expect(model.save() == nil)
            #expect(model.pendingConflict?.source == .tabsNotSaved)
            #expect(model.pendingConflict?.layoutLoss == ProjectLayoutLoss(tabs: ["build"]))
            try answer(model, .useSaved)
            model.save()
            #expect(tabs(try w.stored()) == [Self.build, Self.shell])
        }
    }

    @Test(arguments: [ProjectEditorConflictChoice.keepMine, .useSaved])
    func aTabAddedOnTheOtherMacIsInTheQuestionToo(_ choice: ProjectEditorConflictChoice) throws {
        let w = try world()
        try lackingBuild(w)
        try w.receive { $0.layout = Self.layout([Self.build, Self.shell, Self.logs]) }
        let model = w.update()
        #expect(model.save() == nil)
        #expect(model.pendingConflict?.source == .tabsNotSaved)
        #expect(model.pendingConflict?.layoutLoss == ProjectLayoutLoss(tabs: ["build", "logs"]))
        try answer(model, choice)
        model.save()
        #expect(tabs(try w.stored()) == (choice == .keepMine ? [Self.shell] : [Self.build, Self.shell, Self.logs]))
        #expect(w.session.lacksUnsavedTabs == (choice == .useSaved))
    }

    @Test func aTabOpenedSinceIsNotTakenForAHeldOne() throws {
        let w = try relaunchHoldingTabs(world(Self.layout([Self.build, ProjectTab(workingDirectory: "web")])))
        w.firstPane.tabs.append(TabRuntime(workingDirectory: w.fixture.root.appendingPathComponent("api").path, hostBridgeFactory: .disabled))
        let model = w.update()
        #expect(model.save() == nil)
        #expect(model.pendingConflict?.layoutLoss == ProjectLayoutLoss(tabs: ["web"]))
    }

    @Test func aChangeFromAnotherMacIsKeptWhenTabsWereHeld() throws {
        let old = try world()
        try old.receive(applying: false) {
            $0.color = .orange
            $0.theme = .both("Dracula")
        }
        let w = try relaunchHoldingTabs(old)
        let model = w.update()
        model.save()
        #expect(model.pendingConflict?.groups == [.layout])
        try answer(model, .keepMine)
        let saved = try w.stored()
        #expect(saved.color == .orange && saved.theme == .both("Dracula"))
        #expect(tabs(saved) == [Self.build])
    }

    @Test(arguments: [true, false])
    func fromSessionRefusesWhileTabsAreHeldBack(hasBase: Bool) async throws {
        let w = try relaunchHoldingTabs(world())
        if !hasBase { w.session.projectBase = nil }
        let before = try w.stored()
        guard case .failure(let message) = await w.store.editProjectForXPC(ProjectWriteRequest(target: "Site", layout: .fromSession(w.session.id))) else {
            Issue.record("saved"); return
        }
        #expect(message.contains("Remote Terminals was off when Batty started; saving would remove 1 Tab from the Project"))
        #expect(try w.stored() == before)
    }

    // MARK: - After a relaunch

    private func relaunch(_ w: World) throws -> (AppStateStore, SessionRuntime) {
        let snapshot = try #require(HostLayoutSnapshot.decode(try HostLayoutSnapshot.capture(windows: w.store.windows) { _ in nil }.encoded()))
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero),
            preferences: w.fixture.testDefaults.defaults,
            projectsFileURL: w.fixture.projectsFile,
            backgroundGate: .acceptingEveryImage(defaults: w.fixture.testDefaults.defaults),
            layoutSnapshot: snapshot)
        store.projectBackgrounds = w.fixture.library
        return (store, try #require(store.windows.flatMap(\.sessions).first { $0.projectID == w.id }))
    }

    @Test func aRestoredSessionKeepsANameAndColorChangedMeanwhile() throws {
        let w = try world()
        // Not applied, as when the change was merged with Batty closed.
        try w.receive(applying: false) {
            $0.name = "Theirs"
            $0.color = .orange
            $0.layout = Self.layout([Self.build, Self.shell, Self.logs])
        }
        let (store, session) = try relaunch(w)
        #expect(session.title == "Site")
        #expect(session.projectBase?.text == w.session.projectBase?.text)
        let restored = World(fixture: w.fixture, store: store, backend: w.backend, id: w.id, session: session)
        let model = restored.update()
        #expect(model.openConflicts.isEmpty)
        let saved = try #require(model.save())
        #expect(saved.name == "Theirs" && saved.color == .orange)
        #expect(tabs(saved) == [Self.build, Self.shell, Self.logs])
    }
}

@MainActor
struct ProjectLayoutLossTests {
    private let git = ProjectPane(kind: .gitStatus)

    private func layout(_ panes: ProjectPane...) -> ProjectLayout {
        panes.count == 1 ? ProjectLayout(root: .pane(panes[0])) : ProjectLayout(root: .split(direction: .vertical, children: panes.map { .pane($0) }))
    }

    @Test func namesKindsAndTitles() {
        let mine = layout(.terminal(tabs: [ProjectTab(title: "build")]))
        let theirs = layout(.terminal(tabs: [ProjectTab(title: "build"), ProjectTab(title: "server"), ProjectTab(workingDirectory: "docs")]), git)
        let loss = theirs.missing(from: mine)
        #expect(loss == ProjectLayoutLoss(panes: [.gitStatus], tabs: ["server", "docs"]))
        #expect(loss.summary == "1 Pane (Git Status) and 2 Tabs")
        #expect(loss.localizedTabNames == "\u{201C}server\u{201D}, \u{201C}docs\u{201D}")
        #expect(mine.missing(from: theirs).isEmpty)
    }

    @Test func cutsALongList() {
        let titles = (1...7).map { "tab \($0)" }
        let loss = layout(.terminal(tabs: titles.map { ProjectTab(title: $0) })).missing(from: layout(git))
        #expect(loss.panes == [.terminal])
        #expect(loss.tabs == titles)
        #expect(loss.localizedTabNames == "\u{201C}tab 1\u{201D}, \u{201C}tab 2\u{201D}, \u{201C}tab 3\u{201D} and 4 more")
    }

    /// A Tab that was renamed, or whose shell changed folder, is still there.
    @Test func aChangedTabIsNotMissing() {
        let mine = layout(.terminal(tabs: [ProjectTab(title: "renamed", workingDirectory: "api"), ProjectTab(workingDirectory: "web")]))
        let theirs = layout(.terminal(tabs: [ProjectTab(workingDirectory: "docs"), ProjectTab(title: "old", workingDirectory: "api")]))
        #expect(theirs.missing(from: mine).isEmpty)
    }

    @Test func anUntitledTabInTheRootHasNoName() {
        let loss = layout(.terminal(tabs: [ProjectTab(), ProjectTab()])).missing(from: layout(.terminal()))
        #expect(loss == ProjectLayoutLoss(tabs: [nil]))
        #expect(loss.localizedTabNames == nil)
        #expect(loss.summary == "1 Tab")
    }
}
