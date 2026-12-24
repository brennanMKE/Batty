// ProjectEditorFollowsStoreTests.swift

import AppKit
import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

/// A Shared Project in a store whose backend stands in for another Mac, and
/// the editor open on it.
@MainActor
private struct World {
    let fixture: ProjectBackgroundFixture
    let store: AppStateStore
    let backend: LocalOnlyProjectSyncBackend
    let project: Project
    let model: ProjectEditorViewModel

    init(_ tabs: [ProjectTab] = [ProjectTab()], change: (inout Project) -> Void = { _ in }) throws {
        fixture = try ProjectBackgroundFixture()
        store = fixture.appStore()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        self.backend = backend
        store.projectSyncBackendFactory = { backend }
        var seed = fixture.project(name: "Site", background: projectBackgroundValue(path: nil), layout: Self.layout(tabs))
        seed.symbol = .chip
        seed.isShared = true
        change(&seed)
        try store.projectStore.upsert(seed)
        project = try #require(store.projectStore.project(id: seed.id))
        model = ProjectEditorViewModel(
            store: store.projectStore, initialSelection: seed.id, folders: .allPresent(), backgrounds: store.projectBackgrounds)
        ProjectEditorWindowController.connectSaves(of: model, to: store)
    }

    static func layout(_ tabs: [ProjectTab]) -> ProjectLayout {
        ProjectLayout(root: .pane(.terminal(tabs: tabs)), preset: .singlePane)
    }

    var projects: ProjectStore { store.projectStore }
    var draftTabs: [ProjectTab] { model.draft?.makeProject().layout.panes.flatMap(\.tabs) ?? [] }
    func stored() throws -> Project { try #require(projects.project(id: project.id)) }

    /// A change saved on another Mac.
    func receive(_ change: (inout ProjectSyncRecord) -> Void) throws {
        let before = try stored()
        var record = before.syncRecord(home: NSHomeDirectory())
        record.modifiedAt = max(before.modifiedAt ?? .distantPast, Date()).addingTimeInterval(60)
        change(&record)
        backend.receive([record.id: .record(record)])
        projects.mergeRemote()
        #expect(try stored() != before, "the remote change merged")
    }

    /// Answers the question that is up now.
    func answer(_ choice: ProjectEditorConflictChoice) {
        guard let conflict = model.pendingConflict else { Issue.record("no question"); return }
        model.resolveConflict(choice, for: conflict)
    }

    /// Another running copy, or a program, saves the file.
    func writeFile(_ change: (inout Project) -> Void) throws {
        let other = ProjectStore(fileURL: fixture.projectsFile)
        var theirs = try #require(other.project(id: project.id))
        change(&theirs)
        try other.upsert(theirs)
    }

    func deleteElsewhere() {
        backend.receive([project.id: .tombstone(deletedAt: Date().addingTimeInterval(3_600))])
        projects.mergeRemote()
        #expect(projects.project(id: project.id) == nil)
    }
}

@MainActor
struct ProjectEditorFollowsStoreTests {
    private let server = ProjectTab(title: "server", workingDirectory: "web", startupCommand: "npm start")

    @Test func aCleanEditorShowsTheSyncedProject() throws {
        let w = try World()
        try w.receive {
            $0.name = "Renamed"
            $0.symbol = .hammer
            $0.layout = World.layout([ProjectTab(), server])
        }
        #expect(w.model.draft?.name == "Renamed")
        #expect(w.model.draft?.symbol == .hammer)
        #expect(w.draftTabs == [ProjectTab(), server])
        #expect(!w.model.isDirty)
        #expect(w.model.notice == nil, "nothing of the user's was at stake")
        #expect(w.model.pendingConflict == nil)
    }

    @Test func anEditInAStaleEditorKeepsTheOtherMacsNewTab() throws {
        let w = try World()
        try w.receive { $0.layout = World.layout([ProjectTab(), server]) }
        w.model.setTabTitle(0, "claude")
        let saved = try #require(w.model.save())
        #expect(saved.layout.panes[0].tabs == [ProjectTab(title: "claude"), server])
    }

    /// The edit first, then the other Mac's change.
    @Test func aTitleTypedBeforeTheOtherMacsTabArrivesKeepsBoth() throws {
        let w = try World()
        w.model.setTabTitle(0, "claude")
        try w.receive { $0.layout = World.layout([server, ProjectTab()]) }
        #expect(w.draftTabs == [server, ProjectTab(title: "claude")])
        #expect(w.model.notice == .changed)
        let saved = try #require(w.model.save(), "nothing to ask")
        #expect(saved.layout.panes[0].tabs == [server, ProjectTab(title: "claude")])
        #expect(w.model.notice == nil)
    }

    @Test func theSelectedPaneStaysSelectedAndARemovedOneMovesTheSelectionIntoRange() throws {
        let w = try World { $0.layout = .preset(.threeColumns) }
        w.model.selectSlot(2)
        try w.receive { $0.symbol = .hammer }
        #expect(w.model.selectedSlot == 2)
        try w.receive { $0.layout = .preset(.horizontalSplit) }
        #expect(w.model.selectedSlot == 1)
        #expect(w.model.selectedPane != nil)
    }

    @Test func anEditedDraftTakesTheOtherFieldsAndSaysSo() throws {
        let w = try World()
        w.model.setName("Mine")
        try w.receive {
            $0.symbol = .hammer
            $0.theme = ThemePair(dark: "Dracula", light: nil)
        }
        #expect(w.model.draft?.name == "Mine")
        #expect(w.model.draft?.symbol == .hammer)
        #expect(w.model.draft?.theme == ThemePair(dark: "Dracula", light: nil))
        #expect(w.model.notice == .changed)
        w.model.revert()
        #expect(w.model.notice == nil)
        #expect(w.model.draft?.symbol == .hammer)
    }

    @Test func textBeingTypedIsLeftAlone() throws {
        let w = try World([ProjectTab(title: "one")])
        w.model.setName("Mine ")
        w.model.setTabCommand(0, "npm ")
        try w.receive {
            $0.symbol = .hammer
            $0.layout = World.layout([ProjectTab(title: "renamed")])
        }
        #expect(w.model.draft?.name == "Mine ")
        #expect(w.model.draft?.layout.panes[0].tabs[0].startupCommand == "npm ")
        #expect(w.model.draft?.layout.panes[0].tabs[0].title == "renamed")
    }

