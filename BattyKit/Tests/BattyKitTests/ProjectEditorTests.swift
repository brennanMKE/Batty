// ProjectEditorTests.swift

import AppKit
import BattyXPCCore
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import BattyKit

@MainActor
private final class EditorFixture {
    let base: URL
    let root: URL
    let projectsFile: URL
    let cacheFile: URL

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-editor-\(UUID().uuidString)")
        root = base.appendingPathComponent("root")
        projectsFile = base.appendingPathComponent("projects.json")
        cacheFile = base.appendingPathComponent("cache.json")
        for sub in ["", "src", "docs", "repo", "web/app"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        try Data("not a folder".utf8).write(to: base.appendingPathComponent("file.txt"))
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    var filePath: String { base.appendingPathComponent("file.txt").path }

    /// The store stamps every saved definition with this instant, and the
    /// fixture Projects carry it, so a stored Project equals its fixture.
    static let stamp = Date(timeIntervalSince1970: 1_750_000_000)

    func store() -> ProjectStore { ProjectStore(fileURL: projectsFile, clock: { Self.stamp }) }

    func reloaded() -> ProjectStore { ProjectStore(fileURL: projectsFile, clock: { Self.stamp }) }

    /// Deliberately non-default everywhere: color, layout, kinds, Tabs,
    /// toggle, approval hash and date.
    func richProject(name: String = "Rich", approved: String? = nil) -> Project {
        var layout = ProjectLayout.preset(.mainLeftTwoRight, kinds: [.terminal, .gitStatus, .terminal])
        layout.root = layout.root.withPanes([
            .terminal(tabs: [
                ProjectTab(title: "build", workingDirectory: "src", startupCommand: "./build.sh"),
                ProjectTab(title: "shell", workingDirectory: ".", startupCommand: nil),
            ]),
            ProjectPane(kind: .gitStatus, repositoryPath: "repo"),
            .terminal(tabs: [ProjectTab(title: "claude", workingDirectory: "docs", startupCommand: "claude")]),
        ])
        return Project(
            name: name, rootPath: root.path, color: .violet, symbol: .chip, layout: layout,
            runStartupCommandsOnOpen: false, approvedCommandsHash: approved,
            lastOpenedAt: Date(timeIntervalSince1970: 1_700_000_000), modifiedAt: Self.stamp)
    }

    func simpleProject(name: String) -> Project {
        Project(name: name, rootPath: root.path, color: .teal, modifiedAt: Self.stamp)
    }

    func model(
        store: ProjectStore,
        selecting id: UUID? = nil,
        browsing: Bool = false,
        defaultRoot: String? = nil,
        suggestion: String? = nil
    ) -> ProjectEditorViewModel {
        // Most tests want a loaded Project, as Edit… gives; `browsing` opens
        // the way Projects… does, with nothing selected.
        ProjectEditorViewModel(
            store: store,
            initialSelection: id ?? (browsing ? nil : store.projects.first?.id),
            folders: .unhurried(),
            defaultRoot: { defaultRoot },
            suggestName: { _ in suggestion }
        )
    }
}

// MARK: - Geometry

@MainActor
struct ProjectLayoutEditingTests {
    @Test(arguments: PaneLayout.allCases)
    func presetTopologyFramesMatchTheHandWrittenThumbnailGeometry(layout: PaneLayout) {
        let derived = ProjectLayout.preset(layout).slotFrames
        let handWritten = layout.layoutPanes.map(\.frame)
        #expect(derived.count == handWritten.count)
        for (a, b) in zip(derived, handWritten) {
            #expect(abs(a.minX - b.minX) < 0.0001 && abs(a.minY - b.minY) < 0.0001)
            #expect(abs(a.width - b.width) < 0.0001 && abs(a.height - b.height) < 0.0001)
        }
    }

    @Test func nestedCustomTopologyGetsEqualSharesOfItsParent() {
        let leaf = ProjectLayoutNode.pane(.terminal())
        let node = ProjectLayoutNode.split(direction: .horizontal, children: [
            leaf,
            .split(direction: .vertical, children: [leaf, leaf, leaf]),
        ])
        let frames = node.slotFrames
        #expect(frames.count == 4)
        #expect(frames[0] == CGRect(x: 0, y: 0, width: 0.5, height: 1))
        #expect(abs(frames[2].minY - 1.0 / 3.0) < 0.0001)
        #expect(abs(frames[3].height - 1.0 / 3.0) < 0.0001)
        #expect(frames[3].minX == 0.5)
    }

    @Test func arrowNavigationFollowsGeometry() {
        let frames = ProjectLayout.preset(.mainTopTwoBottom).slotFrames
        #expect(ProjectLayoutGeometry.neighbor(of: 0, in: frames, toward: .down) == 1)
        #expect(ProjectLayoutGeometry.neighbor(of: 1, in: frames, toward: .right) == 2)
        #expect(ProjectLayoutGeometry.neighbor(of: 2, in: frames, toward: .left) == 1)
        #expect(ProjectLayoutGeometry.neighbor(of: 1, in: frames, toward: .up) == 0)
        #expect(ProjectLayoutGeometry.neighbor(of: 2, in: frames, toward: .up) == 0)
        #expect(ProjectLayoutGeometry.neighbor(of: 0, in: frames, toward: .up) == nil)
        #expect(ProjectLayoutGeometry.neighbor(of: 0, in: frames, toward: .left) == nil)
        #expect(ProjectLayoutGeometry.neighbor(of: 2, in: frames, toward: .right) == nil)
        #expect(ProjectLayoutGeometry.neighbor(of: 9, in: frames, toward: .left) == nil)
    }

    @Test func positionDescriptions() {
        let tops = ProjectLayout.preset(.mainTopTwoBottom).slotFrames.map(ProjectLayoutGeometry.positionDescription(of:))
        #expect(tops == ["Top", "Bottom left", "Bottom right"])
        #expect(ProjectLayoutGeometry.positionDescription(of: ProjectLayout.preset(.singlePane).slotFrames[0]) == "Whole window")
        let rows = ProjectLayout.preset(.threeRows).slotFrames.map(ProjectLayoutGeometry.positionDescription(of:))
        #expect(rows == ["Top", "Middle", "Bottom"])
        let columns = ProjectLayout.preset(.threeColumns).slotFrames.map(ProjectLayoutGeometry.positionDescription(of:))
        #expect(columns == ["Left", "Middle", "Right"])
    }

    @Test func withPanesKeepsStructureAndReplacesBySlot() {
        let layout = ProjectLayout.preset(.twoByTwoGrid)
        let replaced = layout.root.withPanes([.terminal(tabs: [ProjectTab(title: "one")]), ProjectPane(kind: .systemMetrics)])
        #expect(replaced.panes[0].tabs[0].title == "one")
        #expect(replaced.panes[1].kind == .systemMetrics)
        #expect(replaced.panes[2] == layout.root.panes[2])
        #expect(replaced.slotFrames == layout.root.slotFrames)
    }
}

// MARK: - View model: save, cancel, open

@MainActor
struct ProjectEditorSaveTests {
    @Test func saveWhileTheFileCannotBeReadShowsWhyAndKeepsTheDraft() throws {
        let fixture = try EditorFixture()
        try fixture.store().upsert(fixture.simpleProject(name: "Kept"))
        let bytes = try Data(contentsOf: fixture.projectsFile)
        let gate = ProjectFileReadGate()
        gate.failure = ProjectFileReadGate.cocoaReadError(posix: .EIO)
        let store = ProjectStore(fileURL: fixture.projectsFile, clock: { EditorFixture.stamp }, readFile: { try gate.read($0) })
        let model = fixture.model(store: store)
        model.requestNewProject()
        model.setName("New")
        model.setRootPath(fixture.root.path)
        #expect(model.unreadableFilePath == fixture.projectsFile.path)

        #expect(model.save() == nil)

        #expect(model.saveError?.contains(fixture.projectsFile.path) == true)
        #expect(model.draft?.name == "New")
        #expect(try Data(contentsOf: fixture.projectsFile) == bytes)
    }

    @Test func saveWritesExactlyTheEditedProjectAndNothingBefore() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let target = fixture.richProject(name: "Rich", approved: "approved-hash")
        let neighbour = fixture.simpleProject(name: "Neighbour")
        try store.upsert(target)
        try store.upsert(neighbour)
        let before = try Data(contentsOf: fixture.projectsFile)

        let model = fixture.model(store: store, selecting: target.id)
        model.setName("Renamed")
        model.setColor(.cyan)
        model.setRunStartupCommandsOnOpen(true)
        model.selectSlot(0)
        model.setTabCommand(0, "./build.sh --fast")
        model.addTab()
        model.setTabTitle(2, "logs")
        model.selectSlot(1)
        model.setRepositoryPath("docs")

        #expect(model.isDirty)
        #expect(try Data(contentsOf: fixture.projectsFile) == before)
        #expect(fixture.reloaded().project(id: target.id) == target)

        let saved = try #require(model.save())

        var expected = target
        expected.name = "Renamed"
        expected.color = .cyan
        expected.runStartupCommandsOnOpen = true
        expected.layout.root = expected.layout.root.mappingPanes { slot, pane in
            var edited = pane
            if slot == 0 {
                edited.tabs[0].startupCommand = "./build.sh --fast"
                edited.tabs.append(ProjectTab(title: "logs"))
            }
            if slot == 1 { edited.repositoryPath = "docs" }
            return edited
        }
        #expect(Date.isLater(saved.modifiedAt, than: target.modifiedAt), "later than the version it was made from, though the clock stood still")
        expected.modifiedAt = saved.modifiedAt
        #expect(saved == expected)
        let reloaded = fixture.reloaded()
        #expect(reloaded.project(id: target.id) == expected)
        #expect(reloaded.project(id: neighbour.id) == neighbour)
        #expect(reloaded.projects.map(\.id) == [target.id, neighbour.id])
        #expect(reloaded.project(id: target.id)?.approvedCommandsHash == "approved-hash")
        #expect(reloaded.project(id: target.id)?.lastOpenedAt == target.lastOpenedAt)
        #expect(!model.isDirty)
    }

