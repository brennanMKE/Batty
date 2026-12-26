// CapturedFoldersTests.swift

import BattyXPCCore
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

/// A captured Session's folders are measured again when the root or the
/// Remote folder changes in the Project Editor (#1168).
@MainActor
struct CapturedFoldersTests {
    @MainActor
    private final class World {
        let base: URL
        let store: AppStateStore

        init() throws {
            base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-folders-\(UUID().uuidString)")
            for sub in ["proj/api", "proj/web", "other"] {
                try FileManager.default.createDirectory(at: base.appendingPathComponent(sub), withIntermediateDirectories: true)
            }
            store = AppStateStore(
                nameCache: SessionNameCache(fileURL: base.appendingPathComponent("cache.json")),
                projectsFileURL: base.appendingPathComponent("projects.json"))
        }

        deinit { try? FileManager.default.removeItem(at: base) }

        var proj: String { base.path + "/proj" }

        func session(_ folders: [String], git: String? = nil) -> SessionRuntime {
            let tabs = folders.map { TabRuntime(workingDirectory: base.path + "/" + $0, hostBridgeFactory: .disabled) }
            let terminal = SplitTreeNode.leaf(PaneRuntime(tabs: tabs))
            guard let git else { return SessionRuntime(title: "Site", tree: SplitTree(root: terminal)) }
            let content = GitStatusPaneContent(directoryPath: base.path + "/" + git)
            let view = SplitTreeNode.leaf(PaneRuntime(kind: .gitStatus, isSessionSelected: false, contentFactory: { _ in content }))
            return SessionRuntime(title: "Site", tree: SplitTree(root: .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: terminal, right: view)))
        }

        func editor(_ draft: ProjectDraft? = nil) -> ProjectEditorViewModel {
            let model = ProjectEditorViewModel(store: store.projectStore, folders: .allPresent(), suggestName: { _ in nil })
            ProjectEditorWindowController.connectSaves(of: model, to: store)
            if let draft { model.requestNavigation(.newDraft(draft)) }
            return model
        }