    @Test func aCLIEditShowsInTheOpenEditor() async throws {
        let w = try World()
        w.model.setSymbol(.hammer)
        guard case .success = await w.store.editProjectForXPC(ProjectWriteRequest(target: "Site", name: "From the CLI")) else {
            Issue.record("refused"); return
        }
        #expect(w.model.draft?.name == "From the CLI")
        #expect(w.model.draft?.symbol == .hammer)
        #expect(w.model.notice == .changed)
    }

    @Test func theSharedCheckboxInThePickerShowsInTheOpenEditor() throws {
        let w = try World()
        try w.projects.setShared(id: w.project.id, false)
        #expect(w.model.draft?.isShared == false)
        #expect(!w.model.isDirty)
    }

    @Test func openingTheProjectDoesNotMarkTheDraftEdited() throws {
        let w = try World()
        try w.projects.recordOpen(id: w.project.id, at: Date(timeIntervalSince1970: 1_000))
        try w.projects.recordApproval(id: w.project.id, .asNamed("approved"))
        #expect(!w.model.isDirty)
        w.model.setName("Mine")
        try w.projects.recordOpen(id: w.project.id, at: Date(timeIntervalSince1970: 2_000))
        #expect(w.model.notice == nil, "nothing the user can see changed")
        #expect(try #require(w.model.save()).approvedCommandsHash == "approved")
    }

    @Test(arguments: [ProjectStartupApproval.asNamed("one"), .here("two")])
    func anApprovalIsNoChangeFromElsewhere(_ approval: ProjectStartupApproval) throws {
        let w = try World()
        w.model.setName("Mine")
        try w.projects.recordApproval(id: w.project.id, approval)
        #expect(w.model.notice == nil)
        let saved = try #require(w.model.save())
        #expect([saved.approvedCommandsHash, saved.approvedHereHash].compactMap { $0 }.count == 1, "it is kept")
    }

    @Test func anArrivingImageDoesNotMarkTheDraftEdited() throws {
        let image = ProjectTabImage.custom(digest: String(repeating: "a", count: 64), name: "Waves")
        let w = try World([ProjectTab(title: "one", background: projectBackgroundValue(path: nil), image: image)])
        _ = try w.projects.setResolvedTabImage(projectID: w.project.id, identity: image, path: "/arrived/waves.png")
        #expect(w.draftTabs[0].background?.imagePath == "/arrived/waves.png")
        #expect(!w.model.isDirty)
        #expect(w.model.takenBackgrounds == 0, "an open sheet stays as it is")
    }

    /// Sheets hold a Tab by its identity.
    @Test func aSheetForATabThatIsGoneWritesNothingAndOneThatMovedKeepsItsTab() throws {
        let w = try World([ProjectTab(title: "one"), ProjectTab(title: "two")])
        let ids = w.model.selectedTabIDs
        try w.receive { $0.layout = World.layout([server, ProjectTab(title: "one")]) }
        #expect(w.model.selectedTabIDs[1] == ids[0])
        #expect(!w.model.selectedTabIDs.contains(ids[1]))
        w.model.setTabBackground(slot: 0, tabID: ids[1], secondBackgroundValue(path: nil))
        #expect(!w.model.isDirty)
        w.model.setTabBackground(slot: 0, tabID: ids[0], secondBackgroundValue(path: nil))
        #expect(w.draftTabs.map(\.background) == [nil, secondBackgroundValue(path: nil)])
    }

    /// Identities that nothing had set yet are derived from the place, so a
    /// new Tab in that place must not get the same one.
    @Test func aTabInTheSamePlaceIsNotTakenForTheOldOne() throws {
        let w = try World([ProjectTab(title: "one")])
        let old = try #require(w.model.selectedTabIDs.first)
        try w.receive { $0.layout = World.layout([server]) }
        #expect(w.model.selectedTabIDs.first != old)
    }

    // MARK: - An answer that comes after the Tabs changed places

    /// Opens the folder panel, and returns what answers it.
    private func openPanel(_ w: World, tab: Int?) throws -> (String) async -> Void {
        var answer: ((URL?) -> Void)?
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        ProjectEditorPanels.chooseFolder(for: w.model, tab: tab, window: window) { _, _, completion in answer = completion }
        let complete = try #require(answer)
        return { folder in
            complete(w.fixture.root.appendingPathComponent(folder))
            await w.model.folderChoice?.value
        }
    }

    @Test func aFolderChosenForATabThatMovedGoesToThatTab() async throws {
        let a = ProjectTab(title: "a", startupCommand: "rm -rf dist")
        let new = ProjectTab(title: "new", startupCommand: "make deploy")
        let w = try World([a])
        let choose = try openPanel(w, tab: 0)
        try w.receive { $0.layout = World.layout([new, a]) }
        await choose("web")
        #expect(w.draftTabs == [new, ProjectTab(title: "a", workingDirectory: "web", startupCommand: "rm -rf dist")])
    }

    /// Into another Pane, which isn't the selected one.
    @Test func aFolderChosenForATabThatMovedToAnotherPaneGoesToThatTab() async throws {
        let a = ProjectTab(title: "a"), new = ProjectTab(title: "new")
        let w = try World([a])
        let choose = try openPanel(w, tab: 0)
        try w.receive {
            $0.layout = ProjectLayout(root: .split(direction: .horizontal, children: [.pane(.terminal(tabs: [new])), .pane(.terminal(tabs: [a]))]))
        }
        #expect(w.model.selectedSlot == 0)
        await choose("web")
        #expect(w.draftTabs == [new, ProjectTab(title: "a", workingDirectory: "web")])
    }

    /// "a" keeps its identity in the second Pane. The Tab that the user then
    /// puts where "a" was must not have the same one.
    @Test func aNewTabWhereAMovedOneWasIsNotTakenForIt() async throws {
        let a = ProjectTab(title: "a", startupCommand: "rm -rf dist")
        let w = try World([a])
        try w.receive {
            $0.layout = ProjectLayout(root: .split(direction: .horizontal, children: [.pane(ProjectPane(kind: .gitStatus)), .pane(.terminal(tabs: [a]))]))
        }
        w.model.setKind(.terminal)
        #expect(w.model.tabIDs(slot: 0) != w.model.tabIDs(slot: 1))
        w.model.selectSlot(1)
        let choose = try openPanel(w, tab: 0)
        await choose("web")
        #expect(w.draftTabs == [ProjectTab(), ProjectTab(title: "a", workingDirectory: "web", startupCommand: "rm -rf dist")])
    }