    @Test func saveKeepsTheApprovalAndOpenDateWrittenAfterTheEditorLoaded() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let project = fixture.richProject(name: "Rich", approved: "old-hash")
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)

        var approvedElsewhere = project
        approvedElsewhere.approvedCommandsHash = "new-hash"
        approvedElsewhere.lastOpenedAt = Date(timeIntervalSince1970: 1_800_000_000)
        try store.upsert(approvedElsewhere)

        model.setColor(.cyan)
        let saved = try #require(model.save())

        #expect(saved.approvedCommandsHash == "new-hash")
        #expect(saved.lastOpenedAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(saved.color == .cyan)
        let reloaded = try #require(fixture.reloaded().project(id: project.id))
        #expect(reloaded.approvedCommandsHash == "new-hash")
        #expect(reloaded.lastOpenedAt == Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func revertWritesNothingAndKeepsTheWindowOpen() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let project = fixture.richProject()
        try store.upsert(project)
        let before = try Data(contentsOf: fixture.projectsFile)

        let model = fixture.model(store: store, selecting: project.id)
        var closed = 0
        model.closeWindow = { closed += 1 }
        model.setName("Scratch")
        model.setTabCommand(0, "rm -rf nothing")
        #expect(model.isDirty)
        #expect(model.canRevert)

        model.revert()

        #expect(closed == 0)
        #expect(try Data(contentsOf: fixture.projectsFile) == before)
        #expect(fixture.reloaded().project(id: project.id) == project)
        #expect(model.draft?.name == "Rich")
        #expect(!model.isDirty)
        #expect(!model.canRevert)
    }

    @Test func revertIsUnavailableForANewProjectAndLeavesNoFile() throws {
        let fixture = try EditorFixture()
        let model = fixture.model(store: fixture.store(), defaultRoot: fixture.root.path, suggestion: "Fresh")
        model.requestNewProject()
        #expect(model.isNewDraft)
        model.setName("Typed")
        #expect(!model.canRevert)
        model.revert()
        #expect(model.draft?.name == "Typed")
        #expect(model.isNewDraft)
        #expect(!FileManager.default.fileExists(atPath: fixture.projectsFile.path))
    }

    @Test func openAfterSaveOpensTheStoredProjectAndKeepsTheWindow() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let project = fixture.richProject()
        try store.upsert(project)

        let model = fixture.model(store: store, selecting: project.id)
        var events: [String] = []
        var storedNameWhenOpened: String?
        model.closeWindow = { events.append("close") }
        model.openProject = { id in
            events.append("open:\(id == project.id)")
            storedNameWhenOpened = store.project(id: id)?.name
        }
        model.setName("Opened")

        #expect(model.save() != nil)
        #expect(model.canOpen)
        model.openSelected()

        #expect(events == ["open:true"])
        #expect(storedNameWhenOpened == "Opened")
        #expect(fixture.reloaded().project(id: project.id)?.name == "Opened")
    }

    @Test func openIsUnavailableWhileTheDraftHasUnsavedChanges() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let project = fixture.richProject()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id, defaultRoot: fixture.root.path, suggestion: "Fresh")
        var events: [String] = []
        model.closeWindow = { events.append("close") }
        model.openProject = { _ in events.append("open") }
        #expect(model.canOpen)
        model.setName("Unsaved")

        #expect(!model.canOpen)
        model.openSelected()
        #expect(events.isEmpty)
        #expect(fixture.reloaded().project(id: project.id) == project)

        model.revert()
        model.requestNewProject()
        #expect(model.isNewDraft)
        #expect(!model.canOpen)
        model.openSelected()
        #expect(events.isEmpty)
    }

    @Test func savingAnEditedCommandKeepsTheApprovalHashSoRevertingDoesNotReprompt() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        var project = fixture.richProject()
        project.runStartupCommandsOnOpen = true
        project.approvedCommandsHash = project.startupCommandsHash
        try store.upsert(project)
        let approved = project.startupCommandsHash
        #expect(ProjectStartupTrust.decide(project) == .runWithoutPrompt)

        let model = fixture.model(store: store, selecting: project.id)
        model.selectSlot(0)
        model.setTabCommand(0, "./other.sh")
        let edited = try #require(model.save())
        #expect(edited.approvedCommandsHash == approved)
        #expect(edited.startupCommandsHash != approved)
        #expect(ProjectStartupTrust.decide(edited) == .prompt)

        model.setTabCommand(0, "./build.sh")
        let reverted = try #require(model.save())
        #expect(reverted.approvedCommandsHash == approved)
        #expect(reverted.startupCommandsHash == approved)
        #expect(ProjectStartupTrust.decide(reverted) == .runWithoutPrompt)
    }

    @Test func aNameTakenElsewhereWhileEditingIsCaughtBeforeSaving() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let first = fixture.simpleProject(name: "Alpha")
        try store.upsert(first)
        let model = fixture.model(store: store, defaultRoot: fixture.root.path, suggestion: "Beta")
        model.requestNewProject()
        try store.upsert(fixture.simpleProject(name: "beta"))

        #expect(model.save() == nil)
        #expect(model.saveError != nil)
        #expect(store.projects.count == 2)
    }

    @Test func storeErrorsMapToMessages() {
        #expect(ProjectEditorViewModel.message(for: .emptyName).isEmpty == false)
        #expect(ProjectEditorViewModel.message(for: .duplicateName("X")).contains("X"))
        #expect(ProjectEditorViewModel.message(for: .noFileURL).isEmpty == false)
    }

    @Test func anEditorSaveKeepsSnapshotOnlyFields() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        var project = fixture.richProject(name: "Snapshot")
        project.layout.focusedSlot = 2
        project.layout.splitFractions = [[0.3, 0.7], [0.4, 0.6]]
        project.layout.root = project.layout.root.mappingPanes { slot, pane in
            var pane = pane
            if slot == 0 { pane.activeTab = 1 }
            if slot == 1 { pane.isHidden = true }
            return pane
        }
        project.notificationsMuted = true
        project.paneListExpanded = true
        try store.upsert(project)

        let model = fixture.model(store: store, selecting: project.id)
        model.setName("Renamed")
        let saved = try #require(model.save())

        #expect(saved.layout.focusedSlot == 2)
        #expect(saved.layout.splitFractions == [[0.3, 0.7], [0.4, 0.6]])
        #expect(saved.layout.panes[0].activeTab == 1)
        #expect(saved.layout.panes[1].isHidden)
        #expect(saved.notificationsMuted)
        #expect(saved.paneListExpanded)
    }
}

// MARK: - View model: validation

@MainActor
struct ProjectEditorValidationTests {
    @Test func nameMustBeNonEmptyAndUniqueIgnoringCase() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        try store.upsert(fixture.simpleProject(name: "Alpha"))
        let other = fixture.simpleProject(name: "Other")
        try store.upsert(other)
        let model = fixture.model(store: store, selecting: other.id)

        model.setName("")
        #expect(model.validationIssues[.name] != nil)
        model.setName("   ")
        #expect(model.validationIssues[.name] != nil)
        model.setName("ALPHA")
        #expect(model.validationIssues[.name]?.contains("Alpha") == true)
        #expect(!model.canSave)
        model.setName("Other")
        #expect(model.validationIssues[.name] == nil)
        model.setName("Gamma")
        #expect(model.validationIssues.isEmpty)
    }

    @Test func aLocalProjectWhoseFolderIsMissingCanBeRenamedAndRecolored() async throws {
        let fixture = try EditorFixture()
        var project = fixture.richProject()
        project.rootPath = fixture.base.appendingPathComponent("unplugged").path
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        await model.folderCheck?.value
        #expect(model.validate().warnings[.root] != nil, "the editor knows that the folder is missing")
        #expect(!model.isDirty)

        model.setName("Renamed")
        model.setColor(.teal)
        #expect(model.canSave)
        #expect(model.save() != nil)

        let saved = try #require(fixture.reloaded().project(id: project.id))
        var expected = project
        expected.name = "Renamed"
        expected.color = .teal
        expected.modifiedAt = saved.modifiedAt
        #expect(saved == expected)
        #expect(!FileManager.default.fileExists(atPath: project.rootPath))
    }

    @Test func rootMustBeAbsoluteAndNeedNotExist() async throws {
        let fixture = try EditorFixture()
        let project = fixture.simpleProject(name: "Alpha")
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)

        model.setRootPath("")
        #expect(model.validationIssues[.root] != nil)
        model.setRootPath("relative/path")
        #expect(model.validationIssues[.root] != nil)
        for missing in [fixture.root.appendingPathComponent("missing").path, fixture.filePath] {
            model.setRootPath(missing)
            #expect(model.validationIssues[.root] == nil)
            await model.folderCheck?.value
            #expect(model.validate().warnings[.root] == "This folder isn't on this Mac. The Project can't open here until it is.")
        }
        model.setRootPath(fixture.root.path)
        await model.folderCheck?.value
        #expect(model.validationIssues[.root] == nil)
        #expect(model.validate().warnings[.root] == nil)
        model.setRootPath(fixture.root.path + "/src/..")
        #expect(model.validationIssues[.root] == nil)
        #expect(model.draft?.makeProject().rootPath == fixture.root.path)
    }

    @Test func pathsThatEscapeTheRootAreErrorsWhileMissingFoldersAreWarnings() async throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        model.selectSlot(0)

        model.setTabDirectory(0, "../outside")
        #expect(model.validationIssues[.tabDirectory(slot: 0, tab: 0)] != nil)
        model.setTabDirectory(0, "/etc")
        #expect(model.validationIssues[.tabDirectory(slot: 0, tab: 0)] != nil)
        model.setTabDirectory(0, "src/../../x")
        #expect(model.validationIssues[.tabDirectory(slot: 0, tab: 0)] != nil)
        #expect(!model.canSave)

        model.setTabDirectory(0, "not/created/yet")
        #expect(model.validationIssues[.tabDirectory(slot: 0, tab: 0)] == nil)
        await model.folderCheck?.value
        #expect(model.validationWarnings[.tabDirectory(slot: 0, tab: 0)] != nil)
        #expect(model.isValid)

        model.setTabDirectory(0, fixture.root.path + "/web/app")
        await model.folderCheck?.value
        #expect(model.validationIssues.isEmpty)
        #expect(model.validationWarnings.isEmpty)

        model.selectSlot(1)
        model.setRepositoryPath("../elsewhere")
        #expect(model.validationIssues[.repository(slot: 1)] != nil)
        model.setRepositoryPath("repo")
        #expect(model.validationIssues[.repository(slot: 1)] == nil)
    }

    @Test func commandsThatDeliveryWouldAlterAreRefused() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        model.selectSlot(0)

        model.setTabCommand(0, "echo \u{1B}[31mred")
        #expect(model.validationIssues[.tabCommand(slot: 0, tab: 0)] != nil)
        model.setTabCommand(0, "echo \u{202E}evil")
        #expect(model.validationIssues[.tabCommand(slot: 0, tab: 0)] != nil)
        model.setTabCommand(0, "echo hi")
        #expect(model.validationIssues[.tabCommand(slot: 0, tab: 0)] == nil)
        model.setTabCommand(0, "echo one\necho two")
        #expect(model.validationIssues[.tabCommand(slot: 0, tab: 0)] == nil)
        model.setTabCommand(0, "echo\twith tab")
        #expect(model.validationIssues[.tabCommand(slot: 0, tab: 0)] == nil)
    }

    @Test func invalidDraftCannotBeSaved() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let before = try Data(contentsOf: fixture.projectsFile)
        let model = fixture.model(store: store, selecting: project.id)
        model.setRootPath("relative/dir")

        #expect(!model.canSave)
        #expect(model.save() == nil)
        #expect(try Data(contentsOf: fixture.projectsFile) == before)
    }

    @Test func blankFieldsNormalizeOnSave() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        model.selectSlot(0)
        model.setTabTitle(0, "   ")
        model.setTabDirectory(0, "  ")
        model.setTabCommand(0, "  ")
        model.setName("  Padded  ")

        let saved = try #require(model.save())
        let tab = try #require(saved.layout.panes.first?.tabs.first)
        #expect(saved.name == "Padded")
        #expect(tab.title == nil)
        #expect(tab.workingDirectory == ".")
        #expect(tab.startupCommand == nil)
    }

    @Test func tildeInTheRootExpands() {
        #expect(ProjectDraft.normalizedRoot("~/Developer") == NSHomeDirectory() + "/Developer")
        #expect(ProjectDraft.normalizedRoot("  ") == "")
    }
}

// MARK: - View model: dirty, navigation, selection

