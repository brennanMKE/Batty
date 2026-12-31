// UnopenedProjectFolderTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

/// A Tab whose folder was missing when its Project opened keeps that folder
/// when its Session is saved (#1209).
@MainActor
struct UnopenedProjectFolderTests {
    @MainActor
    private struct World {
        let fixture: ProjectBackgroundFixture
        let store: AppStateStore
        let project: Project
        let session: SessionRuntime

        var root: String { fixture.root.path }
        var tabs: [TabRuntime] { session.tree.allPanes.flatMap(\.tabs) }

        func update(_ session: SessionRuntime? = nil, in store: AppStateStore? = nil) -> ProjectDraft {
            SaveSessionAsProject.draft(for: session ?? self.session, destination: .update(project.id), store: store ?? self.store)
        }

        func make(_ folder: String) throws {
            try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
    }

    /// `api` is missing when the Project opens, and there again afterwards.
    private func world(_ folder: String = "api", isBack: Bool = true) throws -> World {
        let fixture = try ProjectBackgroundFixture()
        let store = fixture.appStore()
        var layout = ProjectLayout.preset(.singlePane)
        layout.root = .pane(.terminal(tabs: [ProjectTab(title: "build", workingDirectory: folder, startupCommand: "make"), ProjectTab(title: "web", workingDirectory: "web")]))
        var project = fixture.project(name: "Site", background: nil, layout: layout)
        project.approvedCommandsHash = project.startupCommandsHash
        try store.projectStore.upsert(project)
        try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent("web"), withIntermediateDirectories: true)
        let session = try store.openProject(id: project.id, mode: .openNew, contentFactory: noContent).session
        let world = World(fixture: fixture, store: store, project: try #require(store.projectStore.project(id: project.id)), session: session)
        #expect(world.tabs.map { SessionProjectCapture.workingDirectory(of: $0) } == [world.root, world.root + "/web"])
        if isBack { try world.make("api") }
        return world
    }

    private func folders(_ draft: ProjectDraft) -> [String] { draft.layout.panes.flatMap(\.tabs).map(\.workingDirectory) }

    @Test(arguments: [true, false]) func updateKeepsATabsMissingFolder(isBack: Bool) throws {
        let world = try world(isBack: isBack)
        let draft = world.update()
        #expect(folders(draft) == ["api", "web"])
        #expect(draft.captureNotes.isEmpty)
        let model = ProjectEditorViewModel(store: world.store.projectStore, folders: .allPresent(), backgrounds: world.store.projectBackgrounds)
        ProjectEditorWindowController.connectSaves(of: model, to: world.store)
        model.requestNavigation(.newDraft(draft))
        let saved = try #require(model.save())
        #expect(saved.layout.panes[0].tabs[0] == ProjectTab(title: "build", workingDirectory: "api", startupCommand: "make"))
        #expect(saved.approvedCommandsHash == saved.startupCommandsHash, "the approval still fits")
        #expect(folders(world.update()) == ["api", "web"], "and again")
    }

    /// As saved, to the letter, so that the approval still fits.
    @Test func theFolderKeepsItsSpelling() throws {
        #expect(folders(try world("./api/").update()) == ["./api/", "web"])
    }

    @Test func editFromSessionKeepsATabsFolder() async throws {
        let world = try world()
        let outcome = await world.store.editProjectForXPC(ProjectWriteRequest(target: "Site", layout: .fromSession(world.session.id)))
        guard case .success = outcome else { Issue.record("\(outcome)"); return }
        #expect(world.store.projectStore.project(id: world.project.id)?.layout.panes[0].tabs.map(\.workingDirectory) == ["api", "web"])
    }

    @Test func aTabThatWentElsewhereSavesWhereItIs() throws {
        let world = try world()
        world.tabs[0].applyReportedWorkingDirectory(world.root + "/web")
        #expect(folders(world.update()) == ["web", "web"])
        world.tabs[0].applyReportedWorkingDirectory(world.root)
        #expect(folders(world.update()) == ["api", "web"], "back where Batty put it")
    }