    @Test func aFolderChosenForATabThatIsGoneGoesNowhere() async throws {
        let w = try World([ProjectTab(title: "a"), ProjectTab(title: "b")])
        let choose = try openPanel(w, tab: 0)
        try w.receive { $0.layout = World.layout([ProjectTab(title: "b")]) }
        await choose("web")
        #expect(w.draftTabs == [ProjectTab(title: "b")])
        #expect(!w.model.isDirty && w.model.saveError == nil)
    }

    @Test func aFolderChosenForARepositoryGoesNowhereWhenThePanesChanged() async throws {
        func git(_ path: String) -> ProjectLayoutNode { .pane(ProjectPane(kind: .gitStatus, repositoryPath: path)) }
        let w = try World { $0.layout = ProjectLayout(root: git("one")) }
        let stays = try openPanel(w, tab: nil)
        try w.receive { $0.symbol = .hammer }
        await stays("web")
        #expect(w.model.panes.map(\.repositoryPath) == ["web"], "another change doesn't matter")

        let late = try openPanel(w, tab: nil)
        w.model.revert()
        await late("docs")
        #expect(w.model.panes.map(\.repositoryPath) == ["one"], "the draft was loaded again")

        let choose = try openPanel(w, tab: nil)
        try w.receive { $0.layout = ProjectLayout(root: .split(direction: .horizontal, children: [git("two"), git("one")])) }
        await choose("web")
        #expect(w.model.panes.map(\.repositoryPath) == ["two", "one"])
        #expect(!w.model.isDirty)
    }

    @Test func aRootFolderChosenForAnotherProjectGoesNowhere() throws {
        let w = try World()
        var answer: ((URL?) -> Void)?
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        ProjectEditorPanels.chooseRoot(for: w.model, window: window) { _, _, completion in answer = completion }
        let other = w.fixture.project(name: "Other", background: nil)
        try w.projects.upsert(other)
        w.model.requestSelect(other.id)
        let complete = try #require(answer)
        complete(w.fixture.root.appendingPathComponent("web"))
        #expect(w.model.selectedID == other.id && !w.model.isDirty)
    }

    /// The text field of a card writes its text once more when it goes away.
    @Test func aCardWritesOnlyToItsOwnTab() throws {
        let w = try World([ProjectTab(title: "a"), ProjectTab(title: "b")])
        let ids = w.model.selectedTabIDs
        try w.receive { $0.layout = World.layout([server, ProjectTab(title: "b")]) }
        w.model.editTab(ids[0]) { w.model.setTabTitle($0, "a") }
        #expect(!w.model.isDirty)
        w.model.editTab(ids[1]) { w.model.setTabCommand($0, "make") }
        #expect(w.draftTabs == [server, ProjectTab(title: "b", startupCommand: "make")])
    }

    /// "Remove Panes" is for the Panes that the question named.
    @Test func aLayoutAnswerDropsOnlyWhatWasAsked() throws {
        func pane(_ title: String) -> ProjectLayoutNode { .pane(.terminal(tabs: [ProjectTab(title: title)])) }
        func layout(_ titles: [String]) -> ProjectLayout {
            ProjectLayout(root: .split(direction: .horizontal, children: titles.map(pane)))
        }
        let w = try World { $0.layout = layout(["a", "b"]) }
        #expect(w.model.changePreset(to: .singlePane) == .needsConfirmation(droppedSlots: [1]))
        let asked = w.model.takenArrangements
        try w.receive { $0.layout = layout(["b", "a"]) }
        w.model.confirmPresetChange(to: .singlePane, dropping: [1], arrangement: asked)
        #expect(w.draftTabs.map(\.title) == ["b", "a"])
        w.model.confirmPresetChange(to: .singlePane, dropping: [1], arrangement: w.model.takenArrangements)
        #expect(w.draftTabs.map(\.title) == ["b"])
    }

    @Test func anImageForAPaneThatMovedGoesNowhere() throws {
        let w = try World([ProjectTab(title: "a")])
        let target = w.model.projectPaneBackgroundTarget(slot: 0)
        try w.receive { $0.layout = World.layout([server]) }
        target.setBackgroundOverride(secondBackgroundValue(path: nil))
        #expect(!w.model.isDirty)
        w.model.projectPaneBackgroundTarget(slot: 0).setBackgroundOverride(secondBackgroundValue(path: nil))
        #expect(w.model.panes[0].background == secondBackgroundValue(path: nil))
    }

    @Test func aStoredThemeOrBackgroundRestartsAnOpenSheet() throws {
        let w = try World()
        try w.receive { $0.symbol = .hammer }
        #expect(w.model.takenThemes == 0 && w.model.takenBackgrounds == 0)
        try w.receive {
            $0.theme = ThemePair(dark: "Dracula", light: nil)
            $0.background = ProjectSyncBackground(secondBackgroundValue(path: nil), image: .unspecified)
        }
        #expect(w.model.takenThemes == 1 && w.model.takenBackgrounds == 1)
    }

    @Test func deletedElsewhereClosesACleanDraftAndKeepsAnEditedOne() throws {
        let clean = try World()
        clean.deleteElsewhere()
        #expect(clean.model.draft == nil)
        #expect(clean.model.placeholder == .noProjects)

        let edited = try World()
        edited.model.setName("Mine")
        edited.deleteElsewhere()
        #expect(edited.model.draft?.name == "Mine")
        #expect(edited.model.notice == .deleted)
        let saved = try #require(edited.model.save(), "saved again, without a question")
        #expect(saved.id == edited.project.id && saved.name == "Mine")
        #expect(edited.model.notice == nil)
    }

    @Test func anArrivingProjectImageShowsNoLine() throws {
        let digest = String(repeating: "b", count: 64)
        let w = try World { $0.sharedImage = .named(digest: digest, name: "Waves") }
        w.model.setName("Mine")
        try w.projects.setResolvedSharedImage(id: w.project.id, digest: digest, path: "/images/\(digest)/Waves.png")
        #expect(w.model.draft?.background?.imagePath == "/images/\(digest)/Waves.png")
        #expect(w.model.notice == nil)
    }

    /// The delete reads the file, which has a change of the open Project too.
    @Test func deletingAnotherProjectFollowsWhatItReadFromTheFile() throws {
        let w = try World()
        let other = w.fixture.project(name: "Other", background: nil)
        try w.projects.upsert(other)
        try w.writeFile { $0.name = "Theirs" }
        w.model.requestDelete(other.id)
        w.model.confirmDeletion()
        #expect(try w.stored().name == "Theirs")
        #expect(w.model.draft?.name == "Theirs")
        #expect(w.projects.projects.count == 1)
    }