@MainActor
struct ProjectEditorNavigationTests {
    @Test func dirtyTracksNormalizedChanges() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)

        #expect(!model.isDirty)
        model.setName("Rich ")
        #expect(!model.isDirty)
        model.setColor(.red)
        #expect(model.isDirty)
        model.setColor(.violet)
        #expect(!model.isDirty)
    }

    @Test func switchingProjectsWithUnsavedChangesAsksFirst() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let first = fixture.richProject(name: "First")
        let second = fixture.simpleProject(name: "Second")
        try store.upsert(first)
        try store.upsert(second)
        let model = fixture.model(store: store, selecting: first.id)
        model.setName("First edited")

        model.requestSelect(second.id)
        #expect(model.pendingNavigation == .select(second.id))
        #expect(model.selectedID == first.id)
        #expect(model.draft?.name == "First edited")

        model.resolveUnsaved(.cancel)
        #expect(model.pendingNavigation == nil)
        #expect(model.selectedID == first.id)
        #expect(model.draft?.name == "First edited")

        model.requestSelect(second.id)
        model.resolveUnsaved(.discard)
        #expect(model.selectedID == second.id)
        #expect(fixture.reloaded().project(id: first.id)?.name == "First")

        model.requestSelect(first.id)
        #expect(model.selectedID == first.id)
        model.setName("First saved")
        model.requestSelect(second.id)
        model.resolveUnsaved(.save)
        #expect(model.selectedID == second.id)
        #expect(fixture.reloaded().project(id: first.id)?.name == "First saved")
    }

    @Test func savingFromTheQuestionStaysPutWhenTheDraftIsInvalid() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let first = fixture.richProject(name: "First")
        let second = fixture.simpleProject(name: "Second")
        try store.upsert(first)
        try store.upsert(second)
        let model = fixture.model(store: store, selecting: first.id)
        model.setName("")

        model.requestSelect(second.id)
        model.resolveUnsaved(.save)

        #expect(model.pendingNavigation == nil)
        #expect(model.selectedID == first.id)
        #expect(model.draft?.name == "")
        #expect(fixture.reloaded().project(id: first.id)?.name == "First")
    }

    @Test func closingTheWindowWithUnsavedChangesAsksAndDiscardCloses() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let project = fixture.richProject()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        var closed = 0
        model.closeWindow = { closed += 1 }
        model.setColor(.red)

        #expect(!model.requestNavigation(.closeWindow))
        #expect(closed == 0)
        model.resolveUnsaved(.discard)
        #expect(closed == 1)
        #expect(fixture.reloaded().project(id: project.id) == project)

        let clean = fixture.model(store: store, selecting: project.id)
        clean.closeWindow = { closed += 1 }
        #expect(clean.requestNavigation(.closeWindow))
        #expect(closed == 2)
    }

    @Test func newProjectFromTheFocusedTabsFolder() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        try store.upsert(fixture.richProject())
        let sub = fixture.root.appendingPathComponent("web/app").path
        let model = fixture.model(store: store, defaultRoot: sub, suggestion: "app")

        model.requestNewProject()

        let draft = try #require(model.draft)
        #expect(model.isNewDraft)
        #expect(draft.rootPath == sub)
        #expect(draft.name == "app")
        #expect(draft.layout.preset == .singlePane)
        #expect(draft.layout.panes.count == 1)
        #expect(draft.layout.panes[0].kind == .terminal)
        #expect(draft.layout.panes[0].tabs == [ProjectTab()])
        #expect(draft.color == SessionColor.allCases[1])
        #expect(model.listEntries.last?.isUnsavedNew == true)
        #expect(fixture.reloaded().projects.count == 1)

        let saved = try #require(model.save())
        #expect(!model.isNewDraft)
        #expect(fixture.reloaded().project(id: saved.id)?.rootPath == sub)
    }

    @Test func newProjectsAreNamedUntitledWhenNoSuggestionIsFreeAndNumberedWhenTaken() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        try store.upsert(fixture.simpleProject(name: "app"))
        let model = fixture.model(store: store, defaultRoot: fixture.root.path, suggestion: "App")

        model.requestNewProject()
        #expect(model.draft?.name == "Untitled Project")
        _ = model.save()
        model.requestNewProject()
        #expect(model.draft?.name == "Untitled Project 2")
    }

    @Test func suggestedNameIsNilForHome() {
        #expect(ProjectEditorViewModel.suggestedName(forRoot: "/Users/test", projectName: nil, homeDirectory: "/Users/test") == nil)
        #expect(ProjectEditorViewModel.suggestedName(forRoot: NSHomeDirectory(), projectName: nil) == nil)
        #expect(ProjectEditorViewModel.suggestedName(forRoot: "/Volumes", projectName: nil, homeDirectory: "/Users/test") == nil)
        #expect(ProjectEditorViewModel.suggestedName(forRoot: "/Users/test/Developer/Widget", projectName: nil, homeDirectory: "/Users/test") == "Widget")
    }

    @Test func newDraftFromAShellAtHomeIsUntitledWithHomeRoot() throws {
        let fixture = try EditorFixture()
        let model = ProjectEditorViewModel(store: fixture.store(), defaultRoot: { NSHomeDirectory() })
        model.requestNewProject()
        #expect(model.draft?.rootPath == NSHomeDirectory())
        #expect(model.draft?.name == ProjectEditorViewModel.untitledName)
    }

    @Test func newProjectWithoutAFocusedTabFallsBackToHome() throws {
        let fixture = try EditorFixture()
        let model = fixture.model(store: fixture.store(), defaultRoot: nil, suggestion: nil)
        model.requestNewProject()
        #expect(model.draft?.rootPath == NSHomeDirectory())
    }

    @Test func choosingARootPrefillsOnlyAnEmptyOrUntitledName() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let model = ProjectEditorViewModel(
            store: store, initialSelection: store.projects.first?.id, defaultRoot: { fixture.root.path }, suggestName: { _ in nil })
        model.requestNewProject()
        #expect(model.draft?.name == "Untitled Project")

        let chosen = fixture.root.appendingPathComponent("src")
        let named = ProjectEditorViewModel(store: store, initialSelection: store.projects.first?.id, defaultRoot: { fixture.root.path }, suggestName: { _ in "Suggested" })
        named.requestNewProject()
        named.setName("Untitled Project")
        named.applyChosenRoot(chosen)
        #expect(named.draft?.name == "Suggested")
        #expect(named.draft?.rootPath == chosen.path)

        named.setName("")
        named.applyChosenRoot(fixture.root)
        #expect(named.draft?.name == "Suggested")

        named.setName("Untitled Project 3")
        named.applyChosenRoot(chosen)
        #expect(named.draft?.name == "Suggested")

        named.setName("My Own Name")
        named.applyChosenRoot(fixture.root)
        #expect(named.draft?.name == "My Own Name")
    }

    @Test func aNameSuggestedFromTheDefaultFolderYieldsToTheFolderChosenLater() throws {
        let fixture = try EditorFixture()
        let model = ProjectEditorViewModel(
            store: fixture.store(),
            defaultRoot: { fixture.root.path },
            suggestName: { URL(fileURLWithPath: $0).lastPathComponent }
        )
        model.requestNewProject()
        #expect(model.draft?.name == "root")

        model.applyChosenRoot(fixture.root.appendingPathComponent("docs"))
        #expect(model.draft?.name == "docs")
        model.applyChosenRoot(fixture.root.appendingPathComponent("src"))
        #expect(model.draft?.name == "src")

        model.setName("mine")
        model.applyChosenRoot(fixture.root.appendingPathComponent("docs"))
        #expect(model.draft?.name == "mine")
    }

    @Test func writingTheSameNameBackKeepsTheAutoSuggestedMark() throws {
        let fixture = try EditorFixture()
        let model = ProjectEditorViewModel(
            store: fixture.store(),
            defaultRoot: { fixture.root.path },
            suggestName: { URL(fileURLWithPath: $0).lastPathComponent }
        )
        model.requestNewProject()
        model.setName(try #require(model.draft?.name))
        model.applyChosenRoot(fixture.root.appendingPathComponent("docs"))
        #expect(model.draft?.name == "docs")
    }

    @Test func realResolverAndBasenameFallbackSuggestNames() async throws {
        let fixture = try EditorFixture()
        let model = ProjectEditorViewModel(store: fixture.store(), folders: .unhurried(), defaultRoot: { fixture.root.path })
        model.requestNewProject()
        model.applyChosenRoot(fixture.root.appendingPathComponent("docs"))
        await model.nameCheck?.value
        #expect(model.draft?.name == "docs")
        try Data("{\"name\":\"widget\"}".utf8).write(to: fixture.root.appendingPathComponent("web/package.json"))
        model.applyChosenRoot(fixture.root.appendingPathComponent("web"))
        #expect(model.draft?.name == "docs", "until the folder answers")
        await model.nameCheck?.value
        #expect(model.draft?.name == "widget")
    }

    @Test func deletingTheSelectedProjectNeedsConfirmationAndSelectsANeighbour() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let a = fixture.simpleProject(name: "A")
        let b = fixture.richProject(name: "B")
        let c = fixture.simpleProject(name: "C")
        for p in [a, b, c] { try store.upsert(p) }
        let model = fixture.model(store: store, selecting: b.id)

        model.requestDelete(b.id)
        #expect(model.pendingDeletion == b.id)
        #expect(store.projects.count == 3)
        model.cancelDeletion()
        #expect(store.projects.count == 3)

        model.requestDelete(b.id)
        model.confirmDeletion()
        #expect(fixture.reloaded().projects.map(\.id) == [a.id, c.id])
        #expect(model.selectedID == c.id)

        model.requestDelete(c.id)
        model.confirmDeletion()
        #expect(model.selectedID == a.id)
        model.requestDelete(a.id)
        model.confirmDeletion()
        #expect(model.draft == nil)
        #expect(fixture.reloaded().projects.isEmpty)
    }

    @Test func deletingAnUnsavedNewProjectJustDiscardsIt() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let a = fixture.simpleProject(name: "A")
        try store.upsert(a)
        let model = fixture.model(store: store, browsing: true, defaultRoot: fixture.root.path, suggestion: "Fresh")
        model.requestNewProject()
        let newID = try #require(model.selectedID)

        model.requestDelete(newID)

        #expect(model.pendingDeletion == nil)
        #expect(model.selectedID == nil)
        #expect(model.placeholder == .browse)
        #expect(store.projects.count == 1)
    }

    @Test func openingWithoutASelectionShowsTheBrowseState() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        try store.upsert(fixture.simpleProject(name: "A"))
        try store.upsert(fixture.simpleProject(name: "B"))
        let model = fixture.model(store: store, browsing: true)
        #expect(model.draft == nil)
        #expect(model.selectedID == nil)
        #expect(model.placeholder == .browse)
        #expect(model.listEntries.count == 2)
    }

    @Test func openingWithNoProjectsShowsTheNoProjectsPlaceholder() throws {
        let fixture = try EditorFixture()
        let model = fixture.model(store: fixture.store(), browsing: true)
        #expect(model.placeholder == .noProjects)
    }

    @Test func anUnreadableFileShowsTheUnreadablePlaceholder() throws {
        let fixture = try EditorFixture()
        try fixture.store().upsert(fixture.simpleProject(name: "Kept"))
        let gate = ProjectFileReadGate()
        gate.failure = ProjectFileReadGate.cocoaReadError(posix: .EIO)
        let store = ProjectStore(fileURL: fixture.projectsFile, clock: { EditorFixture.stamp }, readFile: { try gate.read($0) })
        let model = fixture.model(store: store, browsing: true)
        #expect(model.placeholder == .unreadable(fixture.projectsFile.path))
    }

    @Test func selectingFromTheBrowseStateLoadsThatProject() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let a = fixture.simpleProject(name: "A")
        let b = fixture.simpleProject(name: "B")
        try store.upsert(a)
        try store.upsert(b)
        let model = fixture.model(store: store, browsing: true)
        model.requestSelect(b.id)
        #expect(model.selectedID == b.id)
        #expect(model.placeholder == nil)
    }

    @Test func openingWithASelectionStillLoadsIt() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let a = fixture.simpleProject(name: "A")
        let b = fixture.simpleProject(name: "B")
        try store.upsert(a)
        try store.upsert(b)
        let model = fixture.model(store: store, selecting: b.id)
        #expect(model.selectedID == b.id)
        #expect(model.draft?.name == "B")
    }

    @Test func newProjectShortcutStartsADraftAndAsksFirstWhenDirty() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let a = fixture.simpleProject(name: "A")
        try store.upsert(a)

        let browsing = fixture.model(store: store, browsing: true, defaultRoot: fixture.root.path, suggestion: "Fresh")
        browsing.requestNewProjectFromShortcut()
        #expect(browsing.isNewDraft)

        let dirty = fixture.model(store: store, selecting: a.id)
        dirty.setName("A Changed")
        dirty.requestNewProjectFromShortcut()
        #expect(dirty.pendingNavigation == .newProject)
        #expect(dirty.draft?.name == "A Changed")

        let deleting = fixture.model(store: store, selecting: a.id)
        deleting.requestDelete(a.id)
        #expect(deleting.pendingDeletion == a.id)
        deleting.requestNewProjectFromShortcut()
        #expect(deleting.pendingNavigation == nil)
        #expect(deleting.selectedID == a.id)
    }

    @Test func moveUpAndDownReorderTheStoredList() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let a = fixture.simpleProject(name: "A")
        let b = fixture.simpleProject(name: "B")
        let c = fixture.simpleProject(name: "C")
        for p in [a, b, c] { try store.upsert(p) }
        let model = fixture.model(store: store, selecting: a.id)

        #expect(!model.canMoveProject(a.id, by: -1))
        #expect(model.canMoveProject(a.id, by: 1))
        #expect(!model.canMoveProject(c.id, by: 1))
        model.moveProject(a.id, by: 1)
        #expect(fixture.reloaded().projects.map(\.id) == [b.id, a.id, c.id])
        model.moveProject(c.id, by: -1)
        #expect(fixture.reloaded().projects.map(\.id) == [b.id, c.id, a.id])
        model.moveProject(b.id, by: -1)
        #expect(fixture.reloaded().projects.map(\.id) == [b.id, c.id, a.id])
    }

    @Test func savingAnUnchangedProjectDoesNotRewriteTheFile() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let project = fixture.richProject()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        try FileManager.default.removeItem(at: fixture.projectsFile)

        #expect(model.save() == project)
        #expect(!FileManager.default.fileExists(atPath: fixture.projectsFile.path))
    }

    @Test func reorderPersistsAndIgnoresTheUnsavedRow() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let a = fixture.simpleProject(name: "A")
        let b = fixture.simpleProject(name: "B")
        let c = fixture.simpleProject(name: "C")
        for p in [a, b, c] { try store.upsert(p) }
        let model = fixture.model(store: store, selecting: a.id, defaultRoot: fixture.root.path, suggestion: "Fresh")

        model.moveProjects(from: IndexSet(integer: 2), to: 0)
        #expect(fixture.reloaded().projects.map(\.id) == [c.id, a.id, b.id])

        model.requestNewProject()
        model.moveProjects(from: IndexSet(integer: 0), to: 4)
        #expect(fixture.reloaded().projects.map(\.id) == [a.id, b.id, c.id])
        model.moveProjects(from: IndexSet(integer: 3), to: 0)
        #expect(fixture.reloaded().projects.map(\.id) == [a.id, b.id, c.id])
    }
}