    /// The shell can report the root under another spelling.
    @Test func anotherSpellingOfTheRootIsStillThere() throws {
        let world = try world()
        let link = world.fixture.base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: world.fixture.root)
        world.tabs[0].applyReportedWorkingDirectory(link.path)
        #expect(folders(world.update()) == ["api", "web"])
    }

    @Test func aTabSavedInTheRootStaysThere() throws {
        let world = try world(".")
        #expect(world.tabs[0].unopenedProjectFolder == nil)
        #expect(folders(world.update()) == [".", "web"])
    }

    @Test func aTabsFolderClearedInTheProjectEditorStaysCleared() async throws {
        let world = try world()
        let model = ProjectEditorViewModel(store: world.store.projectStore, initialSelection: world.project.id, folders: .allPresent(), backgrounds: world.store.projectBackgrounds)
        ProjectEditorWindowController.connectSaves(of: model, to: world.store)
        model.setTabDirectory(0, ".")
        #expect(model.save() != nil)
        // Compared with the stored Project, as the editor and the CLI do.
        let update = ProjectEditorViewModel(store: world.store.projectStore, folders: .allPresent(), backgrounds: world.store.projectBackgrounds)
        update.requestNavigation(.newDraft(world.update()))
        #expect(update.panes[0].tabs.map(\.workingDirectory) == [".", "web"])
        #expect(update.openConflicts.isEmpty)
        let new = SaveSessionAsProject.draft(for: world.session, destination: .newProject, store: world.store)
        #expect(folders(new) == [".", "web"])
        let outcome = await world.store.editProjectForXPC(ProjectWriteRequest(target: "Site", layout: .fromSession(world.session.id)))
        guard case .success = outcome else { Issue.record("\(outcome)"); return }
        #expect(world.store.projectStore.project(id: world.project.id)?.layout.panes[0].tabs.map(\.workingDirectory) == [".", "web"])
    }

    /// The Session didn't choose the root, so another Mac's new folder for the
    /// Tab is no conflict, also with a Tab added here.
    @Test(arguments: [true, false]) func aFolderChangedOnAnotherMacIsNoConflict(addsATab: Bool) throws {
        let world = try world()
        var changed = world.project
        changed.layout.setFolder("docs", at: .tabDirectory(slot: 0, tab: 0))
        try world.store.projectStore.upsert(changed)
        if addsATab {
            world.session.tree.allPanes[0].tabs.append(TabRuntime(titleOverride: "extra", workingDirectory: world.root, hostBridgeFactory: .disabled))
        }
        let model = ProjectEditorViewModel(store: world.store.projectStore, folders: .allPresent(), backgrounds: world.store.projectBackgrounds)
        model.requestNavigation(.newDraft(world.update()))
        #expect(model.openConflicts.isEmpty)
        #expect(model.panes[0].tabs.map(\.workingDirectory) == ["docs", "web"] + (addsATab ? ["."] : []))
    }

    @Test func saveAsNewProjectKeepsATabsFolderFromTheSameRoot() throws {
        let world = try world()
        let draft = SaveSessionAsProject.draft(for: world.session, destination: .newProject, store: world.store)
        #expect(draft.rootPath == world.root)
        #expect(folders(draft) == ["api", "web"])
    }

    @Test func anotherRootMeasuresTheMeantFolder() throws {
        let world = try world()
        func draft(_ root: String) -> ProjectDraft {
            SaveSessionAsProject.draft(for: world.session, destination: .newProject, place: .init(root: root), store: world.store)
        }
        #expect(folders(draft(world.fixture.base.path)) == ["root/api", "root/web"])
        #expect(folders(draft(world.root + "/api")) == [".", "."])
        #expect(draft(world.root + "/api").captureNotes.keys.map { $0 } == [.tabDirectory(slot: 0, tab: 1)])
        // The same when the root is changed in the Project Editor.
        let model = ProjectEditorViewModel(store: world.store.projectStore, folders: .allPresent(), suggestName: { _ in nil })
        model.requestNavigation(.newDraft(draft(world.root)))
        model.setRootPath(world.fixture.base.path)
        #expect(model.panes[0].tabs.map(\.workingDirectory) == ["root/api", "root/web"])
        model.setRootPath(world.root)
        #expect(model.panes[0].tabs.map(\.workingDirectory) == ["api", "web"])
    }

