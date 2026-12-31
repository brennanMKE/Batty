// ProjectEditorUpdateBaseTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

/// An Update Project draft that waited behind the unsaved-changes question
/// keeps what was stored while it waited.
@MainActor
struct ProjectEditorUpdateBaseTests {
    @MainActor
    private struct World {
        let fixture: ProjectBackgroundFixture
        let store: AppStateStore
        let backend: LocalOnlyProjectSyncBackend
        let project: Project
        let session: SessionRuntime
        let model: ProjectEditorViewModel

        var tabs: [TabRuntime] { session.tree.allPanes.flatMap(\.tabs) }

        func stored() throws -> Project { try #require(store.projectStore.project(id: project.id)) }

        func updateDraft() -> ProjectDraft {
            SaveSessionAsProject.draft(for: session, destination: .update(project.id), store: store)
        }

        /// Update Project while the editor has unsaved changes, which asks.
        func askWithUpdate(_ draft: ProjectDraft? = nil) throws {
            try #require(model.isDirty)
            #expect(!model.requestNavigation(.newDraft(draft ?? updateDraft())))
            #expect(model.pendingNavigation != nil)
        }

        /// A change saved on another Mac.
        func receive(_ change: (inout ProjectSyncRecord) -> Void) throws {
            var record = try stored().syncRecord(home: NSHomeDirectory())
            record.modifiedAt = Date().addingTimeInterval(3_600)
            change(&record)
            backend.receive([record.id: .record(record)])
            store.projectStore.mergeRemote()
        }
    }