// MARK: - View model: layout, kinds, Tabs

@MainActor
struct ProjectEditorLayoutTests {
    @Test func aStorageSlotShowsAsUnavailableWithTheFlagOff() {
        let off = FeatureFlags(sharedProjectImages: true, remoteViews: true)
        #expect(ProjectEditorViewModel.editorKind(.storage, flags: off) == .unavailable)
        #expect(ProjectEditorViewModel.editorKind(.storage, flags: FeatureFlags(sharedProjectImages: false, storageView: true)) == .storage)
        for kind in PaneContentKind.allCases where kind != .storage {
            #expect(ProjectEditorViewModel.editorKind(kind, flags: off) == kind)
        }
    }

    @Test(arguments: PaneLayout.allCases)
    func everyPresetCanBeChosen(layout: PaneLayout) throws {
        let fixture = try EditorFixture()
        let project = fixture.simpleProject(name: "Plain")
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)

        #expect(model.changePreset(to: layout) == .applied)

        #expect(model.draft?.layout.preset == layout)
        #expect(model.slotCount == layout.paneCount)
        #expect(model.panes.allSatisfy { $0.kind == .terminal && $0.tabs.count == 1 })
        #expect(model.slotFrames.count == layout.paneCount)
    }

    @Test func changingThePresetKeepsSurvivingSlotsAndWarnsBeforeDroppingConfiguredOnes() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        let original = model.panes
        model.selectSlot(2)

        #expect(model.changePreset(to: .horizontalSplit) == .needsConfirmation(droppedSlots: [2]))
        #expect(model.panes == original)
        #expect(model.draft?.layout.preset == .mainLeftTwoRight)

        #expect(model.changePreset(to: .horizontalSplit, confirmDrop: true) == .applied)
        #expect(model.panes == Array(original.prefix(2)))
        #expect(model.draft?.layout.preset == .horizontalSplit)
        #expect(model.selectedSlot == 1)
    }

    @Test func growingTheLayoutKeepsEverySlotAndAddsDefaultTerminals() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        let original = model.panes

        #expect(model.changePreset(to: .twoByTwoGrid) == .applied)

        #expect(Array(model.panes.prefix(3)) == original)
        #expect(model.panes[3] == .terminal())
    }

    @Test func droppingOnlyUnconfiguredSlotsNeedsNoWarning() throws {
        let fixture = try EditorFixture()
        let project = Project(name: "Plain", rootPath: fixture.root.path, color: .red, layout: .preset(.threeColumns))
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)

        #expect(model.changePreset(to: .singlePane) == .applied)
        #expect(model.slotCount == 1)
    }

    @Test func aCustomTopologyShowsNoPresetAndCanBeReplacedByOne() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)

        let custom = ProjectLayout(root: .split(direction: .vertical, children: [
            .pane(.terminal(tabs: [ProjectTab(title: "kept", startupCommand: "make")])),
            .split(direction: .horizontal, children: [.pane(.terminal()), .pane(.terminal()), .pane(ProjectPane(kind: .processStatus))]),
        ]))
        model.applyLayout(custom)
        #expect(model.draft?.layout.preset == nil)
        #expect(model.slotCount == 4)
        #expect(model.draft?.layout.thumbnailPanes.count == 4)
        #expect(model.draft?.layout.thumbnailPanes.first?.isPrimary == true)

        #expect(model.changePreset(to: .horizontalSplit) == .needsConfirmation(droppedSlots: [3]))
        #expect(model.changePreset(to: .horizontalSplit, confirmDrop: true) == .applied)
        #expect(model.panes[0].tabs[0].title == "kept")
        #expect(model.draft?.layout.preset == .horizontalSplit)
    }

    @Test func switchingTerminalToGitStatusAndBackKeepsTheTabsUntilSave() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        model.selectSlot(0)
        let tabs = try #require(model.selectedPane?.tabs)

        model.setKind(.gitStatus)
        #expect(model.selectedPane?.kind == .gitStatus)
        #expect(model.selectedPane?.tabs.isEmpty == true)
        model.setRepositoryPath("repo")
        #expect(model.draft?.makeProject().startupCommands.map(\.command) == ["claude"])

        model.setKind(.terminal)
        #expect(model.selectedPane?.tabs == tabs)
        model.setKind(.gitStatus)
        #expect(model.selectedPane?.repositoryPath == "repo")

        let saved = try #require(model.save())
        #expect(saved.layout.panes[0].kind == .gitStatus)
        #expect(saved.layout.panes[0].tabs.isEmpty)
        #expect(saved.startupCommands.map(\.command) == ["claude"])
        model.setKind(.terminal)
        #expect(model.selectedPane?.tabs == [ProjectTab()])
    }

    private func unknownKindProject(_ fixture: EditorFixture) throws -> Project {
        Project(
            name: "Newer", rootPath: fixture.root.path, color: .violet, symbol: .chip,
            layout: try UnknownPaneKindFixture.layout(), modifiedAt: EditorFixture.stamp)
    }

    @Test func makeProjectKeepsAnUnavailablePaneExactly() throws {
        let fixture = try EditorFixture()
        let project = try unknownKindProject(fixture)
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        model.selectSlot(1)
        #expect(model.selectedPane?.kind == .unavailable)
        let made = try #require(model.draft?.makeProject())
        #expect(made.layout.panes[1] == project.layout.panes[1])
        let data = try ProjectsFile.encoder.encode(made)
        #expect(UnknownPaneKindFixture.unknownPaneObject(in: data) == UnknownPaneKindFixture.paneObject)

        let saved = try #require(model.save())
        #expect(saved.layout.panes[1] == project.layout.panes[1])
        #expect(fixture.reloaded().projects.first?.layout.panes[1] == project.layout.panes[1])
    }

    @Test func replacingAnUnavailablePaneWithAnotherKindRemovesIt() throws {
        let fixture = try EditorFixture()
        let project = try unknownKindProject(fixture)
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        model.selectSlot(1)
        model.setKind(.terminal)

        let saved = try #require(model.save())
        #expect(saved.layout.panes.map(\.kind) == [.terminal, .terminal])
        #expect(saved.layout.panes.allSatisfy { $0.unrecognized == nil })
        let data = try Data(contentsOf: fixture.projectsFile)
        #expect(!String(decoding: data, as: UTF8.self).contains("\"future-view\""))
    }

    @Test func everyKindIsOfferedAndLMStudioUsesItsDisplayName() {
        #expect(PaneContentKind.projectSlotKinds(flags: FeatureFlags(sharedProjectImages: false)).count == 5)
        #expect(PaneContentKind.projectSlotKinds(flags: FeatureFlags(sharedProjectImages: false, remoteViews: true)).count == 6)
        #expect(PaneContentKind.projectSlotKinds(flags: FeatureFlags(sharedProjectImages: false, remoteViews: true, storageView: true)).count == 7)
        #expect(PaneContentKind.lmStudioDashboard.displayName == "LM Studio Dashboard")
    }

    @Test func logsSlotSetsPredicateAndLevel() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let project = fixture.richProject()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        model.selectSlot(1)
        model.setKind(.logs)
        model.setLogPredicate(#"subsystem == "com.example""#)
        model.setLogLevel(.debug)
        let saved = try #require(model.save())
        let pane = saved.layout.panes[1]
        #expect(pane.kind == .logs)
        #expect(pane.logPredicate == #"subsystem == "com.example""#)
        #expect(pane.logLevel == "debug")
        #expect(pane.repositoryPath == nil)
        #expect(fixture.reloaded().project(id: project.id)?.layout.panes[1] == pane)
        model.setLogLevel(.default)
        #expect(model.selectedPane?.logLevel == nil)
    }

    @Test func tabsAddAndRemoveButTheLastCannotGo() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        model.selectSlot(2)

        model.removeTab(at: 0)
        #expect(model.selectedPane?.tabs.count == 1)

        model.addTab()
        model.addTab()
        #expect(model.selectedPane?.tabs.count == 3)
        model.setTabTitle(1, "second")
        model.removeTab(at: 0)
        #expect(model.selectedPane?.tabs.count == 2)
        #expect(model.selectedPane?.tabs[0].title == "second")

        model.selectSlot(1)
        model.addTab()
        #expect(model.selectedPane?.tabs.isEmpty == true)
    }

    @Test func chosenFoldersMustLieInsideTheRoot() async throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        model.selectSlot(0)

        #expect(await model.relativePath(of: fixture.root) == ".")
        #expect(await model.relativePath(of: fixture.root.appendingPathComponent("web/app")) == "web/app")
        #expect(await model.relativePath(of: fixture.base) == nil)
        #expect(await model.relativePath(of: URL(fileURLWithPath: fixture.root.path + "-sibling")) == nil)

        #expect(await model.applyChosenDirectory(fixture.root.appendingPathComponent("web/app"), tab: 1))
        #expect(model.selectedPane?.tabs[1].workingDirectory == "web/app")
        #expect(await !model.applyChosenDirectory(fixture.base, tab: 1))
        #expect(model.selectedPane?.tabs[1].workingDirectory == "web/app")
        #expect(model.saveError != nil)

        model.selectSlot(1)
        #expect(await model.applyChosenDirectory(fixture.root.appendingPathComponent("docs"), tab: nil))
        #expect(model.selectedPane?.repositoryPath == "docs")
    }

    @Test func tabSummariesFollowTheCardWording() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)

        #expect(model.tabSummaries(slot: 0) == [
            ProjectEditorTabSummary(title: "build", line: "$ ./build.sh"),
            ProjectEditorTabSummary(title: "shell", line: "shell in root/"),
        ])
        model.selectSlot(2)
        model.setTabTitle(0, "")
        model.setTabDirectory(0, "docs")
        model.setTabCommand(0, "")
        #expect(model.tabSummaries(slot: 2) == [ProjectEditorTabSummary(title: "Tab 1", line: "shell in root/docs")])
        #expect(model.tabSummaries(slot: 1).isEmpty)
    }

    @Test func arrowKeysMoveTheSelectionByGeometry() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        #expect(model.selectedSlot == 0)
        model.moveSelection(.right)
        #expect(model.selectedSlot == 1)
        model.moveSelection(.down)
        #expect(model.selectedSlot == 2)
        model.moveSelection(.down)
        #expect(model.selectedSlot == 2)
        model.moveSelection(.left)
        #expect(model.selectedSlot == 0)
        #expect(model.selectedPosition == "Left")
        model.moveSelection(.right)
        #expect(model.selectedPosition == "Top right")
    }
}

