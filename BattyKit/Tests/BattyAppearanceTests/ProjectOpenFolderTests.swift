// ProjectOpenFolderTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Opening a Project never waits for a disk on the main thread, and only for
/// the folders it can't do without (#1109).
@MainActor
final class ProjectOpenFolderTests {
    private typealias OpenResult = Result<AppStateStore.ProjectOpenResult, Error>

    private let testDefaults = TestDefaults()
    private let held = HeldFolders()
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-open-folders-\(UUID().uuidString)")
    private let store: AppStateStore
    private var results: [OpenResult] = []
    private let root = "/Users/test/app"

    init() {
        store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero, homeDirectory: "/Users/test"),
            localFolders: held.folders,
            preferences: testDefaults.defaults,
            projectsFileURL: base.appendingPathComponent("projects.json"))
        held.disk.addFolder(root, ["src"])
        held.disk.addFolder(root + "/src")
    }

    @MainActor deinit {
        held.disk.releaseAll()
        testDefaults.tearDown()
        try? FileManager.default.removeItem(at: base)
    }

    private func seed(root: String? = nil, command: String? = nil) throws -> Project {
        var layout = ProjectLayout.preset(.singlePane)
        layout.root = layout.root.withPanes([.terminal(tabs: [ProjectTab(workingDirectory: ".", startupCommand: command), ProjectTab(workingDirectory: "src")])])
        let project = Project(name: "App", rootPath: root ?? self.root, layout: layout, runStartupCommandsOnOpen: command != nil)
        try store.projectStore.upsert(project)
        return project
    }

    private func open(_ project: Project) {
        store.requestOpenProject(id: project.id, completion: { [weak self] in self?.results.append($0) })
    }

    private var openSessions: [SessionRuntime] {
        store.windows.flatMap(\.sessions).filter { $0.projectID != nil }
    }

    private func folders(of session: SessionRuntime) -> [String?] {
        session.tree.allPanes.flatMap(\.tabs).map(\.workingDirectory)
    }

    @Test func openingReadsNoFolderOnTheMainThread() async throws {
        open(try seed())
        #expect(results.isEmpty)
        await awaitTaskBounded(store.projectOpenTask)
        let session = try #require(results.first).get().session
        #expect(folders(of: session) == [root, root + "/src"])
        #expect(!held.disk.calls.isEmpty)
        #expect(!held.disk.touchedTheMainThread)
    }

    @Test func aHeldRootFailsAfterThreeSecondsAndNamesTheFolder() async throws {
        held.disk.hold(root)
        open(try seed())
        #expect(await held.disk.started.next() != nil)
        #expect(await held.disk.started.next() != nil)
        // The root and the Tab's folder: a caller and a running read each.
        #expect(await held.clock.waitForSleepers(4))
        await held.clock.advance(by: .milliseconds(2999))
        #expect(results.isEmpty)
        await held.clock.advance(by: .milliseconds(1))
        await awaitTaskBounded(store.projectOpenTask)
        #expect(throws: ProjectOpenError.folderNotAnswering(root)) { _ = try #require(results.first).get() }
        #expect(results.count == 1)
    }

    @Test func nothingIsCreatedWhenAFolderDoesNotAnswer() async throws {
        let before = store.windows.flatMap(\.sessions).map(\.id)
        held.disk.fail(root, with: ETIMEDOUT)
        let project = try seed()
        open(project)
        await awaitTaskBounded(store.projectOpenTask)
        #expect(throws: ProjectOpenError.folderNotAnswering(root)) { _ = try #require(results.first).get() }
        #expect(store.windows.flatMap(\.sessions).map(\.id) == before)
        #expect(store.projectStore.project(id: project.id)?.lastOpenedAt == nil)
    }

    @Test func aKnownDeadShareFailsAtOnce() async throws {
        held.disk.hold("/Volumes/Dead")
        let project = try seed(root: "/Volumes/Dead/app")
        open(project)
        #expect(await held.disk.started.next() != nil)
        // Two callers, and one read: the other folder is on the same share.
        #expect(await held.clock.waitForSleepers(3))
        await held.clock.advance(by: .seconds(3))
        await awaitTaskBounded(store.projectOpenTask)
        #expect(results.count == 1)
        open(project)
        await awaitTaskBounded(store.projectOpenTask)
        #expect(throws: ProjectOpenError.folderNotAnswering("/Volumes/Dead/app")) { _ = try #require(results.last).get() }
        #expect(results.count == 2)
        #expect(held.threads.value == 1)
        #expect(held.clock.pendingCount == 0)
    }

    @Test func aHeldTabFolderStopsTheOpen() async throws {
        held.disk.hold(root + "/src")
        open(try seed())
        #expect(await held.disk.started.next() == root + "/src")
        #expect(await held.returned.next() == root)
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.advance(by: .seconds(3))
        await awaitTaskBounded(store.projectOpenTask)
        #expect(throws: ProjectOpenError.folderNotAnswering(root + "/src")) { _ = try #require(results.first).get() }
        #expect(openSessions.isEmpty)
    }

    @Test func aMissingTabFolderStillOpensInTheRoot() async throws {
        held.disk.remove(root + "/src")
        open(try seed())
        await awaitTaskBounded(store.projectOpenTask)
        let session = try #require(results.first).get().session
        #expect(folders(of: session) == [root, root])
    }

    @Test func aMissingRootSaysSo() async throws {
        open(try seed(root: "/Users/test/gone"))
        await awaitTaskBounded(store.projectOpenTask)
        #expect(throws: ProjectOpenError.rootMissing("/Users/test/gone")) { _ = try #require(results.first).get() }
    }

    /// The alert's place is taken by a loop like its own, in the modal mode.
    @Test func theErrorAlertLeavesTheMainQueueRunning() async throws {
        let project = try seed(root: "/Users/test/gone")
        let outcome = await ModalLoopProbe.outcome { report in
            ProjectOpenPresenter.open(id: project.id, mode: .focusExistingOrOpen, in: store, showError: { error in
                ProjectOpenPresenter.showErrorAlert(error, runModal: { _ in
                    report(ModalLoopProbe.mainQueueRuns())
                    return .alertFirstButtonReturn
                })
            })
        }
        #expect(outcome == .ran, "the main queue is held while the alert is up")
    }

    @Test func noRealAlertOrPanelInATestProcess() async throws {
        let gone = try seed(root: "/Users/test/gone")
        await withKnownIssue("the default alert") {
            ProjectOpenPresenter.open(id: gone.id, mode: .focusExistingOrOpen, in: store)
            await awaitTaskBounded(store.projectOpenTask)
        }
        withKnownIssue("Open Quickly's default alert") {
            OpenQuicklyAction.openProject(UUID(), .focusExistingOrOpen).perform(in: store)
        }
        var chosen: [URL?] = []
        withKnownIssue("the default folder panel") {
            ProjectOpenPresenter.folderPanel("App") { chosen.append($0) }
        }
        #expect(chosen == [nil])
    }

    @Test func theTrustSheetAppearsBeforeTheFoldersAnswer() throws {
        held.disk.hold(root)
        let project = try seed(command: "make")
        let request = store.requestOpenProject(id: project.id, completion: { [weak self] in self?.results.append($0) })
        #expect(request != nil)
        #expect(store.windows.flatMap(\.pendingStartupTrusts).map(\.openID) == [request].compactMap { $0 })
        #expect(held.disk.calls.isEmpty)
    }

    @Test func focusingAnOpenSessionAsksForNothing() throws {
        let project = try seed()
        let session = try store.openProject(id: project.id, folders: [root: .folder, root + "/src": .folder]).session
        open(project)
        let focused = try #require(results.first).get()
        #expect(focused.session.id == session.id && !focused.wasCreated)
        #expect(store.projectOpenTask == nil)
        #expect(held.disk.calls.isEmpty)
    }

    @Test func twoQuickOpensMakeOneSession() async throws {
        let project = try seed()
        open(project)
        let first = store.projectOpenTask
        open(project)
        await awaitTaskBounded(first)
        await awaitTaskBounded(store.projectOpenTask)
        #expect(try results.map { try $0.get().wasCreated }.filter { $0 }.count == 1)
        #expect(results.count == 2)
        #expect(openSessions.count == 1)
    }

    @Test func aProjectChangedWhileWaitingIsAskedForAgain() async throws {
        held.disk.addFolder("/Users/test/moved", ["src"])
        held.disk.addFolder("/Users/test/moved/src")
        held.disk.hold(root)
        var project = try seed()
        open(project)
        #expect(await held.disk.started.next() != nil)
        project.rootPath = "/Users/test/moved"
        try store.projectStore.upsert(project)
        held.disk.releaseAll()
        await awaitTaskBounded(store.projectOpenTask)
        let session = try #require(results.first).get().session
        #expect(folders(of: session) == ["/Users/test/moved", "/Users/test/moved/src"])
    }

    @Test func aProjectDeletedWhileWaitingFailsAsUnknown() async throws {
        held.disk.hold(root)
        let project = try seed()
        open(project)
        #expect(await held.disk.started.next() != nil)
        try store.projectStore.delete(id: project.id)
        held.disk.releaseAll()
        await awaitTaskBounded(store.projectOpenTask)
        #expect(throws: ProjectOpenError.unknownProject(project.id)) { _ = try #require(results.first).get() }
    }

    // MARK: - On a server

    @Test func aProjectOnAServerOpensWithoutItsLocalFolder() async throws {
        let f = try RemoteProjectFixture(localFolders: held.folders)
        defer { f.tearDown() }
        held.disk.hold(f.localRoot.path)
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { [weak self] in self?.results.append($0) })
        // Its folder and the Git Status folder in it, 250 ms each.
        #expect(await held.disk.started.next() != nil)
        #expect(await held.disk.started.next() != nil)
        #expect(await held.clock.waitForSleepers(4))
        #expect(await held.clock.advance(by: .milliseconds(250)) == 2)
        await awaitTaskBounded(f.store.projectOpenTask)
        let session = try #require(results.first).get().session
        #expect(session.remoteHome?.server.pin == "aa11")
        #expect(session.remoteHome?.localRoot == nil)
        #expect(session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs).allSatisfy { $0.isRemote })
        #expect(!held.disk.touchedTheMainThread)
    }

    @Test func aLocalFolderThatAnswersLaterReachesTheOpenSession() async throws {
        let f = try RemoteProjectFixture(localFolders: held.folders)
        defer { f.tearDown() }
        let local = f.localRoot.path
        held.disk.addFolder(local)
        held.disk.hold(local)
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { [weak self] in self?.results.append($0) })
        #expect(await held.disk.started.next() != nil)
        #expect(await held.disk.started.next() != nil)
        #expect(await held.clock.waitForSleepers(4))
        await held.clock.advance(by: .milliseconds(250))
        await awaitTaskBounded(f.store.projectOpenTask)
        let session = try #require(results.first).get().session
        #expect(session.remoteHome != nil && session.remoteHome?.localRoot == nil)
        held.disk.releaseAll()
        #expect(await held.returned.next(where: { !$0.hasSuffix("/repo") }) == local)
        #expect(session.remoteHome?.localRoot == local)
    }

    /// The Projects window asks about one folder for each letter typed.
    @Test func manyOtherFoldersDontTakeAFolderFromAnOpenSession() throws {
        let f = try RemoteProjectFixture(localRootExists: true, localFolders: held.folders)
        defer { f.tearDown() }
        let other = Project(
            name: "Other", rootPath: f.localRoot.path + "/repo", layout: .preset(.singlePane))
        try f.store.projectStore.upsert(other)
        let first = try f.store.openProject(id: f.project.id, onServer: f.remote).session
        let second = try f.store.openProject(id: other.id, onServer: f.remote).session
        f.store.refreshRemoteHomes()
        #expect(first.remoteHome?.localRoot == f.localRoot.path)
        for index in 0...LocalFolders.keptLimit { held.folders.keep(.missing, for: "/typed/\(index)") }
        #expect(held.folders.keptPresence(of: "/typed/0") == nil, "the oldest are forgotten")
        // A changed answer decides every home again.
        held.folders.keep(.missing, for: other.rootPath)
        #expect(second.remoteHome != nil && second.remoteHome?.localRoot == nil)
        #expect(first.remoteHome?.localRoot == f.localRoot.path)
    }

    /// A folder typed in the editor isn't remembered, so saving it asks.
    @Test func aSavedChangeOfFolderReachesTheOpenSession() async throws {
        let f = try RemoteProjectFixture(localRootExists: true, localFolders: held.folders)
        defer { f.tearDown() }
        let other = Project(
            name: "Other", rootPath: f.localRoot.path + "/repo", layout: .preset(.singlePane))
        try f.store.projectStore.upsert(other)
        let first = try f.store.openProject(id: f.project.id, onServer: f.remote).session
        _ = try f.store.openProject(id: other.id, onServer: f.remote)
        #expect(first.remoteHome?.localRoot == f.localRoot.path)
        let moved = "/Users/test/moved"
        held.disk.addFolder(moved)
        #expect(await held.folders.presence(of: moved, keeping: false) == .folder)
        #expect(held.folders.keptPresence(of: moved) == nil)

        let previous = try #require(f.store.projectStore.project(id: f.project.id))
        var edited = previous
        edited.rootPath = moved
        try f.store.projectStore.upsert(edited)
        f.store.applyProjectSave(previous: previous, saved: edited)
        await f.store.remoteHomeFolderCheck?.value
        held.folders.keep(.missing, for: other.rootPath)
        #expect(first.remoteHome?.localRoot == moved)
    }

    /// Nothing about the folder changes, so no answer would bring it.
    @Test func aSavedChangeToAKnownFolderAppliesAtOnce() throws {
        let f = try RemoteProjectFixture(localRootExists: true, localFolders: held.folders)
        defer { f.tearDown() }
        let session = try f.store.openProject(id: f.project.id, onServer: f.remote).session
        let moved = "/Users/test/moved"
        held.folders.keep(.folder, for: moved)
        #expect(session.remoteHome?.localRoot == f.localRoot.path)
        let previous = try #require(f.store.projectStore.project(id: f.project.id))
        var edited = previous
        edited.rootPath = moved
        try f.store.projectStore.upsert(edited)
        f.store.applyProjectSave(previous: previous, saved: edited)
        #expect(session.remoteHome?.localRoot == moved)
        #expect(session.remoteHome?.folder == RemoteProjectFixture.remoteRoot)
    }

    /// The Project's file can also change without a save here.
    @Test func decidingHomesAsksForAFolderNobodyKnows() async throws {
        let f = try RemoteProjectFixture(localRootExists: true, localFolders: held.folders)
        defer { f.tearDown() }
        let other = Project(
            name: "Other", rootPath: f.localRoot.path + "/repo", layout: .preset(.singlePane))
        try f.store.projectStore.upsert(other)
        let first = try f.store.openProject(id: f.project.id, onServer: f.remote).session
        _ = try f.store.openProject(id: other.id, onServer: f.remote)
        held.disk.addFolder("/Users/test/moved")
        var edited = try #require(f.store.projectStore.project(id: f.project.id))
        edited.rootPath = "/Users/test/moved"
        try f.store.projectStore.upsert(edited)
        held.folders.keep(.missing, for: other.rootPath)
        await f.store.remoteHomeFolderCheck?.value
        #expect(first.remoteHome?.localRoot == "/Users/test/moved")
    }

    @Test func foldersAndServersAreAwaitedTogether() async throws {
        let f = try RemoteProjectFixture(localRootExists: true, remoteRootIsTheLocalRoot: true, servers: nil, localFolders: held.folders)
        defer { f.tearDown() }
        let serverClock = TestClock()
        f.store.remoteListWaitClock = serverClock
        held.disk.makeEveryFolderExist()
        held.disk.hold(f.localRoot.path)
        f.store.requestOpenProject(id: f.project.id, onServer: f.remote, completion: { [weak self] in self?.results.append($0) })
        #expect(await held.disk.started.next() != nil)
        #expect(await serverClock.waitForSleepers(1), "the servers are asked for while the folders are")
        f.directory.replace(with: [RemoteProjectFixture.gordon])
        held.disk.releaseAll()
        await awaitTaskBounded(f.store.projectOpenTask)
        let session = try #require(results.first).get().session
        #expect(session.remoteHome?.server.name == "gordon")
        #expect(serverClock.pendingCount == 0)
    }
}