    @Test func deletedElsewhereEndsTheDeleteQuestion() throws {
        let w = try World()
        w.model.requestDelete(w.project.id)
        w.deleteElsewhere()
        #expect(w.model.pendingDeletion == nil)
    }
}

@MainActor
struct ProjectEditorConflictTests {
    /// Both sides rename the Project, ours first.
    private func renamedTwice() throws -> World {
        let w = try World()
        w.model.setName("Mine")
        try w.receive { $0.name = "Theirs" }
        return w
    }

    @Test func bothChangedTheNameAsksAndStoresNothing() throws {
        let w = try renamedTwice()
        #expect(w.model.notice == .conflict([.name]))
        #expect(w.model.pendingConflict == nil, "only Save asks")
        #expect(w.model.save() == nil)
        let conflict = try #require(w.model.pendingConflict)
        #expect(conflict.groups == [.name] && conflict.lostCommands.isEmpty && conflict.navigation == nil)
        #expect(ProjectEditorViewModel.title(for: conflict) == "\u{201C}Theirs\u{201D} has changed since you started editing")
        #expect(ProjectEditorViewModel.message(for: conflict) == "Changed both here and in the saved Project: the name.")
        #expect(w.model.saveError == nil)
        #expect(try w.stored().name == "Theirs")
    }

    @Test func keepMineSaves() throws {
        let w = try renamedTwice()
        w.model.save()
        w.answer(.keepMine)
        #expect(try w.stored().name == "Mine")
        #expect(w.model.pendingConflict == nil && w.model.notice == nil && !w.model.isDirty)
    }

    @Test func useTheSavedOnesShowsThemAndDoesNotSave() throws {
        let w = try renamedTwice()
        w.model.setSymbol(.hammer)
        w.model.save()
        w.answer(.useSaved)
        #expect(w.model.draft?.name == "Theirs")
        #expect(w.model.draft?.symbol == .hammer, "what nobody else changed stays")
        #expect(w.model.isDirty)
        #expect(try w.stored().symbol == .chip)
        #expect(try #require(w.model.save()).symbol == .hammer)
    }

    @Test func cancelKeepsTheDraftAndSaveAsksAgain() throws {
        let w = try renamedTwice()
        w.model.save()
        w.answer(.cancel)
        #expect(w.model.pendingConflict == nil)
        #expect(w.model.draft?.name == "Mine")
        #expect(try w.stored().name == "Theirs")
        #expect(w.model.save() == nil)
        #expect(w.model.pendingConflict != nil)
    }

    @Test func aConflictTheUserSettledByEditingIsNotAsked() throws {
        let w = try renamedTwice()
        w.model.setName("Theirs")
        #expect(w.model.openConflicts.isEmpty && w.model.notice == nil)
        w.model.setSymbol(.hammer)
        #expect(try #require(w.model.save()).name == "Theirs")
    }

    @Test func bothChangedAlikeAsksNothing() throws {
        let w = try World()
        w.model.setName("Same")
        try w.receive { $0.name = "Same" }
        #expect(!w.model.isDirty && w.model.notice == nil)
    }

    @Test func onlySizesFocusAndActiveTabNeverAsk() throws {
        let w = try World { $0.layout = .preset(.horizontalSplit) }
        var update = try #require(w.model.draft)
        update.layout.splitFractions = [[0.3, 0.7]]
        update.layout.focusedSlot = 1
        w.model.requestNavigation(.newDraft(update))
        try w.receive {
            $0.layout.splitFractions = [[0.6, 0.4]]
            $0.name = "Theirs"
        }
        #expect(w.model.conflicts.isEmpty)
        let saved = try #require(w.model.save())
        #expect(saved.name == "Theirs")
        #expect(saved.layout.splitFractions == [[0.3, 0.7]])
    }

    @Test func aFolderHereAndACommandThereIsOneQuestion() throws {
        let w = try World([ProjectTab(title: "one", startupCommand: "make")])
        w.model.setTabDirectory(0, "web")
        try w.receive { $0.layout = World.layout([ProjectTab(title: "one", startupCommand: "make test")]) }
        #expect(w.model.save() == nil)
        let conflict = try #require(w.model.pendingConflict)
        #expect(conflict.groups == [.tabFolderAndCommand(slot: 0, tab: 0)])
        #expect(ProjectEditorViewModel.message(for: conflict).contains("a Tab's folder and startup command"))
        #expect(conflict.lostCommands == ["make test"])
        w.answer(.useSaved)
        #expect(w.draftTabs == [ProjectTab(title: "one", startupCommand: "make test")])
        #expect(!w.model.isDirty)
    }

    /// An ordinary edit, not an Update: the other Mac's command is named
    /// before Keep Mine removes it.
    @Test func bothChangedTheLayoutBeyondMatchingAsksAndNamesTheCommands() throws {
        let w = try World([ProjectTab(), ProjectTab()])
        w.model.setTabTitle(0, "mine")
        try w.receive { $0.layout = World.layout([ProjectTab(), ProjectTab(), ProjectTab(title: "server", startupCommand: "npm start")]) }
        #expect(w.model.notice == .conflict([.layout]))
        #expect(w.model.validate().warnings[.startupCommands]?.contains("npm start") == true)
        #expect(w.model.save() == nil)
        let conflict = try #require(w.model.pendingConflict)
        #expect(conflict.lostCommands == ["npm start"])
        #expect(ProjectEditorViewModel.message(for: conflict).contains("Keep Mine removes these startup commands of the saved Project: \u{201C}npm start\u{201D}"))
        w.answer(.keepMine)
        #expect(try w.stored().layout.panes[0].tabs == [ProjectTab(title: "mine"), ProjectTab()])
    }

    /// A clean editor, or an edit elsewhere, never warns about commands.
    @Test func noCommandIsReportedWithoutALayoutConflict() throws {
        let w = try World([ProjectTab(title: "one", startupCommand: "make")])
        w.model.setTabCommand(0, "")
        try w.receive { $0.symbol = .hammer }
        #expect(w.model.validate().warnings[.startupCommands] == nil)
        #expect(try #require(w.model.save()).startupCommands.isEmpty)
    }

    @Test func theQuestionFollowsAChangeThatArrivesWhileItIsUp() throws {
        let w = try renamedTwice()
        w.model.setSymbol(.hammer)
        w.model.save()
        try w.receive {
            $0.name = "Theirs again"
            $0.symbol = .tools
        }
        #expect(w.model.pendingConflict?.projectName == "Theirs again")
        #expect(w.model.pendingConflict?.groups == [.name, .symbol])
    }