@MainActor
struct ProjectEditorFolderAndIdentityTests {
    @Test func chosenFoldersResolveSymlinksOnBothSides() async throws {
        let fixture = try EditorFixture()
        let link = fixture.base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.root)
        let project = Project(name: "Linked", rootPath: link.path, color: .red)
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)

        #expect(await model.relativePath(of: fixture.root.appendingPathComponent("web/app")) == "web/app")
        #expect(await model.relativePath(of: link.appendingPathComponent("docs")) == "docs")
        #expect(await model.relativePath(of: fixture.root) == ".")
        #expect(await model.relativePath(of: fixture.base) == nil)
    }

    @Test func removingAnEarlierTabKeepsTheOtherTabsIdentities() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        model.addTab()
        let before = model.selectedTabIDs
        #expect(before.count == 3)
        #expect(Set(before).count == 3)

        model.removeTab(at: 0)

        #expect(model.selectedTabIDs == Array(before.dropFirst()))
        model.addTab()
        #expect(Set(model.selectedTabIDs).count == 3)
        #expect(model.selectedTabIDs.prefix(2) == before.dropFirst())
    }

    @Test func aMissingRepositoryFolderIsWarnedAboutInGitStatusTerms() async throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = fixture.store()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        model.selectSlot(1)
        model.setRepositoryPath("nowhere")
        await model.folderCheck?.value

        let warning = try #require(model.validationWarnings[.repository(slot: 1)])
        #expect(!warning.contains("Tab"))
        #expect(model.validationIssues.isEmpty)
    }
}

@MainActor
struct ProjectEditorMenuTargetTests {
    private func editorStandIn() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        window.identifier = NSUserInterfaceItemIdentifier(ProjectEditorWindowController.windowIdentifier)
        window.isReleasedWhenClosed = false
        return window
    }

    @Test func onlyTheProjectEditorWindowIsClassifiedAsTheEditor() {
        let editor = editorStandIn()
        let otherTitled = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                   styleMask: [.titled, .closable], backing: .buffered, defer: true)
        otherTitled.isReleasedWhenClosed = false
        otherTitled.identifier = NSUserInterfaceItemIdentifier("com_apple_SwiftUI_Settings_window")
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                            styleMask: [.titled], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        let openPanel = NSOpenPanel()

        #expect(AppStateStore.isProjectEditorWindow(editor))
        #expect(!AppStateStore.isProjectEditorWindow(otherTitled))
        #expect(!AppStateStore.isProjectEditorWindow(panel))
        #expect(!AppStateStore.isProjectEditorWindow(openPanel))
        #expect(!AppStateStore.isProjectEditorWindow(nil))
    }

    @Test func aSheetIsJudgedByTheWindowItHangsFrom() {
        let editor = editorStandIn()
        let content = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                               styleMask: [.titled], backing: .buffered, defer: true)
        content.isReleasedWhenClosed = false
        let overEditor = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                                 styleMask: [.titled], backing: .buffered, defer: true)
        overEditor.isReleasedWhenClosed = false
        let overContent = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                                  styleMask: [.titled], backing: .buffered, defer: true)
        overContent.isReleasedWhenClosed = false

        editor.beginSheet(overEditor)
        content.beginSheet(overContent)
        defer {
            editor.endSheet(overEditor)
            content.endSheet(overContent)
        }

        #expect(overEditor.sheetParent === editor)
        #expect(AppStateStore.isProjectEditorWindow(overEditor))
        #expect(!AppStateStore.isProjectEditorWindow(overContent))
    }

    @Test func menuTargetAndTerminalTargetAreNilOnlyWhileTheEditorIsKey() {
        let store = AppStateStore()
        let content = store.windows[0]
        #expect(store.menuTargetWindow(projectEditorIsKey: false)?.id == content.id)
        #expect(store.menuTargetWindow(projectEditorIsKey: true) == nil)

        let tab = store.focusedTerminalTab(projectEditorIsKey: false)
        #expect(tab != nil)
        #expect(tab?.id == content.selectedSession?.focusedTerminalPane?.activeTab?.id)
        #expect(store.focusedTerminalTab(projectEditorIsKey: true) == nil)
    }

    @Test func newItemRouteGoesToTheEditorOnlyWhileItIsKey() {
        let store = AppStateStore()
        let content = store.windows[0]
        #expect(store.newItemRoute(projectEditorIsKey: true, projectPickerIsKey: false, auxiliaryWindowIsKey: false) == .newProject)
        #expect(store.newItemRoute(projectEditorIsKey: true, projectPickerIsKey: false, auxiliaryWindowIsKey: true) == .newProject)
        #expect(store.newItemRoute(projectEditorIsKey: false, projectPickerIsKey: false, auxiliaryWindowIsKey: false) == .newSession(content.id))
        #expect(store.newItemRoute(projectEditorIsKey: false, projectPickerIsKey: true, auxiliaryWindowIsKey: false) == .none)
        #expect(store.newItemRoute(projectEditorIsKey: false, projectPickerIsKey: false, auxiliaryWindowIsKey: true) == .none)
    }

    @Test func newSessionStaysEnabledForTheEditorWithNoContentWindow() {
        let store = AppStateStore()
        store.terminateHandler = {}
        store.removeWindow(id: store.windows[0].id)
        #expect(store.windows.isEmpty, "test setup: no content window may remain")
        #expect(!store.newItemCommandEnabled)

        store.projectEditorDidOpen()
        #expect(store.newItemCommandEnabled)
        #expect(store.newItemRoute(projectEditorIsKey: true, projectPickerIsKey: false, auxiliaryWindowIsKey: true) == .newProject)
        #expect(store.newItemRoute(projectEditorIsKey: false, projectPickerIsKey: false, auxiliaryWindowIsKey: true) == .none)

        store.projectEditorDidClose()
        #expect(!store.newItemCommandEnabled)
    }

    @Test func newSessionEnablementRule() {
        #expect(AppStateStore.newItemCommandEnabled(hasContentWindow: true, projectEditorIsOpen: false))
        #expect(AppStateStore.newItemCommandEnabled(hasContentWindow: true, projectEditorIsOpen: true))
        #expect(AppStateStore.newItemCommandEnabled(hasContentWindow: false, projectEditorIsOpen: true))
        #expect(!AppStateStore.newItemCommandEnabled(hasContentWindow: false, projectEditorIsOpen: false))
    }

    @Test func buildingAndClosingTheEditorWindowTracksWhetherItIsOpen() throws {
        let fixture = try EditorFixture()
        let store = AppStateStore(nameCache: SessionNameCache(fileURL: fixture.cacheFile), projectsFileURL: fixture.projectsFile)
        let controller = ProjectEditorWindowController()
        #expect(!store.projectEditorIsOpen)
        #expect(controller.prepare(store: store))
        #expect(store.projectEditorIsOpen)
        controller.window?.close()
        #expect(!store.projectEditorIsOpen)
    }

    @Test func enablementResolutionIgnoresTheEditorKeyState() {
        let store = AppStateStore()
        let content = store.windows[0]
        #expect(store.keyWindowOrFirstRegistered()?.id == content.id)
        #expect(store.menuTargetWindow(projectEditorIsKey: true) == nil)
        #expect(store.keyWindowOrFirstRegistered()?.id == content.id)
        #expect(store.keyWindowOrFirstRegistered()?.id == store.defaultTargetWindow()?.id)
    }

    @Test func xpcAndCLIResolutionIsUnaffected() {
        let store = AppStateStore()
        #expect(store.defaultTargetWindow()?.id == store.windows[0].id)
    }
}

// MARK: - Window, flag and view