    @Test func aRelaunchKeepsATabsFolder() throws {
        let world = try world()
        let file = try HostLayoutSnapshot.capture(windows: world.store.windows) { _ in nil }.encoded()
        let snapshot: HostLayoutSnapshot = try #require(HostLayoutSnapshot.decode(file))
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero), localFolders: .unhurried(), preferences: world.fixture.testDefaults.defaults,
            projectsFileURL: world.fixture.projectsFile, layoutSnapshot: snapshot)
        store.projectBackgrounds = world.fixture.library
        let session = try #require(store.windows.flatMap(\.sessions).first { $0.projectID == world.project.id })
        #expect(session.tree.allPanes[0].tabs[0].unopenedProjectFolder == world.tabs[0].unopenedProjectFolder)
        let draft = world.update(session, in: store)
        #expect(folders(draft) == ["api", "web"])
        #expect(draft.layout.panes[0].tabs.map(\.startupCommand) == ["make", nil])
    }

    @Test func aFolderThatLeavesTheRootIsNotRemembered() throws {
        let world = try world("../out")
        #expect(world.tabs[0].unopenedProjectFolder?.problem == .outsideRoot)
        #expect(folders(world.update()) == [".", "web"])
    }

    // MARK: - The layout file

    private func rewritten(_ snapshot: HostLayoutSnapshot, _ change: (inout [String: Any]) -> Void) throws -> HostLayoutSnapshot {
        func rewrite(_ value: Any) -> Any {
            if let list = value as? [Any] { return list.map(rewrite) }
            guard var object = value as? [String: Any] else { return value }
            if object["unopenedFolder"] != nil { change(&object) }
            return object.mapValues(rewrite)
        }
        let json = rewrite(try JSONSerialization.jsonObject(with: snapshot.encoded()))
        guard case .loaded(let read, let losses) = HostLayoutSnapshot.load(try JSONSerialization.data(withJSONObject: json)) else {
            throw CocoaError(.coderReadCorrupt)
        }
        #expect(losses == 0, "the file isn't set aside")
        return read
    }

    @Test func theLayoutFileHasItOnlyForSuchATab() throws {
        let world = try world()
        let snapshot = HostLayoutSnapshot.capture(windows: world.store.windows) { _ in nil }
        let tabs = snapshot.restorable.flatMap { $0.sessions.filter { $0.id == world.session.id }.flatMap { $0.layout.panes.flatMap(\.tabs) } }
        #expect(tabs.map { $0.unopenedFolder } == [world.tabs[0].unopenedProjectFolder, nil])
        #expect(world.tabs[0].unopenedProjectFolder != nil)
        let text = String(decoding: try snapshot.encoded(), as: UTF8.self)
        #expect(text.contains("unopenedFolder"))
        world.tabs[0].unopenedProjectFolder = nil
        #expect(!String(decoding: try HostLayoutSnapshot.capture(windows: world.store.windows) { _ in nil }.encoded(), as: UTF8.self).contains("unopenedFolder"))
    }

    @Test func anUnreadableUnopenedFolderCostsOnlyItself() throws {
        let world = try world()
        let snapshot = HostLayoutSnapshot.capture(windows: world.store.windows) { _ in nil }
        for damaged in ["text", 7, ["root": "/x"], ["root": "/x", "relative": "api", "problem": ["newKind": [:]]]] as [Any] {
            let read = try rewritten(snapshot) { $0["unopenedFolder"] = damaged }
            let tabs = read.restorable.flatMap { $0.sessions.filter { $0.id == world.session.id }.flatMap { $0.layout.panes.flatMap(\.tabs) } }
            #expect(tabs.map(\.id) == world.tabs.map(\.id))
            #expect(tabs.allSatisfy { $0.unopenedFolder == nil })
            #expect(tabs.map(\.startup?.command) == ["make", nil])
        }
    }
}