    // MARK: - A conflict keeps its Tab

    private func tab(_ title: String, _ folder: String, _ command: String?) -> ProjectTab {
        ProjectTab(title: title, workingDirectory: folder, startupCommand: command)
    }

    @Test func aConflictFollowsItsTabWhenAnotherIsAddedBeforeIt() throws {
        let b = tab("b", "web", "npm")
        let w = try World([tab("a", ".", "make"), b])
        w.model.setTabCommand(0, "mine")
        try w.receive { $0.layout = World.layout([tab("a", ".", "theirs"), b]) }
        #expect(w.model.openConflicts == [.tabFolderAndCommand(slot: 0, tab: 0)])
        try w.receive { $0.layout = World.layout([tab("n", "new", "new"), tab("a", ".", "theirs"), b]) }
        #expect(w.draftTabs == [tab("n", "new", "new"), tab("a", ".", "mine"), b])
        #expect(w.model.openConflicts == [.tabFolderAndCommand(slot: 0, tab: 1)])
        #expect(w.model.save() == nil)
        #expect(w.model.pendingConflict?.lostCommands == ["theirs"])
        w.answer(.useSaved)
        #expect(w.draftTabs[1] == tab("a", ".", "theirs"))
    }

    /// The titles differ, so nothing names the Tab certainly any more.
    @Test func aConflictWhoseTabCantBeFollowedIsAboutTheLayout() throws {
        let w = try World([tab("a", ".", "make"), tab("b", "web", "npm")])
        w.model.setTabTitle(1, "mine")
        try w.receive { $0.layout = World.layout([tab("a", ".", "make"), tab("theirs", "web", "npm")]) }
        #expect(w.model.openConflicts == [.tabTitle(slot: 0, tab: 1)])
        try w.receive { $0.layout = World.layout([tab("theirs", "web", "npm")]) }
        #expect(!w.model.openConflicts.isEmpty)
        #expect(w.model.save() == nil)
        #expect(w.model.pendingConflict != nil)
    }

    /// The user removes the Tab before it, and then the other Mac does too.
    @Test func aConflictSurvivesTheUsersOwnRearranging() throws {
        let a = tab("a", ".", "make")
        let w = try World([a, tab("b", "web", "npm")])
        w.model.setTabCommand(1, "mine")
        try w.receive { $0.layout = World.layout([a, tab("b", "web", "theirs")]) }
        w.model.removeTab(at: 0)
        #expect(w.model.openConflicts == [.layout])
        try w.receive { $0.layout = World.layout([tab("b", "web", "theirs")]) }
        #expect(w.model.save() == nil)
        #expect(w.model.pendingConflict?.lostCommands == ["theirs"])
    }

    // MARK: - An answer is for the question that was shown

    @Test func keepMineAsksAgainAboutWhatWasNotShown() throws {
        let w = try renamedTwice()
        w.model.setSymbol(.hammer)
        w.model.save()
        try w.writeFile { $0.symbol = .tools }
        w.answer(.keepMine)
        #expect(w.model.pendingConflict?.groups == [.name, .symbol])
        #expect(try w.stored().name == "Theirs")
        w.answer(.cancel)
        #expect(w.model.save() == nil)
        #expect(w.model.pendingConflict?.groups == [.name, .symbol], "Cancel forgets nothing")
        w.answer(.keepMine)
        #expect(try w.stored().name == "Mine")
        #expect(try w.stored().symbol == .hammer)
    }

    /// The same part, but another saved value than the one the user saw.
    @Test func anAnswerToAnOlderQuestionChangesNothing() throws {
        for choice in [ProjectEditorConflictChoice.keepMine, .useSaved] {
            let w = try renamedTwice()
            var shown: [ProjectEditorConflict] = []
            w.model.presentConflict = { shown.append($0) }
            w.model.save()
            let first = try #require(shown.first)
            try w.receive { $0.name = "Theirs again" }
            #expect(shown.count == 1, "the open question isn't replaced")
            w.model.resolveConflict(choice, for: first)
            #expect(try w.stored().name == "Theirs again")
            #expect(w.model.draft?.name == "Mine")
            #expect(shown.map(\.projectName) == ["Theirs", "Theirs again"])
        }
    }

    @Test func aChangeOfAnotherPartDoesNotAskAgain() throws {
        let w = try renamedTwice()
        w.model.save()
        let shown = try #require(w.model.pendingConflict)
        try w.receive { $0.symbol = .hammer }
        w.model.resolveConflict(.keepMine, for: shown)
        #expect(w.model.pendingConflict == nil)
        #expect(try w.stored().name == "Mine")
        #expect(try w.stored().symbol == .hammer)
    }

    @Test func aFailedSaveKeepsTheConflict() throws {
        let w = try renamedTwice()
        w.model.save()
        let folder = w.fixture.projectsFile.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        w.answer(.keepMine)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        #expect(w.model.saveError != nil)
        #expect(try w.stored().name == "Theirs")
        #expect(w.model.save() == nil)
        #expect(w.model.pendingConflict?.groups == [.name])
    }