    /// An open Session of a stored Project, and the editor on that Project.
    private func world(_ tabs: [ProjectTab] = [ProjectTab()], shared: Bool = false) throws -> World {
        let fixture = try ProjectBackgroundFixture()
        let store = fixture.appStore()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        store.projectSyncBackendFactory = { backend }
        var layout = ProjectLayout.preset(.singlePane)
        layout.root = .pane(.terminal(tabs: tabs))
        var project = fixture.project(name: "Site", background: nil, layout: layout)
        project.symbol = .chip
        project.isShared = shared
        try store.projectStore.upsert(project)
        let session = try store.openProject(id: project.id, mode: .openNew, contentFactory: noContent).session
        let model = ProjectEditorViewModel(
            store: store.projectStore, initialSelection: project.id, folders: .allPresent(), backgrounds: store.projectBackgrounds)
        ProjectEditorWindowController.connectSaves(of: model, to: store)
        return World(
            fixture: fixture, store: store, backend: backend,
            project: try #require(store.projectStore.project(id: project.id)), session: session, model: model)
    }

    @Test func savingEditsBeforeAnUpdateKeepsThem() throws {
        let w = try world()
        w.model.setSymbol(.hammer)
        w.model.setRunStartupCommandsOnOpen(true)
        w.model.setCustomColor(hex: "#123456")
        w.model.setTabCommand(0, "claude")
        try w.askWithUpdate()
        w.model.resolveUnsaved(.save)

        #expect(try w.stored().symbol == .hammer)
        #expect(w.model.draft?.symbol == .hammer, "the editor shows what was just saved")
        #expect(w.model.draft?.layout.panes[0].tabs[0].startupCommand == "claude")
        #expect(w.model.conflicts.isEmpty)

        let saved = try #require(w.model.save())
        #expect(saved.symbol == .hammer)
        #expect(saved.customColorHex == "#123456")
        #expect(saved.runStartupCommandsOnOpen)
        #expect(saved.startupCommands.map(\.command) == ["claude"])
    }

    @Test func aNameSavedInTheQuestionIsShownAndKeptWhileTheUpdatesColorIsSaved() throws {
        let w = try world()
        w.session.colorIndex = SessionColor.pink.rawValue
        w.model.setName("Renamed")
        try w.askWithUpdate()
        w.model.resolveUnsaved(.save)

        #expect(w.model.draft?.name == "Renamed")
        #expect(w.model.draft?.color == .pink)
        #expect(try w.stored().color == .teal)
        let saved = try #require(w.model.save())
        #expect(saved.name == "Renamed")
        #expect(saved.color == .pink)
    }

    @Test func sharedTurnedOnInTheQuestionStaysOn() throws {
        let w = try world()
        w.model.setShared(true)
        try w.askWithUpdate()
        w.model.resolveUnsaved(.save)
        #expect(w.model.draft?.isShared == true)
        let saved = try #require(w.model.save())
        #expect(saved.isShared)
    }

    @Test func sharedTurnedOffInTheQuestionStaysOff() throws {
        let w = try world(shared: true)
        w.model.setShared(false)
        try w.askWithUpdate()
        w.model.resolveUnsaved(.save)
        #expect(w.model.draft?.isShared == false)
        let saved = try #require(w.model.save())
        #expect(!saved.isShared)
    }

    @Test func aDraftThatAsksForSharedStillGetsIt() throws {
        let w = try world()
        var draft = w.updateDraft()
        draft.isShared = true
        w.model.setSymbol(.hammer)
        try w.askWithUpdate(draft)
        w.model.resolveUnsaved(.save)
        #expect(try !w.stored().isShared)
        let saved = try #require(w.model.save())
        #expect(saved.isShared)
        #expect(saved.symbol == .hammer)
    }

    @Test func aSyncedChangeWhileTheQuestionIsUpIsKept() throws {
        let w = try world(shared: true)
        w.model.setName("Renamed")
        try w.askWithUpdate()
        try w.receive {
            $0.symbol = .hammer
            $0.runStartupCommandsOnOpen = true
        }
        #expect(try w.stored().symbol == .hammer, "the remote change merged")
        w.model.resolveUnsaved(.save)

        #expect(w.model.draft?.symbol == .hammer)
        let saved = try #require(w.model.save())
        #expect(saved.name == "Renamed")
        #expect(saved.symbol == .hammer)
        #expect(saved.runStartupCommandsOnOpen)
    }

    @Test func aCommandSavedInTheQuestionStillBelongsToItsTabAfterTheUpdate() throws {
        let w = try world([ProjectTab(title: "one"), ProjectTab(title: "two")])
        w.model.setTabCommand(1, "claude")
        try w.askWithUpdate()
        w.model.resolveUnsaved(.save)
        #expect(w.model.draft?.sessionSource != nil, "these are still the Session's Tabs")
        #expect(w.model.save() != nil)

        #expect(w.tabs.map(\.projectStartupCommand) == [nil, "claude"])
        #expect(w.tabs.allSatisfy { $0.startupCommandRecord == .sure })
        #expect(w.updateDraft().makeProject().startupCommands.map(\.command) == ["claude"])
    }

    @Test func anUpdateWithAnotherTabKeepsTheCommandSavedInTheQuestion() throws {
        let w = try world([ProjectTab(title: "one")])
        try #require(w.session.tree.allPanes.first).tabs.append(TabRuntime(hostBridgeFactory: .disabled))
        w.model.setTabCommand(0, "claude")
        try w.askWithUpdate()
        w.model.resolveUnsaved(.save)

        #expect(w.model.conflicts.isEmpty)
        #expect(w.model.draft?.layout.panes[0].tabs.count == 2)
        #expect(w.model.draft?.layout.panes[0].tabs[0].startupCommand == "claude")
        #expect(w.model.draft?.sessionSource != nil)
        #expect(w.model.save() != nil)
        #expect(w.tabs.map(\.projectStartupCommand) == ["claude", nil])
        #expect(w.tabs.allSatisfy { $0.startupCommandRecord == .sure })
    }

    /// The new Tab looks like the first one, so the command could be either's.
    @Test func anUpdateWithATwinTabAsksAndNamesTheCommandSavedInTheQuestion() throws {
        let w = try world([ProjectTab()])
        try #require(w.session.tree.allPanes.first).tabs.append(TabRuntime(workingDirectory: w.fixture.root.path, hostBridgeFactory: .disabled))
        w.model.setTabCommand(0, "claude")
        try w.askWithUpdate()
        w.model.resolveUnsaved(.save)

        #expect(w.model.openConflicts == [.layout])
        #expect(w.model.validate().warnings[.startupCommands]?.contains("claude") == true)
        #expect(w.model.save() == nil)
        #expect(w.model.pendingConflict?.lostCommands == ["claude"])
        #expect(try w.stored().startupCommands.map(\.command) == ["claude"], "nothing is stored before the answer")
        w.model.resolveConflict(.keepMine, for: try #require(w.model.pendingConflict))
        #expect(try w.stored().layout.panes[0].tabs.count == 2)
    }

    @Test func aCommandSavedInTheQuestionFollowsItsTabThatMoved() throws {
        let w = try world([ProjectTab(title: "one"), ProjectTab(title: "two")])
        try #require(w.session.tree.allPanes.first).tabs.swapAt(0, 1)
        w.model.setTabCommand(0, "claude")
        try w.askWithUpdate()
        w.model.resolveUnsaved(.save)

        #expect(w.model.conflicts.isEmpty)
        #expect(w.model.draft?.layout.panes[0].tabs.map(\.title) == ["two", "one"])
        #expect(w.model.draft?.makeProject().layout.panes[0].tabs.map(\.startupCommand) == [nil, "claude"])
    }

    /// Look-alike Tabs, but only the sizes and focus were stored meanwhile.
    @Test func theSessionsTabsStayItsOwnWhenNoTabChanged() throws {
        let w = try world([ProjectTab(), ProjectTab()])
        w.model.setSymbol(.hammer)
        try w.askWithUpdate()
        try w.receive { $0.layout.focusedSlot = 1 }
        w.model.resolveUnsaved(.save)
        #expect(w.model.draft?.symbol == .hammer)
        #expect(w.model.draft?.sessionSource != nil)
    }

    /// The first Tab was removed and another added, so index 0 is now the
    /// second Tab's command. The Session's Tabs must not be recorded by index.
    @Test func tabsReplacedInTheQuestionAreNotTakenForTheSessionsTabs() throws {
        let w = try world([ProjectTab(startupCommand: "claude"), ProjectTab(startupCommand: "npm start")])
        w.model.removeTab(at: 0)
        w.model.addTab()
        w.model.setTabCommand(1, "htop")
        try w.askWithUpdate()
        w.model.resolveUnsaved(.save)
        #expect(w.model.draft?.makeProject().startupCommands.map(\.command) == ["npm start", "htop"])
        #expect(w.model.draft?.sessionSource == nil)

        let saved = try #require(w.model.save())
        #expect(saved.startupCommands.map(\.command) == ["npm start", "htop"])
        #expect(w.tabs.map(\.projectStartupCommand) == ["claude", "npm start"])
        #expect(w.tabs.allSatisfy { $0.startupCommandRecord == .unsure })
    }

    @Test func aCommandSavedForOneOfTwoTabsThatLookAlikeIsKept() throws {
        let w = try world([ProjectTab(), ProjectTab()])
        w.model.setTabCommand(1, "claude")
        try w.askWithUpdate()
        w.model.resolveUnsaved(.save)
        #expect(w.model.conflicts.isEmpty)

        let saved = try #require(w.model.save())
        #expect(saved.layout.panes[0].tabs.map(\.startupCommand) == [nil, "claude"])
        #expect(w.tabs.map(\.projectStartupCommand) == [nil, "claude"])
    }

    /// The command was saved for the old folder, so it doesn't run in the new one.
    @Test func aCommandSavedInTheQuestionIsNamedWhenTheSessionsTabChangedFolder() throws {
        let w = try world([ProjectTab(title: "one")])
        let moved = TabRuntime(titleOverride: "one", workingDirectory: w.fixture.root.appendingPathComponent("api").path, hostBridgeFactory: .disabled)
        try #require(w.session.tree.allPanes.first).tabs = [moved]
        w.model.setTabCommand(0, "rm -rf dist")
        try w.askWithUpdate()
        w.model.resolveUnsaved(.save)

        #expect(w.model.draft?.layout.panes[0].tabs.map(\.workingDirectory) == ["api"])
        #expect(w.model.draft?.makeProject().startupCommands.isEmpty == true)
        #expect(w.model.conflicts == [.tabFolderAndCommand(slot: 0, tab: 0)])
        #expect(w.model.validate().warnings[.startupCommands]?.contains("rm -rf dist") == true)
    }

    @Test func discardAndCancelLeaveTheStoredProjectAlone() throws {
        let w = try world()
        w.model.setSymbol(.hammer)
        try w.askWithUpdate()
        w.model.resolveUnsaved(.cancel)
        #expect(w.model.draft?.symbol == .hammer, "Cancel keeps the edit")
        #expect(try w.stored() == w.project)

        try w.askWithUpdate()
        w.model.resolveUnsaved(.discard)
        #expect(w.model.draft?.symbol == .chip, "Discard loads the update without the edit")
        #expect(w.model.draft?.sessionSource != nil)
        #expect(try w.stored() == w.project)
    }

    /// Another running copy, or a program, changes `projects.json` while the
    /// Update draft is open. What only one side changed is kept, and Save asks
    /// about the rest.
    @Test func anUpdateIsRebasedOnWhatAnotherCopySavedInTheFile() throws {
        let w = try world()
        w.session.colorIndex = SessionColor.pink.rawValue
        #expect(w.model.requestNavigation(.newDraft(w.updateDraft())))
        var theirs = w.project
        theirs.color = .amber
        theirs.symbol = .hammer
        theirs.runStartupCommandsOnOpen.toggle()
        try ProjectStore(fileURL: w.fixture.projectsFile).upsert(theirs)

        // Both have another color, which only reading the file shows.
        #expect(w.model.save() == nil)
        #expect(w.model.pendingConflict?.groups == [.color])
        w.model.resolveConflict(.keepMine, for: try #require(w.model.pendingConflict))
        let saved = try w.stored()

        #expect(saved.color == .pink)
        #expect(saved.symbol == .hammer)
        #expect(saved.runStartupCommandsOnOpen == theirs.runStartupCommandsOnOpen)
        let onDisk = try #require(ProjectStore(fileURL: w.fixture.projectsFile).project(id: w.project.id))
        #expect(onDisk.color == .pink && onDisk.symbol == .hammer)
    }

    @Test func aSaveWithoutEditsTakesTheFileOverAndDoesNotUndoIt() throws {
        let w = try world()
        var theirs = w.project
        theirs.symbol = .hammer
        try ProjectStore(fileURL: w.fixture.projectsFile).upsert(theirs)
        let before = try Data(contentsOf: w.fixture.projectsFile)

        #expect(w.model.save()?.symbol == .hammer)
        #expect(w.model.draft?.symbol == .hammer && !w.model.isDirty)
        #expect(try Data(contentsOf: w.fixture.projectsFile) == before)
    }
}
