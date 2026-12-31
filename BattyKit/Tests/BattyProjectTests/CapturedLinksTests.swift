// CapturedLinksTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Capturing a Session never waits on the main thread for a folder whose disk
/// doesn't answer (#1124).
@MainActor
final class CapturedLinksTests {
    private let held = HeldFolders()
    private let defaults = TestDefaults()
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-links-\(UUID().uuidString)")
    private let store: AppStateStore
    private let app = "/Users/test/app"
    private let dead = "/Volumes/Dead/site"
    private var opened: [ProjectDraft] = []
    private static let first = ProjectEditorField.tabDirectory(slot: 0, tab: 0)
    private static let second = ProjectEditorField.tabDirectory(slot: 0, tab: 1)

    init() {
        store = Self.makeStore(held, defaults, base)
        for folder in ["", "/src", "/docs"] { held.disk.addFolder(app + folder) }
        held.disk.hold("/Volumes/Dead")
    }

    @MainActor deinit {
        held.disk.releaseAll()
        defaults.tearDown()
        try? FileManager.default.removeItem(at: base)
    }

    private static func makeStore(_ held: HeldFolders, _ defaults: TestDefaults, _ base: URL, snapshot: HostLayoutSnapshot? = nil) -> AppStateStore {
        AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero), localFolders: held.folders, preferences: defaults.defaults,
            projectsFileURL: base.appendingPathComponent("projects.json"), layoutSnapshot: snapshot)
    }

    private func session(_ folders: [String], in store: AppStateStore? = nil) throws -> SessionRuntime {
        let session = try #require((store ?? self.store).windows.first?.sessions.first)
        session.tree.root = .leaf(PaneRuntime(tabs: folders.enumerated().map {
            TabRuntime(titleOverride: "t\($0.offset)", workingDirectory: $0.element, hostBridgeFactory: .disabled)
        }))
        return session
    }

    /// A stored Project, and `session` as one of its Sessions.
    private func link(_ session: SessionRuntime, folders: [String], commands: [String?] = [], root: String? = nil) throws -> Project {
        let tabs = folders.enumerated().map { index, folder in
            ProjectTab(title: "t\(index)", workingDirectory: folder, startupCommand: commands.indices.contains(index) ? commands[index] : nil)
        }
        let project = Project(name: "App", rootPath: root ?? app, layout: ProjectLayout(root: .pane(.terminal(tabs: tabs)), preset: .singlePane))
        try store.projectStore.upsert(project)
        let stored = try #require(store.projectStore.project(id: project.id))
        session.linkProject(id: stored.id, symbol: nil, symbolName: nil)
        session.setProjectBase(stored)
        for (index, tab) in session.tree.allPanes.flatMap(\.tabs).enumerated() {
            tab.projectBackgroundSeed = ProjectBackgroundSeed(slot: 0, tab: index, value: nil)
            tab.projectStartupCommand = tabs[index].startupCommand
            tab.startupCommandRecord = .sure
        }
        return stored
    }

    private func begin(_ session: SessionRuntime, _ destination: SaveSessionAsProject.Destination = .newProject) {
        SaveSessionAsProject.begin(session: session, destination: destination, store: store, open: { self.opened.append($1) })
    }

    /// Lets the wait for the held folder end, after `answering` folders have answered.
    private func expire(answering: Int = 1) async {
        #expect(await held.disk.started.next() == dead)
        for _ in 0..<answering { _ = await held.returned.next() }
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.advance(by: .seconds(1))
    }

    private func folders(_ draft: ProjectDraft?) -> [String]? { draft?.layout.panes.flatMap(\.tabs).map(\.workingDirectory) }

    // MARK: - Save Session as Project

    @Test func folderInsideTheRootAsksForNothing() throws {
        begin(try session([app, app + "/src"]))
        #expect(folders(opened.first) == [".", "src"])
        #expect(store.sessionSaveTasks.isEmpty)
        #expect(held.disk.calls.isEmpty)
    }

    @Test func savingWithAHeldFolderOpensAfterOneSecondWithTheNote() async throws {
        let session = try session([app, dead])
        begin(session)
        #expect(opened.isEmpty)
        let task = try #require(store.sessionSaveTasks[session.id])
        await expire()
        await task.value
        let draft = try #require(opened.first)
        #expect(folders(draft) == [".", "."])
        #expect(draft.captureNotes == [Self.second: CaptureText.unansweredTab(keepsSaved: false)])
        #expect(store.sessionSaveTasks.isEmpty)
        #expect(!held.disk.touchedTheMainThread)
        let model = ProjectEditorViewModel(store: store.projectStore, folders: .allPresent())
        model.requestNavigation(.newDraft(draft))
        #expect(model.validate().warnings[Self.second] == CaptureText.unansweredTab(keepsSaved: false))
    }

    @Test func aHeldGitStatusFolderHasItsNote() async throws {
        let session = try session([app])
        let content = GitStatusPaneContent(directoryPath: dead)
        session.tree.root = .split(
            id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: session.tree.root,
            right: .leaf(PaneRuntime(kind: .gitStatus, isSessionSelected: false, contentFactory: { _ in content })))
        begin(session)
        let task = try #require(store.sessionSaveTasks[session.id])
        await expire()
        await task.value
        #expect(opened.first?.captureNotes == [.repository(slot: 1): CaptureText.unansweredView(keepsSaved: false)])
    }

    @Test func aLinkedFolderIsStillFoundInside() async throws {
        let real = base.appendingPathComponent("real/src")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: base.appendingPathComponent("real"))
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero), localFolders: .unhurried(), preferences: defaults.defaults,
            projectsFileURL: base.appendingPathComponent("other.json"))
        let session = try session([link.path, real.path], in: store)
        SaveSessionAsProject.begin(session: session, destination: .newProject, store: store, open: { self.opened.append($1) })
        await store.sessionSaveTasks[session.id]?.value
        #expect(folders(opened.first) == [".", "src"])
        #expect(opened.first?.captureNotes.isEmpty == true)
    }

    @Test func aCdDuringTheWaitUsesTheNewFolder() async throws {
        let session = try session([app, dead])
        begin(session)
        let task = try #require(store.sessionSaveTasks[session.id])
        #expect(await held.disk.started.next() == dead)
        session.tree.allPanes[0].tabs[1].applyReportedWorkingDirectory(app + "/docs")
        _ = await held.returned.next()
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.advance(by: .seconds(1))
        await task.value
        #expect(folders(opened.first) == [".", "docs"])
        #expect(opened.first?.captureNotes.isEmpty == true)
    }

    @Test func closingTheSessionDuringTheWaitOpensNothing() async throws {
        let session = try session([app, dead])
        begin(session)
        let task = try #require(store.sessionSaveTasks[session.id])
        store.removeSession(id: session.id)
        await expire()
        await task.value
        #expect(opened.isEmpty)
        #expect(store.sessionSaveTasks.isEmpty)
    }

    /// As when the shells of its last Tabs end: that leaves a Pane without Tabs (#1292).
    @Test func closingTheLastTabsDuringAnUpdatesWaitOpensNothing() async throws {
        let session = try session([app, dead])
        let project = try link(session, folders: [".", "src"], commands: [nil, "make"])
        begin(session, .update(project.id))
        let task = try #require(store.sessionSaveTasks[session.id])
        #expect(await held.disk.started.next() == dead)
        for tab in session.tree.allPanes[0].tabs { store.closeTab(id: tab.id) }
        try #require(store.session(id: session.id) == nil)
        try #require(session.tree.allPanes.flatMap(\.tabs).isEmpty)
        _ = await held.returned.next()
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.advance(by: .seconds(1))
        await task.value
        #expect(opened.isEmpty)
        #expect(store.sessionSaveTasks.isEmpty)
    }

    /// As from a context menu that was open when the Session closed (#1292).
    @Test func aSessionThatHasClosedOpensNothing() throws {
        let session = try session([app, app + "/src"])
        let project = try link(session, folders: [".", "src"], commands: [nil, "make"])
        for tab in session.tree.allPanes[0].tabs { store.closeTab(id: tab.id) }
        try #require(store.session(id: session.id) == nil)
        for destination in [SaveSessionAsProject.Destination.update(project.id), .newProject] {
            let began = SaveSessionAsProject.begin(session: session, destination: destination, store: store, open: { self.opened.append($1) })
            #expect(!began)
        }
        #expect(opened.isEmpty)
        #expect(store.sessionSaveTasks.isEmpty)
    }

    @Test func twoClicksOpenOneEditor() async throws {
        let session = try session([app, dead])
        begin(session)
        let task = try #require(store.sessionSaveTasks[session.id])
        begin(session)
        await expire()
        await task.value
        #expect(opened.count == 1)
    }

    // MARK: - Update Project

    @Test func anUpdateKeepsTheStoredFolderOfAHeldTab() async throws {
        let session = try session([app, dead])
        let project = try link(session, folders: [".", "src"], commands: [nil, "make"])
        // The Tab has moved within its Pane, so its place alone says nothing.
        session.tree.allPanes[0].tabs.swapAt(0, 1)
        begin(session, .update(project.id))
        let task = try #require(store.sessionSaveTasks[session.id])
        await expire()
        await task.value
        let draft = try #require(opened.first)
        #expect(folders(draft) == ["src", "."])
        #expect(draft.layout.panes[0].tabs.map(\.startupCommand) == ["make", nil])
        #expect(draft.captureNotes == [Self.first: CaptureText.unansweredTab(keepsSaved: true)])

        // It keeps it with another root too.
        let model = ProjectEditorViewModel(store: store.projectStore, folders: held.folders)
        model.requestNavigation(.newDraft(draft))
        model.setRootPath("/Users/test")
        await model.linkCheck?.value
        #expect(folders(model.draft) == ["src", "app"])
        #expect(model.draft?.captureNotes == [Self.first: CaptureText.unansweredTab(keepsSaved: true)])
    }

    /// After a save that couldn't match the Tabs, a Tab's remembered place can
    /// be another Tab's, whose folder it must not get.
    @Test func aHeldTabNeverGetsAnotherTabsFolder() async throws {
        let session = try session([dead, app + "/src"])
        let project = try link(session, folders: ["docs", "src"])
        let tab = session.tree.allPanes[0].tabs[0]
        tab.projectBackgroundSeed = ProjectBackgroundSeed(slot: 0, tab: 1, value: nil)
        tab.startupCommandRecord = .unsure
        begin(session, .update(project.id))
        let task = try #require(store.sessionSaveTasks[session.id])
        await expire()
        await task.value
        #expect(folders(opened.first) == [".", "src"])
        #expect(opened.first?.captureNotes == [Self.first: CaptureText.unansweredTab(keepsSaved: false)])
    }

    @Test func aHeldTabWithoutABaseIsTheRootWithTheNote() async throws {
        let session = try session([app, dead])
        let project = try link(session, folders: [".", "src"])
        session.setProjectBase(nil)
        begin(session, .update(project.id))
        let task = try #require(store.sessionSaveTasks[session.id])
        await expire()
        await task.value
        #expect(folders(opened.first) == [".", "."])
        #expect(opened.first?.captureNotes == [Self.second: CaptureText.unansweredTab(keepsSaved: false)])
    }

    // MARK: - Copy from current Session, and another root

    private func editor(_ folders: [String]) throws -> ProjectEditorViewModel {
        _ = try session(folders)
        let model = ProjectEditorViewModel(
            store: store.projectStore, folders: held.folders, suggestName: { _ in nil }, copySession: ProjectEditorWindowController.copySession(in: store))
        model.requestNavigation(.newDraft(ProjectDraft(name: "Mine", rootPath: app, color: .pink)))
        return model
    }

    @Test func copyWaitsForAHeldFolder() async throws {
        let model = try editor([app + "/src", dead])
        #expect(model.copyFromCurrentSession() == .waiting)
        #expect(model.isCopyingSession)
        #expect(model.copyFromCurrentSession() == .waiting)
        let task = try #require(model.copyTask)
        #expect(await held.disk.started.next() == dead)
        held.disk.releaseAll()
        await task.value
        #expect(folders(model.draft) == ["src", "."])
        #expect(model.draft?.captureNotes[Self.second] == CaptureText.resetTab)
        #expect(!model.isCopyingSession)
        #expect(!held.disk.touchedTheMainThread)
    }

    @Test(arguments: [true, false]) func aCopyIsDroppedWhenTheDraftIsAnother(navigates: Bool) async throws {
        let model = try editor([app + "/src", dead])
        #expect(model.copyFromCurrentSession() == .waiting)
        let task = try #require(model.copyTask)
        if navigates {
            model.requestNavigation(.newDraft(ProjectDraft(name: "Other", rootPath: app, color: .blue)))
            model.resolveUnsaved(.discard)
        } else {
            model.setTabDirectory(0, "typed")
        }
        held.disk.releaseAll()
        await task.value
        #expect(folders(model.draft) == [navigates ? "." : "typed"])
        #expect(!model.isCopyingSession)
    }

    /// Two spellings of one folder, as a link gives.
    @Test func aTypedRootIsFollowedOffTheMainThread() async throws {
        let real = base.appendingPathComponent("real/src")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: base.appendingPathComponent("real"))
        let draft = SaveSessionAsProject.draft(for: try session([real.path]), destination: .newProject, store: store)
        let model = ProjectEditorViewModel(store: store.projectStore, folders: .unhurried(), suggestName: { _ in nil })
        model.requestNavigation(.newDraft(draft))
        model.setRootPath(link.path)
        await model.linkCheck?.value
        #expect(folders(model.draft) == ["src"])
        #expect(model.draft?.captureNotes.isEmpty == true)
    }

    // MARK: - project create and edit

    @Test func createFromASessionWarnsAboutAHeldFolder() async throws {
        let session = try session([app, dead])
        let made = Task { await store.createProjectForXPC(ProjectWriteRequest(name: "Demo", rootPath: app, layout: .fromSession(session.id))) }
        await expire()
        guard case .success(let reply) = await made.value else { Issue.record("not saved"); return }
        #expect(reply.warnings.contains("layout.panes[0].tabs[1].cwd: " + CaptureText.unansweredTab(keepsSaved: false)))
        #expect(!held.disk.touchedTheMainThread)
    }

    @Test func editReadsTheProjectAfterTheWait() async throws {
        let session = try session([app, dead])
        let project = try link(session, folders: [".", "src"])
        let edited = Task { await store.editProjectForXPC(ProjectWriteRequest(target: project.id.uuidString, layout: .fromSession(session.id))) }
        #expect(await held.disk.started.next() == dead)
        var renamed = project
        renamed.name = "Renamed meanwhile"
        try store.projectStore.upsert(renamed)
        _ = await held.returned.next()
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.advance(by: .seconds(1))
        guard case .success = await edited.value else { Issue.record("not saved"); return }
        let saved = try #require(store.projectStore.project(id: project.id))
        #expect(saved.name == "Renamed meanwhile")
        #expect(saved.layout.panes[0].tabs.map(\.workingDirectory) == [".", "src"])
    }

    // MARK: - Launch

    /// Batty again, after the saved command of the first Tab, whose folder is
    /// held, and of the second changed while it was closed.
    private func relaunch() throws -> (store: AppStateStore, session: SessionRuntime, project: Project) {
        let session = try session([dead, app + "/src"])
        let project = try link(session, folders: [".", "src"], commands: ["one", "two"])
        let file = try HostLayoutSnapshot.capture(windows: store.windows) { _ in nil }.encoded()
        let snapshot: HostLayoutSnapshot = try #require(HostLayoutSnapshot.decode(file))
        var changed = project
        changed.layout.root = .pane(.terminal(tabs: [
            ProjectTab(title: "t0", startupCommand: "new one"), ProjectTab(title: "t1", workingDirectory: "src", startupCommand: "new two"),
        ]))
        try store.projectStore.upsert(changed)
        let relaunched = Self.makeStore(held, defaults, base, snapshot: snapshot)
        let restored = try #require(relaunched.windows.flatMap(\.sessions).first { $0.projectID == project.id })
        return (relaunched, restored, changed)
    }

    private func commands(_ session: SessionRuntime) -> [String?] { session.tree.allPanes.flatMap(\.tabs).map(\.projectStartupCommand) }
    private func records(_ session: SessionRuntime) -> [StartupCommandRecord] { session.tree.allPanes.flatMap(\.tabs).map(\.startupCommandRecord) }

    @Test func aHeldFolderDoesNotDelayTheLaunchOrMakeATabUnsure() async throws {
        let (store, session, _) = try relaunch()
        #expect(!held.disk.touchedTheMainThread)
        #expect(commands(session) == ["one", "new two"], "the Tab that can be settled is, at once")
        #expect(records(session) == [.sure, .sure])
        let settling = try #require(store.startupCommandSettling)
        await expire()
        await settling.value
        #expect(commands(session) == ["one", "new two"])
        #expect(records(session) == [.sure, .sure])
        #expect(store.startupCommandSettling == nil)
    }

    @Test func aTabIsSettledWhenItsFolderAnswers() async throws {
        let (store, session, _) = try relaunch()
        let settling = try #require(store.startupCommandSettling)
        #expect(await held.disk.started.next() == dead)
        held.disk.releaseAll()
        await settling.value
        #expect(commands(session) == ["new one", "new two"])
        #expect(!held.disk.touchedTheMainThread)
    }

    @Test func updateWaitsForTheSettlePass() async throws {
        let (store, session, project) = try relaunch()
        SaveSessionAsProject.begin(session: session, destination: .update(project.id), store: store, open: { self.opened.append($1) })
        #expect(opened.isEmpty)
        let task = try #require(store.sessionSaveTasks[session.id])
        #expect(await held.disk.started.next() == dead)
        held.disk.releaseAll()
        await task.value
        #expect(opened.first?.layout.panes[0].tabs.map(\.startupCommand) == ["new one", "new two"])
    }
}