        func newProject(_ folders: [String], git: String? = nil) -> ProjectEditorViewModel {
            editor(SaveSessionAsProject.draft(for: session(folders, git: git), destination: .newProject, store: store))
        }
    }

    private func folders(_ model: ProjectEditorViewModel) -> [String] { model.panes.flatMap(\.tabs).map(\.workingDirectory) }
    private func noted(_ model: ProjectEditorViewModel) -> Set<ProjectEditorField> { Set(model.draft?.captureNotes.keys.map { $0 } ?? []) }
    private static func tab(_ index: Int) -> ProjectEditorField { .tabDirectory(slot: 0, tab: index) }

    // MARK: - The root

    /// The issue's steps, with Choose… and typed.
    @Test(arguments: [true, false]) func choosingAnotherRootKeepsTheTabsFolders(chosen: Bool) throws {
        let world = try World()
        let model = world.newProject(["proj/api", "proj/web"])
        #expect(folders(model) == [".", "."])
        #expect(noted(model) == [Self.tab(1)])
        if chosen { model.applyChosenRoot(URL(fileURLWithPath: world.proj)) } else { model.setRootPath(world.proj) }
        #expect(noted(model).isEmpty)
        let saved = try #require(model.save())
        #expect(saved.layout.panes[0].tabs.map(\.workingDirectory) == ["api", "web"])
    }

    /// The same in the editor's fields.
    @Test func theFieldsShowTheMeasuredFoldersWithoutTheWarning() async throws {
        let world = try World()
        let model = world.newProject(["proj/api", "proj/web"])
        let warning = try #require(model.draft?.captureNotes[Self.tab(1)])
        let snapshot = HeaderSnapshot(ProjectEditorView(model: model), size: CGSize(width: 1120, height: 1000))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        #expect(snapshot.texts.contains { $0.characters == warning.count }, "\(snapshot.texts)")

        model.setRootPath(world.proj)
        await snapshot.probe.settleConverged()
        let (api, web) = (try snapshot.field("api"), try snapshot.field("web"))
        #expect(api.maxY < web.minY)
        #expect(!snapshot.texts.contains { $0.characters == warning.count })
    }

    @Test func typingTheRootLetterByLetterEndsTheSame() throws {
        let world = try World()
        let model = world.newProject(["proj/api", "proj/web"])
        for length in 0...world.proj.count { model.setRootPath(String(world.proj.prefix(length))) }
        #expect(folders(model) == ["api", "web"])
        #expect(noted(model).isEmpty)
    }

    @Test func aNoteGoesOnlyWhenItsFolderFits() throws {
        let world = try World()
        let model = world.newProject(["proj/api", "proj/web", "other"])
        #expect(noted(model) == [Self.tab(1), Self.tab(2)])
        model.setRootPath(world.proj)
        #expect(folders(model) == ["api", "web", "."])
        #expect(noted(model) == [Self.tab(2)])
        model.setRootPath(world.base.path)
        #expect(folders(model) == ["proj/api", "proj/web", "other"])
        #expect(noted(model).isEmpty)
    }

    @Test func goingBackToTheFirstRootGivesTheFirstResult() throws {
        let world = try World()
        let model = world.newProject(["proj/api", "proj/web"], git: "proj/web")
        let first = try #require(model.draft)
        #expect(first.captureNotes.count == 2)
        model.setRootPath(world.proj)
        model.setRootPath(first.rootPath)
        #expect(model.draft == first)
    }

    @Test func aRelativeRootMeasuresNothing() throws {
        let world = try World()
        let model = world.newProject(["proj/api", "proj/api/src"])
        #expect(folders(model) == [".", "src"])
        for root in ["", "proj", "  "] {
            model.setRootPath(root)
            #expect(folders(model) == [".", "src"])
        }
    }

    @Test func theGitStatusFolderIsMeasuredAgain() throws {
        let world = try World()
        let model = world.newProject(["proj/api"], git: "proj/web")
        #expect(model.panes[1].repositoryPath == nil)
        #expect(noted(model) == [.repository(slot: 1)])
        model.applyChosenRoot(URL(fileURLWithPath: world.proj))
        #expect(model.panes[1].repositoryPath == "web")
        #expect(noted(model).isEmpty)
    }

    @Test func aFolderSetByHandStays() async throws {
        let world = try World()
        let model = world.newProject(["proj/api", "proj/web", "proj/web"], git: "proj/web")
        model.setTabDirectory(1, "docs")
        model.setTabDirectory(2, "x")
        model.setTabDirectory(2, ".")
        model.selectSlot(1)
        model.setRepositoryPath("repo")
        model.setRootPath(world.proj)
        #expect(folders(model) == ["api", "docs", "."])
        #expect(model.panes[1].repositoryPath == "repo")
        #expect(noted(model).isEmpty)

        model.selectSlot(0)
        let target = try #require(model.folderTarget(tab: 0))
        #expect(await model.applyChosenDirectory(URL(fileURLWithPath: world.proj + "/web"), for: target))
        model.setRootPath(world.base.path)
        #expect(folders(model) == ["web", "docs", "."])
    }

    @Test func removingATabKeepsTheOthersFolders() throws {
        let world = try World()
        let model = world.newProject(["proj/api", "other", "proj/web"])
        model.removeTab(at: 1)
        model.setRootPath(world.proj)
        #expect(folders(model) == ["api", "web"])
        #expect(noted(model).isEmpty)
    }

    /// The Terminal Pane comes back out of the stash with its folders measured
    /// from the root that was typed meanwhile.
    @Test func aPaneThatWasAnotherKindMeanwhileIsMeasuredToo() throws {
        let world = try World()
        let model = world.newProject(["proj/api", "proj/web"])
        model.setKind(.gitStatus)
        model.setRootPath(world.proj)
        model.setKind(.terminal)
        #expect(folders(model) == ["api", "web"])
    }

    @Test func aPresetKeepsTheFoldersOfThePanesThatStay() throws {
        let world = try World()
        let model = world.newProject(["proj/api", "proj/web"], git: "proj/web")
        model.changePreset(to: .singlePane, confirmDrop: true)
        model.setRootPath(world.proj)
        #expect(folders(model) == ["api", "web"])
        #expect(model.slotCount == 1)
    }

    /// The Session is compared with folders measured like the saved ones, so
    /// a later change on another Mac isn't taken for a conflict.
    @Test func theSessionIsComparedWithTheMeasuredFolders() throws {
        let world = try World()
        let session = try #require(world.store.windows.first?.sessions.first)
        session.tree.root = world.session(["proj/api", "proj/web"]).tree.root
        let model = world.editor(SaveSessionAsProject.draft(for: session, destination: .newProject, store: world.store))
        model.setRootPath(world.proj)
        let saved = try #require(model.save())
        #expect(session.projectID == saved.id)
        #expect(session.projectBase(for: saved.id)?.layout.panes[0].tabs.map(\.workingDirectory) == ["api", "web"])

        var changed = saved
        changed.layout.setFolder("docs", at: Self.tab(1))
        try world.store.projectStore.upsert(changed)
        let update = world.editor(SaveSessionAsProject.draft(for: session, destination: .update(saved.id), store: world.store))
        #expect(folders(update) == ["api", "docs"])
        #expect(update.openConflicts.isEmpty)
    }

    // MARK: - Copy and Update

    @Test func copyFromCurrentSessionIsMeasuredAgain() throws {
        let world = try World()
        let session = world.session(["proj/api", "proj/web"])
        for placeholder in [true, false] {
            let model = ProjectEditorViewModel(
                store: world.store.projectStore, folders: .allPresent(), suggestName: { _ in nil },
                copySession: { draft, _, _ in SaveSessionAsProject.copy(of: session, into: draft, store: world.store) })
            var draft = ProjectDraft(name: "Mine", rootPath: world.base.path + "/other", color: .pink)
            draft.rootNeedsChoosing = placeholder
            model.requestNavigation(.newDraft(draft))
            #expect(model.copyFromCurrentSession(confirmDiscard: true) == .applied)
            #expect(folders(model) == [".", "."])
            #expect(noted(model) == [Self.tab(0), Self.tab(1)])
            model.applyChosenRoot(URL(fileURLWithPath: world.proj))
            #expect(folders(model) == ["api", "web"])
            #expect(noted(model).isEmpty)
        }
    }

    private func stored(_ world: World, root: String, _ folders: [String]) throws -> Project {
        let project = Project(name: "Site", rootPath: root, layout: ProjectLayout(root: .pane(.terminal(tabs: folders.enumerated().map { ProjectTab(title: "t\($0.offset)", workingDirectory: $0.element) }))))
        try world.store.projectStore.upsert(project)
        return try #require(world.store.projectStore.project(id: project.id))
    }

    private func opened(_ world: World, _ project: Project) throws -> SessionRuntime {
        try world.store.openProject(id: project.id, mode: .openNew, contentFactory: noContent).session
    }

    @Test func anUpdateIsMeasuredAgain() throws {
        let world = try World()
        let project = try stored(world, root: world.proj, ["api", "web"])
        let session = try opened(world, project)
        let model = world.editor(SaveSessionAsProject.draft(for: session, destination: .update(project.id), store: world.store))
        #expect(folders(model) == ["api", "web"])
        model.setRootPath(world.base.path)
        #expect(folders(model) == ["proj/api", "proj/web"])
    }

    /// Another Mac set the folder above as the root. The Tab that changed
    /// folder here is measured from it; the one that didn't is as stored there.
    @Test func aSyncedRootIsMeasuredToo() throws {
        let world = try World()
        let project = try stored(world, root: world.proj, ["api", "web"])
        let session = try opened(world, project)
        session.tree.allPanes[0].tabs[1].applyReportedWorkingDirectory(world.proj + "/web/src")
        let model = world.editor(SaveSessionAsProject.draft(for: session, destination: .update(project.id), store: world.store))
        #expect(folders(model) == ["api", "web/src"])
        var moved = project
        moved.rootPath = world.base.path
        try world.store.projectStore.upsert(moved)
        #expect(model.draft?.rootPath == world.base.path)
        #expect(folders(model) == ["api", "proj/web/src"])
    }

    /// The root and a Tab's folder were changed before the Update. The Tab is
    /// where it was opened, so the change is no conflict.
    @Test func aRootAndFolderChangedBeforeTheUpdateAreNoConflict() throws {
        let world = try World()
        let project = try stored(world, root: world.proj, ["api", "web"])
        let session = try opened(world, project)
        var moved = project
        moved.rootPath = world.base.path
        moved.layout.setFolder("other", at: Self.tab(0))
        moved.layout.setFolder("proj/web", at: Self.tab(1))
        try world.store.projectStore.upsert(moved)
        let model = world.editor(SaveSessionAsProject.draft(for: session, destination: .update(project.id), store: world.store))
        #expect(model.openConflicts.isEmpty)
        #expect(model.draft?.rootPath == world.base.path)
        #expect(folders(model) == ["other", "proj/web"])

        session.tree.allPanes[0].tabs[0].applyReportedWorkingDirectory(world.proj + "/web")
        let edited = world.editor(SaveSessionAsProject.draft(for: session, destination: .update(project.id), store: world.store))
        #expect(edited.openConflicts == [.tabFolderAndCommand(slot: 0, tab: 0)], "a Tab that went elsewhere is asked about")
    }

    @Test func aStoredProjectsFoldersAreLeftAlone() throws {
        let world = try World()
        let project = try stored(world, root: world.proj + "/api", [".", "src"])
        let model = world.editor()
        model.requestSelect(project.id)
        model.setRootPath(world.proj)
        #expect(folders(model) == [".", "src"])
        #expect(noted(model).isEmpty)
    }

    @Test func theImageAndServerNotesSurviveANewRoot() throws {
        let world = try World()
        var draft = SaveSessionAsProject.draft(for: world.session(["proj/api"]), destination: .newProject, store: world.store)
        draft.captureNotes = [.background: "image", .remoteServer: "server", .root: "root"]
        let model = world.editor(draft)
        model.setRootPath(world.proj)
        #expect(model.draft?.captureNotes == [.background: "image", .remoteServer: "server"])
    }

    // MARK: - The Remote folder

    private static let gordon = RemoteServerRef(pin: "aa11", name: "gordon")
    private static let rimu = RemoteServerRef(pin: "bb22", name: "rimu")

    private func remoteTab(_ folder: String, on server: RemoteServerRef = gordon) -> TabRuntime {
        let request = RemoteTerminalRequest.create(workingDirectory: nil, command: nil, labels: [:], tags: [])
        let tab = TabRuntime(remote: RemoteTabSpec(server: server, request: request, channel: FakeRemoteChannel(), clock: TestClock()))
        tab.applyReportedWorkingDirectory(folder)
        return tab
    }

    private func remoteEditor(_ f: RemoteProjectFixture, _ tabs: [TabRuntime]) throws -> ProjectEditorViewModel {
        let session = try #require(f.store.windows.first?.sessions.first)
        session.tree.root = .leaf(PaneRuntime(tabs: tabs))
        let model = ProjectEditorViewModel(
            store: f.store.projectStore, folders: .allPresent(), suggestName: { _ in nil }, featureFlags: f.store.featureFlags,
            remoteServers: { f.directory.servers }, remoteGateOpen: { true })
        model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .newProject, store: f.store, nameForRoot: { _ in nil })))
        return model
    }

    private func remoteFixture() throws -> RemoteProjectFixture {
        try RemoteProjectFixture(plainSession: true, remoteViews: true, servers: [RemoteProjectFixture.gordon, RemoteProjectOpenTests.rimu])
    }

    @Test func anotherRemoteFolderIsMeasuredAgain() throws {
        let f = try remoteFixture()
        defer { f.tearDown() }
        let model = try remoteEditor(f, [remoteTab("/srv/app/web"), remoteTab("/srv/app/api")])
        #expect(model.draft?.remote?.rootPath == "/srv/app")
        #expect(folders(model) == ["web", "api"])
        model.setRemoteRoot("/srv/app/web")
        #expect(folders(model) == [".", "."])
        #expect(noted(model) == [Self.tab(1)])
        for path in ["", "srv", "/s", "/srv"] { model.setRemoteRoot(path) }
        #expect(folders(model) == ["app/web", "app/api"])
        #expect(noted(model).isEmpty)
    }

    @Test func aServerTabIsNeverMeasuredFromTheRootHere() throws {
        let f = try remoteFixture()
        defer { f.tearDown() }
        let model = try remoteEditor(f, [remoteTab(f.base.path + "/app/web"), remoteTab(f.base.path + "/app/api")])
        model.setRootPath(f.base.path)
        #expect(folders(model) == ["web", "api"])
        // Nor from the folder of a server it isn't on.
        model.setRemoteServer(pin: "bb22")
        model.setRemoteRoot(f.base.path)
        #expect(folders(model) == ["web", "api"])
        #expect(noted(model).isEmpty)
    }

    @Test func choosingTheServerOfAMixedSessionMeasuresItsTabs() throws {
        let f = try remoteFixture()
        defer { f.tearDown() }
        let local = TabRuntime(workingDirectory: f.base.path + "/here", hostBridgeFactory: .disabled)
        let model = try remoteEditor(f, [local, remoteTab("/srv/app/web"), remoteTab("/srv/app", on: Self.rimu)])
        #expect(folders(model) == [".", ".", "."])
        #expect(noted(model) == [.remoteServer, Self.tab(1), Self.tab(2)])
        model.setRemoteServer(pin: "aa11")
        model.setRemoteRoot("/srv/app")
        #expect(folders(model) == [".", "web", "."])
        #expect(noted(model) == [Self.tab(2)])
    }
}