@MainActor
struct ProjectEditorWindowTests {
    @Test func prepareRetriesAFailedRead() throws {
        let fixture = try EditorFixture()
        try fixture.store().upsert(fixture.simpleProject(name: "Kept"))
        let bytes = try Data(contentsOf: fixture.projectsFile)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.projectsFile.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fixture.projectsFile.path)
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: fixture.cacheFile),
            preferences: testDefaults.defaults,
            projectsFileURL: fixture.projectsFile)
        #expect(store.projectStore.unreadableFilePath == fixture.projectsFile.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.projectsFile.path)
        let controller = ProjectEditorWindowController()
        defer { controller.window?.close() }

        #expect(controller.prepare(store: store))

        #expect(controller.model?.listEntries.map(\.name) == ["Kept"])
        #expect(controller.model?.unreadableFilePath == nil)
        #expect(try Data(contentsOf: fixture.projectsFile) == bytes)
    }

    @Test func theWindowIsCreatedOnDemandAndIsNotAContentWindow() throws {
        let fixture = try EditorFixture()
        let project = fixture.richProject()
        let store = AppStateStore(nameCache: SessionNameCache(fileURL: fixture.cacheFile), projectsFileURL: fixture.projectsFile)
        try store.projectStore.upsert(project)
        let other = fixture.simpleProject(name: "Other")
        try store.projectStore.upsert(other)
        let controller = ProjectEditorWindowController()
        defer { controller.window?.close() }

        #expect(controller.prepare(store: store, selecting: other.id))
        let window = try #require(controller.window)
        #expect(window.identifier?.rawValue == ProjectEditorWindowController.windowIdentifier)
        #expect(controller.model?.selectedID == other.id)
        #expect(store.registeredContentWindowCount == 0)
        #expect(!store.keyWindowIsContentWindow())

        #expect(controller.prepare(store: store, selecting: project.id))
        #expect(controller.window === window)
        #expect(controller.model?.selectedID == project.id)

        window.close()
        #expect(controller.window == nil)
        #expect(controller.model == nil)
    }

    /// Projects… again while the editor is open.
    @Test func reopeningKeepsTheDraft() throws {
        let fixture = try EditorFixture()
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: fixture.cacheFile),
            preferences: testDefaults.defaults,
            projectsFileURL: fixture.projectsFile)
        let project = fixture.richProject()
        try store.projectStore.upsert(project)
        let controller = ProjectEditorWindowController()
        defer { controller.window?.close() }
        #expect(controller.prepare(store: store, selecting: project.id))
        let model = try #require(controller.model)
        model.setName("Edited")

        #expect(controller.prepare(store: store))

        #expect(controller.model === model)
        #expect(model.selectedID == project.id && model.draft?.name == "Edited" && model.isDirty)
        #expect(model.pendingNavigation == nil, "reopening asks nothing")
    }

    @Test func aDraftHandedToTheEditorOpensAsAnUnsavedProject() throws {
        let fixture = try EditorFixture()
        let store = AppStateStore(nameCache: SessionNameCache(fileURL: fixture.cacheFile), projectsFileURL: fixture.projectsFile)
        try store.projectStore.upsert(fixture.richProject())
        let controller = ProjectEditorWindowController()
        defer { controller.window?.close() }
        let draft = ProjectDraft(name: "Captured", rootPath: fixture.root.path, color: .brown, layout: .preset(.threeRows))

        #expect(controller.prepare(store: store, newDraft: draft))

        #expect(controller.model?.draft == draft)
        #expect(controller.model?.isNewDraft == true)
        #expect(controller.model?.isDirty == true)
        #expect(controller.model?.requestNavigation(.closeWindow) == false)
        #expect(controller.model?.pendingNavigation == .closeWindow)
        #expect(controller.window?.delegate?.windowShouldClose?(try #require(controller.window)) == false)
        #expect(store.projectStore.projects.count == 1)
    }

    @Test func openGoesThroughTheTrustCheckNotStraightToOpen() throws {
        let fixture = try EditorFixture()
        let store = AppStateStore(nameCache: SessionNameCache(fileURL: fixture.cacheFile), projectsFileURL: fixture.projectsFile)
        var project = fixture.richProject()
        project.runStartupCommandsOnOpen = true
        project.approvedCommandsHash = nil
        try store.projectStore.upsert(project)
        let controller = ProjectEditorWindowController()
        defer { controller.window?.close() }
        #expect(controller.prepare(store: store, selecting: project.id))
        let model = try #require(controller.model)
        let window = try #require(store.defaultTargetWindow())
        let sessionsBefore = window.sessions.count
        model.setColor(.cyan)

        #expect(model.save() != nil)
        model.openSelected()

        #expect(controller.window != nil)
        #expect(window.pendingStartupTrusts.count == 1)
        #expect(window.pendingStartupTrusts.first?.projectID == project.id)
        #expect(window.sessions.count == sessionsBefore)
        #expect(store.projectStore.project(id: project.id)?.color == .cyan)
    }

    @Test func theEditorViewLaysOutForEveryKindAndACustomLayout() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        var project = fixture.richProject()
        project.layout = ProjectLayout(root: .split(direction: .horizontal, children: [
            .pane(.terminal(tabs: [ProjectTab(title: "a", startupCommand: "ls"), ProjectTab()])),
            .split(direction: .vertical, children: [
                .pane(ProjectPane(kind: .gitStatus, repositoryPath: "repo")),
                .pane(ProjectPane(kind: .processStatus)),
                .pane(ProjectPane(kind: .systemMetrics)),
                .pane(ProjectPane(kind: .lmStudioDashboard)),
            ]),
        ]))
        try store.upsert(project)
        try store.upsert(fixture.simpleProject(name: "Second"))
        let model = fixture.model(store: store, selecting: project.id)

        let host = NSHostingView(rootView: ProjectEditorView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 1120, height: 740)
        host.layoutSubtreeIfNeeded()
        for slot in 0..<model.slotCount {
            model.selectSlot(slot)
            host.layoutSubtreeIfNeeded()
        }
        model.requestNewProject()
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width > 0)
    }
}

// MARK: - Sharing

@MainActor
struct ProjectEditorSharingTests {
    @Test func togglingSharedMakesTheDraftDirtyAndEnablesSave() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let project = fixture.richProject()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)
        #expect(!model.isDirty)
        #expect(!model.canSave)

        model.setShared(true)

        #expect(model.isDirty)
        #expect(model.canSave)
        model.setShared(false)
        #expect(!model.isDirty, "toggling back is not a change")
    }

    @Test func saveWritesTheFlagAndKeepsTheDeviceState() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let project = fixture.richProject(approved: "approved-hash")
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)

        model.setShared(true)
        let saved = try #require(model.save())

        #expect(saved.isShared)
        let reloaded = try #require(fixture.reloaded().project(id: project.id))
        #expect(reloaded.isShared)
        #expect(reloaded.approvedCommandsHash == "approved-hash")
        #expect(reloaded.lastOpenedAt == project.lastOpenedAt)
        #expect(!model.isDirty)
    }

    @Test func saveKeepsAFlagToggledElsewhereWhileTheEditorWasOpen() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        let project = fixture.richProject()
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)

        try store.setShared(id: project.id, true)
        model.setName("Renamed")
        let saved = try #require(model.save())

        #expect(saved.isShared, "the picker's toggle survived an unrelated edit")
        #expect(fixture.reloaded().project(id: project.id)?.isShared == true)
    }

    @Test func theEditorsOwnCheckboxChangeWinsOverTheStore() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        var project = fixture.richProject()
        project.isShared = true
        try store.upsert(project)
        let model = fixture.model(store: store, selecting: project.id)

        model.setShared(false)
        try store.setShared(id: project.id, true)
        let saved = try #require(model.save())

        #expect(!saved.isShared)
        #expect(fixture.reloaded().project(id: project.id)?.isShared == false)
    }

    @Test func aRefusedShareFailsSaveWithTheBackendsMessageAndWritesNothing() throws {
        let fixture = try EditorFixture()
        let backend = SwitchableProjectSyncBackend()
        let store = ProjectStore(fileURL: fixture.projectsFile, clock: { EditorFixture.stamp }, backend: backend)
        let project = fixture.richProject(approved: "approved-hash")
        try store.upsert(project)
        let before = try Data(contentsOf: fixture.projectsFile)
        let model = fixture.model(store: store, selecting: project.id)
        backend.refusal = .quotaExceeded(reason: .totalTooLarge)

        model.setShared(true)
        #expect(model.save() == nil)

        #expect(model.saveError == ProjectSyncError.quotaExceeded(reason: .totalTooLarge).localizedDescription)
        #expect(try Data(contentsOf: fixture.projectsFile) == before)
        #expect(store.project(id: project.id)?.isShared == false)
        #expect(model.isDirty, "the draft keeps the unsaved checkbox")
    }

    @Test func revertRestoresTheFlagAndWritesNothing() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        var project = fixture.richProject()
        project.isShared = true
        try store.upsert(project)
        let before = try Data(contentsOf: fixture.projectsFile)
        let model = fixture.model(store: store, selecting: project.id)
        model.closeWindow = {}

        model.setShared(false)
        #expect(model.draft?.isShared == false)
        model.revert()

        #expect(model.draft?.isShared == true)
        #expect(try Data(contentsOf: fixture.projectsFile) == before)
    }

    @Test func aNewProjectStartsLocalAndTheListRowFollowsTheDraft() throws {
        let fixture = try EditorFixture()
        let model = fixture.model(store: fixture.store(), defaultRoot: fixture.root.path, suggestion: "Fresh")
        model.requestNewProject()
        #expect(model.draft?.isShared == false)
        #expect(model.listEntries.last?.isShared == false)
        model.setShared(true)
        #expect(model.listEntries.last?.isShared == true)
    }

    @Test func theListRowShowsTheStoredFlag() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        var shared = fixture.simpleProject(name: "Shared")
        shared.isShared = true
        try store.upsert(shared)
        try store.upsert(fixture.simpleProject(name: "Local"))
        let model = fixture.model(store: store)
        #expect(model.listEntries.map(\.isShared) == [true, false])
    }
}

@MainActor
struct ProjectEditorThemeTests {
    private func model(_ fixture: EditorFixture, theme: ThemePair?) throws -> ProjectEditorViewModel {
        let store = fixture.store()
        var project = fixture.simpleProject(name: "Themed \(UUID().uuidString.prefix(8))")
        project.theme = theme
        try store.upsert(project)
        return fixture.model(store: store, selecting: project.id)
    }

    private var known: String { BattyThemeCatalog.allThemes[0].name }

    @Test func themeSummaryForEachShape() throws {
        let fixture = try EditorFixture()
        #expect(try model(fixture, theme: nil).themeSummary == "Follows Settings")
        #expect(try model(fixture, theme: ThemePair(dark: known, light: nil)).themeSummary == "Dark: \(known) · Light: Follows Settings")
        #expect(try model(fixture, theme: .both(known)).themeSummary == "Dark and Light: \(known)")
        #expect(try model(fixture, theme: ThemePair(dark: nil, light: "Zzz Missing")).themeSummary == "Dark: Follows Settings · Light: Zzz Missing (not available)")
    }

    @Test func setThemeIsADirtyEdit() throws {
        let fixture = try EditorFixture()
        let model = try model(fixture, theme: nil)
        #expect(!model.isDirty)
        model.setTheme(.both(known))
        #expect(model.isDirty)
        #expect(model.draft?.theme == .both(known))
        model.setTheme(ThemePair(dark: nil, light: nil))
        #expect(model.draft?.theme == nil)
    }

    @Test func savingADarkThemeStoresItAlone() throws {
        let fixture = try EditorFixture()
        let model = try model(fixture, theme: nil)
        model.setTheme(ThemePair(dark: known, light: nil))
        let saved = try #require(model.save())
        #expect(fixture.reloaded().project(id: saved.id)?.theme == ThemePair(dark: known, light: nil))
    }

    @Test func setThemeWithEqualValueDoesNotWrite() throws {
        let fixture = try EditorFixture()
        let model = try model(fixture, theme: .both(known))
        let flag = ThemeChangeFlag()
        withObservationTracking { _ = model.draft } onChange: { flag.fired = true }
        model.setTheme(.both(known))
        #expect(!flag.fired)
    }