    @Test func theAlertNamesTheConflictAndHasNoDefaultButton() throws {
        let w = try renamedTwice()
        w.model.save()
        let alert = ProjectConflictAlert.makeAlert(for: try #require(w.model.pendingConflict))
        #expect(alert.messageText.contains("Theirs"))
        #expect(alert.buttons.map(\.title) == ["Keep Mine", "Use the Saved Ones", "Cancel"])
        #expect(alert.buttons.map(\.keyEquivalent) == ["", "", "\u{1b}"])
        #expect(ProjectConflictAlert.choice(for: .alertFirstButtonReturn) == .keepMine)
        #expect(ProjectConflictAlert.choice(for: .alertSecondButtonReturn) == .useSaved)
        #expect(ProjectConflictAlert.choice(for: .alertThirdButtonReturn) == .cancel)
        #expect(ProjectConflictAlert.choice(for: .abort) == nil)
    }

    // MARK: - What waits behind the question

    @Test func keepMineGoesOnToAnotherProject() throws {
        let w = try renamedTwice()
        let other = w.fixture.project(name: "Other", background: nil)
        try w.projects.upsert(other)
        w.model.requestSelect(other.id)
        w.model.resolveUnsaved(.save)
        #expect(w.model.pendingNavigation == nil)
        #expect(w.model.pendingConflict?.navigation == .select(other.id))
        #expect(w.model.selectedID == w.project.id)
        w.answer(.keepMine)
        #expect(try w.stored().name == "Mine")
        #expect(w.model.selectedID == other.id)
    }

    @Test func keepMineGoesOnToAWaitingUpdate() throws {
        let w = try World()
        let session = try w.store.openProject(id: w.project.id, mode: .openNew, contentFactory: noContent).session
        w.model.setName("Mine")
        try w.receive { $0.name = "Theirs" }
        let update = SaveSessionAsProject.draft(for: session, destination: .update(w.project.id), store: w.store)
        w.model.requestNavigation(.newDraft(update))
        w.model.resolveUnsaved(.save)
        #expect(w.model.pendingConflict != nil)
        w.answer(.keepMine)
        #expect(w.model.draft?.sessionSource != nil, "the update is shown")
        #expect(w.model.draft?.name == "Mine")
        #expect(w.model.pendingConflict == nil)
    }

    @Test func anUpdateOverTheOtherMacsNewTabKeepsIt() throws {
        let w = try World([ProjectTab(title: "one")])
        let session = try w.store.openProject(id: w.project.id, mode: .openNew, contentFactory: noContent).session
        w.model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .update(w.project.id), store: w.store)))
        try w.receive { $0.layout = World.layout([ProjectTab(title: "one"), ProjectTab(title: "server", startupCommand: "npm start")]) }
        #expect(try #require(w.model.save()).startupCommands.map(\.command) == ["npm start"])
    }

    @Test func closingWaitsForTheAnswer() throws {
        let w = try renamedTwice()
        var closed = 0
        w.model.closeWindow = { closed += 1 }
        w.model.requestNavigation(.closeWindow)
        w.model.resolveUnsaved(.save)
        #expect(closed == 0)
        w.answer(.useSaved)
        #expect(closed == 0, "the user sees what was taken first")
        w.model.setSymbol(.hammer)
        w.model.requestNavigation(.closeWindow)
        w.model.resolveUnsaved(.save)
        #expect(closed == 1)
    }

    private func quitting(_ w: World) -> () -> [Bool] { quitting(w.model) }

    /// `beforeSave` runs once the quit's first question is up.
    private func quitting(_ model: ProjectEditorViewModel, beforeSave: () -> Void = {}) -> () -> [Bool] {
        final class Replies { var values: [Bool] = [] }
        let replies = Replies()
        model.requestQuit { replies.values.append($0) }
        beforeSave()
        model.resolveUnsaved(.save)
        return { replies.values }
    }

    @Test func aQuitIsAnsweredOnceByEachChoice() throws {
        for (choice, answer) in [(ProjectEditorConflictChoice.keepMine, true), (.useSaved, false), (.cancel, false)] {
            let w = try renamedTwice()
            let replies = quitting(w)
            #expect(replies().isEmpty, "the quit waits for the second question")
            w.answer(choice)
            #expect(replies() == [answer])
            #expect(try w.stored().name == (answer ? "Mine" : "Theirs"))
        }
    }

    /// The answer leads to another question, and each is answered at once.
    @Test func aQuitIsAnsweredByAQuestionThatAsksTwice() throws {
        let w = try renamedTwice()
        w.model.setSymbol(.hammer)
        var asked: [Set<ProjectRebaseGroup>] = []
        w.model.presentConflict = { [model = w.model] conflict in
            asked.append(conflict.groups)
            if asked.count == 1 {
                #expect(throws: Never.self) { try w.writeFile { $0.symbol = .tools } }
            }
            model.resolveConflict(.keepMine, for: conflict)
        }
        let replies = quitting(w)
        #expect(asked == [[.name], [.name, .symbol]])
        #expect(replies() == [true])
        #expect(try w.stored().name == "Mine")
    }

    @Test func anAnswerAfterTheQuestionIsGoneStillAnswersTheQuit() throws {
        let w = try renamedTwice()
        let replies = quitting(w)
        let shown = try #require(w.model.pendingConflict)
        w.model.abandonQuit()
        w.model.resolveConflict(.keepMine, for: shown)
        #expect(replies() == [false], "once")
        #expect(try w.stored().name == "Theirs")
    }

    @Test func closingTheWindowOrQuittingAgainDuringTheQuestionAnswersTheQuit() throws {
        let closing = try renamedTwice()
        let closed = quitting(closing)
        closing.model.abandonQuit()
        #expect(closed() == [false])
        #expect(closing.model.pendingConflict == nil)

        let again = try renamedTwice()
        let first = quitting(again)
        var second: [Bool] = []
        again.model.requestQuit { second.append($0) }
        #expect(first() == [false])
        #expect(second == [false])
        #expect(again.model.pendingConflict == nil)
    }

    @Test func anotherNavigationReplacesTheQuestionAndTheChordDoesNot() throws {
        let w = try renamedTwice()
        w.model.save()
        w.model.requestNewProjectFromShortcut()
        #expect(w.model.pendingConflict != nil && w.model.pendingNavigation == nil)
        var dismissed = 0
        w.model.dismissConflict = { dismissed += 1 }
        w.model.requestNavigation(.closeWindow)
        #expect(w.model.pendingConflict == nil && w.model.pendingNavigation == .closeWindow)
        #expect(dismissed == 1)
    }

    @Test func anInvalidDraftSaysSoBeforeItAsks() throws {
        let w = try renamedTwice()
        w.model.setName("")
        #expect(w.model.save() == nil)
        #expect(w.model.pendingConflict == nil)
        #expect(w.model.saveError != nil)
    }

    /// The Project is deleted elsewhere after the user made the draft equal to
    /// it, so there is nothing left to ask.
    @Test func aQuestionThatLosesItsProjectAnswersTheQuit() throws {
        let w = try renamedTwice()
        let replies = quitting(w)
        try w.receive { $0.name = "Mine" }
        #expect(!w.model.isDirty)
        w.deleteElsewhere()
        #expect(w.model.pendingConflict == nil && w.model.draft == nil)
        #expect(replies() == [false])
    }

    // MARK: - A program's draft that waits behind the question (#1047)

    /// The user edits, a program's draft waits, and Save asks about a conflict.
    private func reviewWaiting() throws -> (w: World, waiting: ProjectDraft, ends: () -> [String]) {
        final class Ends { var values: [String] = [] }
        let w = try renamedTwice(), ends = Ends()
        let waiting = ProjectDraft(name: "From a program", rootPath: w.fixture.root.path, color: .teal)
        let review = ProjectReview { end in
            if case .saved(let project) = end { ends.values.append("saved \(project.name)") } else { ends.values.append("closed") }
        }
        w.model.requestNavigation(.newDraft(waiting, review: review))
        w.model.resolveUnsaved(.save)
        #expect(w.model.pendingConflict != nil)
        #expect(ends.values.isEmpty, "it waits for the answer")
        return (w, waiting, { ends.values })
    }

    @Test(arguments: [ProjectEditorConflictChoice.cancel, .useSaved])
    func aWaitingReviewEndsWhenTheAnswerDoesNotGoOn(_ choice: ProjectEditorConflictChoice) throws {
        let (w, _, ends) = try reviewWaiting()
        w.answer(choice)
        #expect(ends() == ["closed"])
        #expect(w.model.selectedID == w.project.id)
        w.model.abandonReviews()
        #expect(ends() == ["closed"], "once")
    }

    @Test func keepMineShowsTheWaitingDraftWhichThenEndsOnce() throws {
        let (w, waiting, ends) = try reviewWaiting()
        w.answer(.keepMine)
        #expect(try w.stored().name == "Mine")
        #expect(w.model.draft?.id == waiting.id && ends().isEmpty)
        #expect(w.model.save() != nil)
        #expect(ends() == ["saved From a program"])
        w.model.abandonReviews()
        #expect(ends() == ["saved From a program"])
    }

    /// The conflict isn't the only thing Keep Mine can fail on.
    @Test func aWaitingReviewEndsWhenKeepMineCannotSave() throws {
        let (w, _, ends) = try reviewWaiting()
        w.deleteElsewhere()
        w.answer(.keepMine)
        #expect(ends() == ["closed"])
    }

    @Test func aWaitingReviewEndsWhenTheQuestionIsReplaced() throws {
        let (w, _, ends) = try reviewWaiting()
        w.model.requestNavigation(.closeWindow)
        #expect(ends() == ["closed"])
        #expect(w.model.pendingConflict == nil && w.model.pendingNavigation == .closeWindow)
    }

    @Test func aWaitingReviewEndsWithTheWindow() throws {
        let (w, _, ends) = try reviewWaiting()
        w.model.abandonQuit()
        #expect(ends().isEmpty)
        w.model.abandonReviews()
        #expect(ends() == ["closed"])
        #expect(w.model.pendingConflict == nil)
    }

    // MARK: - A change between Save's two reads of the file

    /// A Project open in the editor, whose file another program changes just
    /// before chosen reads of it.
    @MainActor
    private final class Race {
        let fixture: ProjectBackgroundFixture
        let store: ProjectStore
        let model: ProjectEditorViewModel
        let id: UUID
        private let reads: Reads

        final class Reads {
            var count = 0
            var before: [Int: @MainActor () throws -> Void] = [:]
        }

        init(layout: ProjectLayout = .preset(.singlePane)) throws {
            fixture = try ProjectBackgroundFixture()
            let reads = Reads()
            self.reads = reads
            store = ProjectStore(fileURL: fixture.projectsFile, readFile: { url in
                reads.count += 1
                try reads.before[reads.count]?()
                return try Data(contentsOf: url)
            })
            let project = fixture.project(name: "Site", background: nil, layout: layout)
            id = project.id
            try store.upsert(project)
            model = ProjectEditorViewModel(store: store, initialSelection: id, folders: .allPresent())
        }

        var stored: Project? { store.project(id: id) }
        var inFile: Project? { ProjectStore(fileURL: fixture.projectsFile).project(id: id) }

        /// `reads` counts from the next one: 1 is Save's first, 2 the one
        /// before it writes.
        func change(before numbers: [Int], _ change: @escaping @MainActor (inout Project, Int) -> Void) {
            let (start, file, id) = (reads.count, fixture.projectsFile, id)
            reads.before = [:]
            for number in numbers {
                reads.before[start + number] = {
                    let other = ProjectStore(fileURL: file)
                    var theirs = try #require(other.project(id: id))
                    change(&theirs, number)
                    try other.upsert(theirs)
                }
            }
        }

        func delete(before number: Int) {
            let (file, id) = (fixture.projectsFile, id)
            reads.before = [reads.count + number: { try ProjectStore(fileURL: file).delete(id: id) }]
        }

        func readsDuring(_ action: () -> Void) -> Int {
            let start = reads.count
            action()
            return reads.count - start
        }
    }

    @Test func aWriteBetweenTheTwoReadsIsAskedAbout() throws {
        let r = try Race()
        r.model.setName("Mine")
        r.change(before: [2]) { project, _ in
            project.name = "Theirs"
            project.symbol = .hammer
        }
        #expect(r.model.save() == nil)
        #expect(r.model.pendingConflict?.groups == [.name])
        #expect(r.model.pendingConflict?.projectName == "Theirs")
        #expect(r.inFile?.name == "Theirs", "nothing was written")
        r.model.resolveConflict(.keepMine, for: try #require(r.model.pendingConflict))
        #expect(r.inFile?.name == "Mine")
        #expect(r.inFile?.symbol == .hammer)
    }

    @Test func aWriteOfAnotherPartBetweenTheTwoReadsIsKept() throws {
        let r = try Race()
        r.model.setName("Mine")
        r.change(before: [2]) { project, _ in project.symbol = .hammer }
        let saved = try #require(r.model.save())
        #expect(saved.name == "Mine" && saved.symbol == .hammer)
        #expect(r.inFile?.name == "Mine" && r.inFile?.symbol == .hammer)
        #expect(r.model.pendingConflict == nil && !r.model.isDirty)
    }

    /// Another program that writes before every read. Save tries twice.
    @Test func aProjectThatKeepsChangingIsNotSaved() throws {
        let r = try Race()
        r.model.setName("Mine")
        let symbols: [ProjectSymbol] = [.hammer, .tools]
        r.change(before: [2, 4]) { project, number in
            project.symbol = symbols[number / 2 - 1]
            if number == 4 { project.name = "Theirs" }
        }
        let reads = r.readsDuring { #expect(r.model.save() == nil) }
        #expect(reads == 4)
        #expect(r.inFile?.name == "Theirs" && r.inFile?.symbol == .tools, "nothing was written")
        #expect(r.model.saveError?.contains("Save again") == true)
        #expect(r.model.pendingConflict == nil)

        #expect(r.model.save() == nil)
        #expect(r.model.pendingConflict?.groups == [.name], "the next Save asks about the real conflict")
        #expect(r.model.saveError == nil)
        r.model.resolveConflict(.keepMine, for: try #require(r.model.pendingConflict))
        #expect(r.inFile?.name == "Mine" && r.inFile?.symbol == .tools)
    }

    /// Before Save's own read, or between it and the one before the write.
    @Test(arguments: [1, 2]) func aProjectDeletedDuringTheSaveIsNotAddedAgain(before read: Int) throws {
        let r = try Race()
        r.model.setName("Mine")
        let replies = quitting(r.model) { r.delete(before: read) }
        #expect(replies() == [false])
        #expect(r.inFile == nil && r.stored == nil)
        #expect(r.model.notice == .deleted && r.model.draft?.name == "Mine")
        #expect(try #require(r.model.save()).name == "Mine", "the next Save adds it again")
        #expect(r.inFile?.name == "Mine")
    }

    /// The tombstone is in iCloud, and the store hasn't merged it.
    @Test func aSharedProjectDeletedWithTheSaveIsNotAddedAgain() throws {
        let w = try World()
        w.model.setName("Mine")
        let replies = quitting(w.model) {
            w.backend.receive([w.project.id: .tombstone(deletedAt: Date().addingTimeInterval(3_600))])
            #expect(w.projects.project(id: w.project.id) != nil, "not merged yet")
        }
        #expect(replies() == [false])
        #expect(w.projects.project(id: w.project.id) == nil)
        #expect(w.model.notice == .deleted)
        #expect(try #require(w.model.save()).name == "Mine")
    }

    /// Deleted while the question is up: Keep Mine isn't a wish to add it again.
    @Test func keepMineAfterADeletionAddsNothing() throws {
        let w = try renamedTwice()
        let replies = quitting(w)
        w.deleteElsewhere()
        w.answer(.keepMine)
        #expect(replies() == [false])
        #expect(w.projects.project(id: w.project.id) == nil)
        #expect(w.model.notice == .deleted)
        #expect(try #require(w.model.save()).name == "Mine")
    }

    /// "Docs 2" is "Docs" here only while this Mac has another "Docs".
    @Test func aNumberThisMacTakesBackIsNoConflict() throws {
        let w = try World()
        let own = w.fixture.project(name: "Docs", background: nil)
        try w.projects.upsert(own)
        var shared = w.fixture.project(name: "Docs", background: nil)
        shared.isShared = true
        shared.modifiedAt = Date()
        w.backend.receive([shared.id: .record(shared.syncRecord(home: NSHomeDirectory()))])
        w.projects.mergeRemote()
        #expect(w.projects.project(id: shared.id)?.name == "Docs 2")
        let model = ProjectEditorViewModel(store: w.projects, initialSelection: shared.id, folders: .allPresent())
        #expect(!model.isDirty)
        model.setName("Mine")
        try w.projects.delete(id: own.id)
        w.projects.mergeRemote()
        #expect(w.projects.project(id: shared.id)?.name == "Docs")
        #expect(model.openConflicts.isEmpty)
        #expect(try #require(model.save()).name == "Mine")
        #expect(!model.isDirty)
    }

    /// iCloud has the other Mac's change, and the store hasn't merged it when
    /// the user saves.
    @Test func anICloudChangeThatArrivesWithTheSaveIsAskedAbout() throws {
        let w = try World()
        w.model.setName("Mine")
        var record = try w.stored().syncRecord(home: NSHomeDirectory())
        record.name = "Theirs"
        record.symbol = .hammer
        record.modifiedAt = Date().addingTimeInterval(60)
        w.backend.receive([record.id: .record(record)])
        #expect(try w.stored().name == "Site", "not merged yet")
        #expect(w.model.save() == nil)
        #expect(w.model.pendingConflict?.groups == [.name])
        #expect(try w.stored().name == "Theirs")
        w.answer(.keepMine)
        #expect(try w.stored().name == "Mine")
        #expect(try w.stored().symbol == .hammer)
    }

    /// The same, but it arrives after Save has merged and before it writes.
    @Test(arguments: [false, true]) func anICloudChangeThatArrivesDuringTheSaveIsNotOverwritten(isDeletion: Bool) throws {
        let fixture = try ProjectBackgroundFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        final class Arrival { var act: (@MainActor () -> Void)?; var reads = 0 }
        let arrival = Arrival()
        let store = ProjectStore(fileURL: fixture.projectsFile, backend: backend, readFile: { url in
            // Save reads for itself, for the merge, and before it writes.
            arrival.reads += 1
            if arrival.reads == 3 { arrival.act?() }
            return try Data(contentsOf: url)
        })
        var project = fixture.project(name: "Site", background: nil)
        project.isShared = true
        try store.upsert(project)
        let stored = try #require(store.project(id: project.id))
        let model = ProjectEditorViewModel(store: store, initialSelection: project.id, folders: .allPresent())
        model.setName("Mine")
        var record = stored.syncRecord(home: NSHomeDirectory())
        record.name = "Theirs"
        record.modifiedAt = Date().addingTimeInterval(60)
        var arrived = false
        arrival.act = {
            arrived = true
            backend.receive([record.id: isDeletion ? .tombstone(deletedAt: Date().addingTimeInterval(60)) : .record(record)])
        }
        arrival.reads = 0
        #expect(model.save() == nil)
        #expect(arrived)
        #expect(model.pendingConflict?.groups == (isDeletion ? nil : [.name]))
        #expect(model.notice == (isDeletion ? .deleted : .conflict([.name])))
        #expect(store.project(id: project.id)?.name == (isDeletion ? nil : "Theirs"))
    }

    /// Only sizes were edited, which are never asked about.
    @Test func aProjectThatKeepsChangingWithNothingToAskCancelsTheQuit() throws {
        let r = try Race(layout: .preset(.horizontalSplit))
        var update = try #require(r.model.draft)
        update.layout.splitFractions = [[0.3, 0.7]]
        r.model.requestNavigation(.newDraft(update))
        #expect(r.model.isDirty)
        var replies: [Bool] = []
        r.model.requestQuit { replies.append($0) }
        r.change(before: [2, 4]) { project, number in project.name = "Theirs \(number)" }
        r.model.resolveUnsaved(.save)
        #expect(r.model.pendingConflict == nil && r.model.saveError != nil)
        #expect(replies == [false])
        #expect(r.inFile?.name == "Theirs 4" && r.stored?.name == "Theirs 4")
        #expect(try #require(r.model.save()).layout.splitFractions == [[0.3, 0.7]])
    }
}