    @Test func unknownThemeIsAWarningNotAnError() throws {
        let fixture = try EditorFixture()
        let model = try model(fixture, theme: ThemePair(dark: "Zzz Missing", light: nil))
        let validation = model.validate()
        #expect(validation.warnings[.theme]?.contains("Zzz Missing") == true)
        #expect(validation.errors[.theme] == nil)
        #expect(model.unavailableThemeNames() == ["Zzz Missing"])
    }

    @Test func copyFromCurrentSessionKeepsTheDraftTheme() throws {
        let fixture = try EditorFixture()
        let store = fixture.store()
        var project = fixture.simpleProject(name: "Themed")
        project.theme = .both(known)
        try store.upsert(project)
        let session = SessionRuntime(title: "S", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [TabRuntime(workingDirectory: fixture.root.path)]))))
        session.themeOverride = .both("Other")
        let model = ProjectEditorViewModel(
            store: store,
            initialSelection: project.id,
            folders: .allPresent(),
            captureSession: { SessionProjectCapture.capture(session: session, root: $0, gitDirectory: { _ in nil }) }
        )
        #expect(model.copyFromCurrentSession(confirmDiscard: true) == .applied)
        #expect(model.draft?.theme == .both(known))
    }
}

private nonisolated final class ThemeChangeFlag: @unchecked Sendable {
    var fired = false
}

@MainActor
struct ProjectEditorRemoteChangeTests {
    private let opacities = TerminalBackgroundSettings(imagePath: nil, fit: .contain, position: .topRight, imageOpacity: 0.15, terminalOpacity: 0.3)

    /// A Shared Project in a store whose backend stands in for another Mac.
    private func setUp(_ fixture: EditorFixture) throws -> (ProjectStore, LocalOnlyProjectSyncBackend, Project) {
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = ProjectStore(fileURL: fixture.projectsFile, clock: { EditorFixture.stamp }, backend: backend, home: NSHomeDirectory())
        var project = fixture.simpleProject(name: "Site")
        project.isShared = true
        project.symbol = .terminal
        project.background = projectBackgroundValue(path: nil)
        try store.upsert(project)
        return (store, backend, try #require(store.project(id: project.id)))
    }

    private func receive(_ store: ProjectStore, _ backend: LocalOnlyProjectSyncBackend, _ stored: Project, _ change: (inout ProjectSyncRecord) -> Void) {
        var record = stored.syncRecord(home: NSHomeDirectory())
        record.modifiedAt = EditorFixture.stamp.addingTimeInterval(60)
        change(&record)
        backend.receive([record.id: .record(record)])
        store.mergeRemote()
    }

    @Test func aSaveOverARemoteChangeKeepsTheSyncedFieldsTheDraftDidNotEdit() throws {
        let fixture = try EditorFixture()
        let (store, backend, project) = try setUp(fixture)
        let model = fixture.model(store: store, selecting: project.id)
        var saves: [(Project?, Project)] = []
        model.projectSaved = { saves.append(($0, $1)) }
        receive(store, backend, project) {
            $0.symbol = .hammer
            $0.color = .orange
            $0.background = ProjectSyncBackground(opacities, image: .unspecified)
        }
        model.setName("Edited Here")

        let saved = try #require(model.save())

        #expect(saved.name == "Edited Here")
        #expect(saved.symbol == .hammer)
        #expect(saved.color == .orange)
        #expect(saved.background?.imageOpacity == 0.15)
        #expect(saved.background?.terminalOpacity == 0.3)
        let (previous, stored) = try #require(saves.first)
        #expect(previous?.symbol == stored.symbol)
        #expect(previous?.color == stored.color)
        #expect(previous?.background == stored.background)
        #expect(previous?.name != stored.name)
    }

    @Test func aSaveOverARemoteChangeKeepsTheDraftsOwnEditOfTheSameField() throws {
        let fixture = try EditorFixture()
        let (store, backend, project) = try setUp(fixture)
        let model = fixture.model(store: store, selecting: project.id)
        receive(store, backend, project) { $0.symbol = .hammer }
        model.setSymbol(.chip)
        #expect(model.isDirty)

        let saved = try #require(model.save(), "the change was shown before the edit, so nothing is asked")

        #expect(saved.symbol == .chip)
    }

    private static let tabImage = ProjectTabImage.custom(digest: "d1g3st", name: "Waves")

    /// Non-default everywhere a rebase could pass on defaults: two Panes,
    /// commands, a Tab image with this Mac's path, startup toggle on, muted.
    private func setUpLayout(_ fixture: EditorFixture, imagePath: String? = "/local/waves.png") throws -> (ProjectStore, LocalOnlyProjectSyncBackend, Project) {
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let store = ProjectStore(fileURL: fixture.projectsFile, clock: { EditorFixture.stamp }, backend: backend, home: NSHomeDirectory())
        var project = fixture.richProject(name: "Site")
        project.isShared = true
        project.runStartupCommandsOnOpen = true
        project.notificationsMuted = true
        project.layout = project.layout.mappingTabs { tab in
            guard tab.title == "shell" else { return tab }
            var tab = tab
            tab.background = TerminalBackgroundSettings(imagePath: imagePath, fit: .contain, position: .topRight, imageOpacity: 0.2, terminalOpacity: 0.4)
            tab.image = Self.tabImage
            return tab
        }
        project.approvedCommandsHash = project.startupCommandsHash
        try store.upsert(project)
        return (store, backend, try #require(store.project(id: project.id)))
    }

    private func remoteLayoutChange(_ record: inout ProjectSyncRecord) {
        record.layout = record.layout.mappingTabs { tab in
            var tab = tab
            if tab.title == "build" { tab.startupCommand = "make" }
            if tab.title == "shell", let background = tab.background {
                tab.background = TerminalBackgroundSettings(imagePath: nil, fit: background.fit, position: background.position, imageOpacity: 0.6, terminalOpacity: 0.7)
            }
            return tab
        }
    }

    @Test func aSaveOverARemoteLayoutChangeKeepsTheRemoteLayoutAndFields() throws {
        let fixture = try EditorFixture()
        let (store, backend, project) = try setUpLayout(fixture)
        let otherRoot = fixture.base.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        let model = fixture.model(store: store, selecting: project.id)
        var saves: [(Project?, Project)] = []
        model.projectSaved = { saves.append(($0, $1)) }
        receive(store, backend, project) {
            self.remoteLayoutChange(&$0)
            $0.runStartupCommandsOnOpen = false
            $0.notificationsMuted = nil
            $0.paneListExpanded = true
            $0.rootPath = otherRoot.path
        }
        let stored = try #require(store.project(id: project.id))
        #expect(stored.layout != project.layout)
        model.setName("Edited Here")

        let saved = try #require(model.save())

        #expect(saved.name == "Edited Here")
        #expect(saved.layout == stored.layout)
        #expect(saved.layout.panes.first?.tabs.first?.startupCommand == "make")
        #expect(saved.layout.panes.first?.tabs.last?.background?.imageOpacity == 0.6)
        #expect(saved.layout.panes.first?.tabs.last?.background?.imagePath == "/local/waves.png")
        #expect(saved.runStartupCommandsOnOpen == false)
        #expect(saved.notificationsMuted == false)
        #expect(saved.paneListExpanded == true)
        #expect(saved.rootPath == stored.rootPath)
        #expect(saved.rootPath != project.rootPath)
        let (previous, _) = try #require(saves.first)
        #expect(previous?.layout == stored.layout)
    }

    @Test func aSaveOverARemoteLayoutChangeKeepsTheDraftsOwnLayoutEdit() throws {
        let fixture = try EditorFixture()
        let (store, backend, project) = try setUpLayout(fixture)
        let model = fixture.model(store: store, selecting: project.id)
        receive(store, backend, project) { self.remoteLayoutChange(&$0) }
        model.setTabCommand(1, "zsh -l")

        let saved = try #require(model.save())

        #expect(saved.layout.panes.first?.tabs.first?.startupCommand == "make")
        #expect(saved.layout.panes.first?.tabs.last?.startupCommand == "zsh -l")
        #expect(saved.layout.panes.first?.tabs.last?.background?.imageOpacity == 0.6)
    }

    @Test func aTabImageArrivingAfterLoadDoesNotCountAsALayoutEdit() throws {
        let fixture = try EditorFixture()
        let (store, backend, project) = try setUpLayout(fixture, imagePath: nil)
        let model = fixture.model(store: store, selecting: project.id)
        _ = try store.setResolvedTabImage(projectID: project.id, identity: Self.tabImage, path: "/arrived/waves.png")
        model.tabImageArrived(projectID: project.id, identity: Self.tabImage, path: "/arrived/waves.png")
        receive(store, backend, try #require(store.project(id: project.id))) { self.remoteLayoutChange(&$0) }
        model.setName("Edited Here")

        let saved = try #require(model.save())

        #expect(saved.layout.panes.first?.tabs.first?.startupCommand == "make")
        #expect(saved.layout.panes.first?.tabs.last?.background?.imageOpacity == 0.6)
        #expect(saved.layout.panes.first?.tabs.last?.background?.imagePath == "/arrived/waves.png")
    }

    @Test func aRebasedStartupCommandStillNeedsApproval() throws {
        let fixture = try EditorFixture()
        let (store, backend, project) = try setUpLayout(fixture)
        #expect(ProjectStartupTrust.decide(project) == .runWithoutPrompt)
        let model = fixture.model(store: store, selecting: project.id)
        receive(store, backend, project) { self.remoteLayoutChange(&$0) }
        model.setName("Edited Here")

        let saved = try #require(model.save())

        #expect(saved.layout.panes.first?.tabs.first?.startupCommand == "make")
        #expect(ProjectStartupTrust.decide(saved) == .prompt)
    }

    @Test func aRemoteChangeKeepsTheDraftsEditsAndShowsTheRest() throws {
        let fixture = try EditorFixture()
        let (store, backend, project) = try setUp(fixture)
        let model = fixture.model(store: store, selecting: project.id)
        model.setName("Unsaved Name")

        receive(store, backend, project) {
            $0.symbol = .hammer
            $0.name = "Remote Name"
        }

        #expect(model.draft?.name == "Unsaved Name")
        #expect(model.draft?.symbol == .hammer)
        #expect(model.isDirty)
        #expect(model.notice == .conflict([.name]))
    }
}

@MainActor
struct ProjectEditorRemoteTests {
    private static let pin = "ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12"
    private static let gordon = RemoteServerRef(pin: pin, name: "gordon")

    private func model(
        _ fixture: EditorFixture, store: ProjectStore, selecting id: UUID? = nil,
        gate: Bool = true, servers: [RemoteServerRef] = [gordon], remoteTerminals: Bool = true
    ) -> ProjectEditorViewModel {
        ProjectEditorViewModel(
            store: store,
            initialSelection: id ?? store.projects.first?.id,
            featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: remoteTerminals),
            remoteServers: { servers },
            remoteGateOpen: { gate },
            recentRemoteFolders: { _ in ["~/recent"] })
    }

    private func stored(
        _ fixture: EditorFixture, shared: Bool = false, remote: ProjectRemote? = nil, opensOn: ProjectOpensOn = .thisMac
    ) throws -> (ProjectStore, Project) {
        let store = fixture.store()
        var project = fixture.simpleProject(name: "Site")
        project.isShared = shared
        project.remote = remote
        project.opensOn = opensOn
        try store.upsert(project)
        return (store, try #require(store.project(id: project.id)))
    }

    @Test func remoteRowsHiddenWithGateClosed() throws {
        let fixture = try EditorFixture()
        let (store, _) = try stored(fixture)
        #expect(!model(fixture, store: store, gate: false).showsRemoteRows)
    }

    @Test func remoteRowsHiddenWithNoPairedServer() throws {
        let fixture = try EditorFixture()
        let (store, _) = try stored(fixture)
        #expect(!model(fixture, store: store, servers: []).showsRemoteRows)
    }

    @Test func remoteRowsShownWithGateOpenAndAServer() throws {
        let fixture = try EditorFixture()
        let (store, _) = try stored(fixture)
        #expect(model(fixture, store: store).showsRemoteRows)
    }

    @Test func remoteRowsShownWhenTheProjectHasARemoteEvenWithGateClosed() throws {
        let fixture = try EditorFixture()
        let (store, _) = try stored(fixture, remote: ProjectRemote(serverKeyHash: Self.pin, serverName: "gordon", rootPath: "~/x"))
        #expect(model(fixture, store: store, gate: false, servers: []).showsRemoteRows)
    }

    @Test func remoteRowsHiddenWithFlagOffEvenWhenTheProjectHasARemote() throws {
        let fixture = try EditorFixture()
        let remote = ProjectRemote(serverKeyHash: Self.pin, serverName: "gordon", rootPath: "~/x")
        let (store, project) = try stored(fixture, remote: remote, opensOn: .remote)
        #expect(project.opensOn == .remote)
        let m = model(fixture, store: store, gate: false, servers: [], remoteTerminals: false)
        #expect(!m.showsRemoteRows)
        m.setName("Renamed")
        #expect(m.save() != nil)
        let saved = try #require(fixture.reloaded().project(id: project.id))
        #expect(saved.name == "Renamed")
        #expect(saved.remote == remote)
        #expect(saved.opensOn == .remote)
    }

    @Test func unpairedServerIsListedAsNotPaired() throws {
        let fixture = try EditorFixture()
        let (store, _) = try stored(fixture, remote: ProjectRemote(serverKeyHash: "ffee", serverName: "faraway", rootPath: "~/x"))
        let m = model(fixture, store: store)
        #expect(m.remoteServerChoices.map(\.pin) == [Self.pin, "ffee"])
        #expect(m.remoteServerChoices.last?.isPaired == false)
        #expect(m.remoteServerChoices.last?.title.contains("faraway") == true)
        #expect(!m.remoteServerIsPaired)
        #expect(m.remoteServerName == "faraway")
    }

    @Test func choosingAServerForASharedProjectPreselectsRemote() throws {
        let fixture = try EditorFixture()
        let (store, _) = try stored(fixture, shared: true)
        let m = model(fixture, store: store)
        m.setRemoteServer(pin: Self.pin)
        #expect(m.draft?.remote?.serverKeyHash == Self.pin)
        #expect(m.draft?.remote?.serverName == "gordon")
        #expect(m.draft?.opensOn == .remote)
        #expect(m.draft?.remote?.rootPath.isEmpty == false)
    }

    @Test func choosingAServerForALocalProjectKeepsThisMac() throws {
        let fixture = try EditorFixture()
        let (store, _) = try stored(fixture)
        let m = model(fixture, store: store)
        m.setRemoteServer(pin: Self.pin)
        #expect(m.draft?.remote != nil)
        #expect(m.draft?.opensOn == .thisMac)
    }

    @Test func clearingTheServerResetsOpensOn() throws {
        let fixture = try EditorFixture()
        let (store, _) = try stored(fixture, shared: true)
        let m = model(fixture, store: store)
        m.setRemoteServer(pin: Self.pin)
        #expect(m.draft?.opensOn == .remote)
        m.setRemoteServer(pin: nil)
        #expect(m.draft?.remote == nil)
        #expect(m.draft?.opensOn == .thisMac)
        #expect(!m.isDirty, "back to what was stored")
    }

    @Test func remoteEditsSaveAndReload() throws {
        let fixture = try EditorFixture()
        let (store, project) = try stored(fixture)
        let m = model(fixture, store: store)
        m.setRemoteServer(pin: Self.pin)
        m.setRemoteRoot("  ~/Developer/Site  ")
        m.setOpensOn(.remote)
        #expect(m.save() != nil)
        let saved = try #require(fixture.reloaded().project(id: project.id))
        #expect(saved.remote == ProjectRemote(serverKeyHash: Self.pin, serverName: "gordon", rootPath: "~/Developer/Site"))
        #expect(saved.opensOn == .remote)
    }

    @Test func aServerProjectSavesWithoutAFolder() throws {
        let fixture = try EditorFixture()
        let (store, project) = try stored(fixture)
        let m = model(fixture, store: store)
        m.setRemoteServer(pin: Self.pin)
        m.setRemoteRoot("~/Developer/Site")
        m.setOpensOn(.remote)
        m.setRootPath("")
        #expect(m.validate().errors.isEmpty && m.validate().warnings.isEmpty)
        #expect(!m.hasLocalFolder)
        #expect(m.save()?.rootPath == "")
        let saved = try #require(fixture.reloaded().project(id: project.id))
        #expect(saved.rootPath == "" && saved.opensRemotely)
        #expect(m.draft?.rootPath == "" && !m.isDirty)
        #expect(m.listEntries.map(\.path) == ["gordon:~/Developer/Site"])
        m.setName("Renamed")
        #expect(m.listEntries.map(\.path) == ["gordon:~/Developer/Site"])
        #expect(m.save() != nil)
        let raw = String(decoding: try Data(contentsOf: fixture.projectsFile), as: UTF8.self)
        #expect(raw.contains("no-local-folder") && !raw.contains("\"rootPath\" : \"\""))
    }

    @Test func clearingTheRemoteAsksForAFolderAgain() throws {
        let fixture = try EditorFixture()
        let (store, _) = try stored(fixture, remote: ProjectRemote(serverKeyHash: Self.pin, serverName: "gordon", rootPath: "~/x"), opensOn: .remote)
        let m = model(fixture, store: store)
        m.setRootPath("")
        #expect(m.canSave)
        m.setRemoteServer(pin: nil)
        #expect(m.validate().errors == [.root: "Choose the Project's root folder."])
        #expect(m.save() == nil)
    }

    @Test func choosingAServerDropsThePlaceholderRoot() throws {
        let fixture = try EditorFixture()
        let m = model(fixture, store: fixture.store())
        var draft = ProjectDraft(name: "Captured", rootPath: NSHomeDirectory(), color: .pink)
        draft.rootNeedsChoosing = true
        m.requestNavigation(.newDraft(draft))
        #expect(m.validate().errors[.root] != nil)
        m.setRemoteServer(pin: Self.pin)
        #expect(m.draft?.rootPath == "")
        #expect(m.draft?.remote?.rootPath == "~/recent", "the placeholder isn't written as the server's folder")
        #expect(m.validate().errors.isEmpty)
        m.setRemoteServer(pin: nil)
        #expect(m.validate().errors == [.root: "Choose the Project's root folder."])
    }

    @Test func theSameRootTextIsNotAChoice() throws {
        let fixture = try EditorFixture()
        let m = model(fixture, store: fixture.store())
        let field = ProjectEditorField.tabDirectory(slot: 0, tab: 0)
        var draft = ProjectDraft(name: "Captured", rootPath: NSHomeDirectory(), color: .pink)
        draft.rootNeedsChoosing = true
        draft.captureNotes = [field: "note"]
        m.requestNavigation(.newDraft(draft))
        m.setRootPath(NSHomeDirectory())
        #expect(m.draft?.captureNotes == [field: "note"])
        #expect(m.validate().errors[.root]?.hasPrefix("Batty could not tell") == true)
        #expect(m.save() == nil)
        m.setRemoteServer(pin: Self.pin)
        #expect(m.draft?.rootPath == "")
        #expect(m.draft?.remote?.rootPath == "~/recent")

        // The home folder typed out is a choice.
        m.requestNavigation(.newDraft(draft))
        m.resolveUnsaved(.discard)
        #expect(m.draft?.rootNeedsChoosing == true)
        m.setRootPath("~")
        #expect(m.draft?.rootNeedsChoosing == false)
        #expect(m.validate().errors.isEmpty)
    }

    @Test func theSameNameKeepsTheSaveError() throws {
        let fixture = try EditorFixture()
        let m = model(fixture, store: fixture.store())
        m.requestNavigation(.newDraft(ProjectDraft(name: "Captured", rootPath: "", color: .pink)))
        #expect(m.save() == nil && m.saveError != nil)
        m.setName("Captured")
        #expect(m.saveError != nil)
        m.setName("Other")
        #expect(m.saveError == nil)
    }

    @Test func aRecentRemoteFolderNamesAnUntitledProject() throws {
        let fixture = try EditorFixture()
        let m = model(fixture, store: fixture.store())
        m.requestNavigation(.newDraft(ProjectDraft(name: ProjectEditorViewModel.untitledName, rootPath: "", color: .pink)))
        m.setRemoteServer(pin: Self.pin)
        m.chooseRecentRemoteFolder("~/Developer/notes")
        #expect(m.draft?.remote?.rootPath == "~/Developer/notes")
        #expect(m.draft?.name == "notes")
        m.chooseRecentRemoteFolder("/srv/site")
        #expect(m.draft?.name == "site", "an automatic name follows the folder")
        m.setName("Mine")
        m.chooseRecentRemoteFolder("/srv/other")
        #expect(m.draft?.name == "Mine")
        m.setName("")
        m.setRootPath(fixture.root.path)
        m.chooseRecentRemoteFolder("/srv/third")
        #expect(m.draft?.name == "", "with a folder on this Mac that one names it")
    }

    @Test func theRootPanelStartsNowhereWithoutAFolder() throws {
        let fixture = try EditorFixture()
        let (store, _) = try stored(fixture)
        let m = model(fixture, store: store)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        var starts: [URL?] = []
        m.setRootPath(fixture.root.path)
        ProjectEditorPanels.chooseRoot(for: m, window: window) { panel, _, _ in starts.append(panel.directoryURL) }
        m.setRootPath("")
        ProjectEditorPanels.chooseRoot(for: m, window: window) { panel, _, _ in starts.append(panel.directoryURL) }
        #expect(starts.first??.standardizedFileURL.path == fixture.root.standardizedFileURL.path)
        // An empty path as a URL is the current directory.
        #expect(starts.last??.standardizedFileURL.path != URL(fileURLWithPath: "").standardizedFileURL.path)
    }

    @Test func saveKeepsANewerSyncedRemoteNotEditedHere() {
        let baseline = Project(name: "Site", rootPath: "/tmp/site")
        var stored = baseline
        stored.remote = ProjectRemote(serverKeyHash: Self.pin, serverName: "gordon", rootPath: "~/Site")
        stored.opensOn = .remote
        var edited = baseline
        edited.name = "Renamed"
        edited = edited.rebased(from: baseline, onto: stored).project
        #expect(edited.remote == stored.remote)
        #expect(edited.opensOn == .remote)
        #expect(edited.name == "Renamed")
    }

    @Test func aRemoteEditedHereWinsOverTheSyncedOne() {
        let baseline = Project(name: "Site", rootPath: "/tmp/site")
        var stored = baseline
        stored.remote = ProjectRemote(serverKeyHash: Self.pin, serverName: "gordon", rootPath: "~/Site")
        var edited = baseline
        edited.remote = ProjectRemote(serverKeyHash: "ffee", serverName: "other", rootPath: "~/Mine")
        edited = edited.rebased(from: baseline, onto: stored).project
        #expect(edited.remote?.serverKeyHash == "ffee")
    }
}
