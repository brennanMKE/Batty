// RemoteProjectOnServerTests.swift

@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Open on Server (#0930): a Project opens on a paired server this one time,
/// and its saved definition never changes.
extension RemoteProjectOpenTests {
    static let rimu = GatewayPairedServer(pin: "bb22", name: "Rimu's Mac Studio", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "rimu")
    static let gordonRef = RemoteServerRef(pin: "aa11", name: "gordon")
    static let rimuRef = RemoteServerRef(pin: "bb22", name: "rimu")

    /// Saves the fixture's Project as one that opens on this Mac, with a
    /// remote on another server, so a one-off open differs from it.
    @discardableResult
    private func savedOnThisMac(_ f: RemoteProjectFixture, remote: ProjectRemote? = ProjectRemote(serverKeyHash: "cc33", serverName: "elsewhere", rootPath: "~/elsewhere")) throws -> Project {
        var project = f.project
        project.remote = remote
        project.opensOn = .thisMac
        try f.store.projectStore.upsert(project)
        return try #require(f.store.projectStore.project(id: project.id))
    }

    private func oneOff(_ f: RemoteProjectFixture, on server: RemoteServerRef) throws -> ProjectRemote {
        let project = try #require(f.store.projectStore.project(id: f.project.id))
        return ProjectServerChoice.remote(for: project, on: server)
    }

    @Test func openOnServerBuildsRemoteSlotsOnTheChosenServer() async throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f)
        #expect(f.store.openProjectOnServer(id: saved.id) == .opening(Self.gordonRef))
        await awaitTaskBounded(f.store.projectOpenTask)
        let session = try #require(f.store.windows.flatMap(\.sessions).first { $0.projectID == saved.id })
        #expect(session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs).allSatisfy { $0.isRemote })
        #expect(f.requests.allSatisfy { $0.0.pin == "aa11" })
        #expect(f.slotRequests.map(\.workingDirectory) == [saved.rootPath, saved.rootPath + "/src", saved.rootPath + "/docs"])
    }

    @Test func openOnServerLeavesTheSavedProjectUnchanged() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f)
        _ = try f.store.openProject(id: saved.id, onServer: oneOff(f, on: Self.gordonRef))
        var after = try #require(f.store.projectStore.project(id: saved.id))
        #expect(after.lastOpenedAt != nil)
        after.lastOpenedAt = saved.lastOpenedAt
        #expect(after == saved, "remote, Open on and modifiedAt stay as saved")
        #expect(after.opensOn == .thisMac)
        #expect(after.remote?.serverKeyHash == "cc33")
    }

    @Test func openOnServerSetsTheSessionsRemoteOverrideAndHome() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f)
        let remote = try oneOff(f, on: Self.gordonRef)
        let session = try f.store.openProject(id: saved.id, onServer: remote).session
        #expect(session.remoteOverride == remote)
        #expect(session.remoteHome == SessionRemoteHome(server: Self.gordonRef, folder: saved.rootPath, localRoot: nil))
    }

    @Test func openOnServerFocusesOnlyASessionOnThatServer() throws {
        let f = try RemoteProjectFixture(servers: [RemoteProjectFixture.gordon, Self.rimu])
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f)
        let first = try f.store.openProject(id: saved.id, onServer: oneOff(f, on: Self.gordonRef))
        let again = try f.store.openProject(id: saved.id, onServer: oneOff(f, on: Self.gordonRef))
        #expect(!again.wasCreated)
        #expect(again.session.id == first.session.id)
        let other = try f.store.openProject(id: saved.id, onServer: oneOff(f, on: Self.rimuRef))
        #expect(other.wasCreated)
        #expect(other.session.remoteHome?.server.pin == "bb22")
    }

    @Test func openOnServerOpensANewSessionBesideALocalOne() throws {
        let f = try RemoteProjectFixture(localRootExists: true)
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f)
        let local = try f.store.openProject(id: saved.id)
        #expect(local.session.remoteHome == nil)
        let remote = try f.store.openProject(id: saved.id, onServer: oneOff(f, on: Self.gordonRef))
        #expect(remote.wasCreated)
        #expect(remote.session.id != local.session.id)
        let plain = try f.store.openProject(id: saved.id)
        #expect(!plain.wasCreated, "a plain open still focuses a Session of the Project")
    }

    @Test func openOnServerWithTheSavedServerIsAPlainOpen() async throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        #expect(f.store.openProjectOnServer(id: f.project.id, server: Self.gordonRef) == .opening(Self.gordonRef))
        await awaitTaskBounded(f.store.projectOpenTask)
        let session = try #require(f.store.windows.flatMap(\.sessions).first { $0.projectID == f.project.id })
        #expect(session.remoteOverride == nil)
        #expect(session.remoteHome?.folder == RemoteProjectFixture.remoteRoot)
    }

    @Test func openOnServerOnTheSavedServerDoesNotFocusAOneOffOnAnother() throws {
        let f = try RemoteProjectFixture(servers: [RemoteProjectFixture.gordon, Self.rimu])
        defer { f.tearDown() }
        let away = try f.store.openProject(id: f.project.id, onServer: oneOff(f, on: Self.rimuRef))
        #expect(away.session.remoteHome?.server.pin == "bb22")
        let saved = try f.store.openProject(id: f.project.id, onServer: oneOff(f, on: Self.gordonRef))
        #expect(saved.wasCreated)
        #expect(saved.session.id != away.session.id)
        #expect(saved.session.remoteHome?.server.pin == "aa11")
        #expect(saved.session.remoteOverride == nil, "the saved server is a plain open")
    }

    @Test func requestOpenOnTheSavedServerDoesNotFocusAOneOffOnAnother() async throws {
        let f = try RemoteProjectFixture(servers: [RemoteProjectFixture.gordon, Self.rimu])
        defer { f.tearDown() }
        let away = try f.store.openProject(id: f.project.id, onServer: oneOff(f, on: Self.rimuRef))
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        f.store.requestOpenProject(id: f.project.id, onServer: try oneOff(f, on: Self.gordonRef), completion: { result = $0 })
        await awaitTaskBounded(f.store.projectOpenTask)
        let opened = try #require(try result?.get())
        #expect(opened.wasCreated)
        #expect(opened.session.id != away.session.id)
        #expect(opened.session.remoteHome?.server.pin == "aa11")
    }

    @Test func requestOpenOnTheSavedServerAsksTrustInsteadOfSkippingToAOneOff() async throws {
        let f = try RemoteProjectFixture(startupCommand: "make", servers: [RemoteProjectFixture.gordon, Self.rimu])
        defer { f.tearDown() }
        let away = try f.store.openProject(id: f.project.id, onServer: oneOff(f, on: Self.rimuRef))
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        let requestID = f.store.requestOpenProject(
            id: f.project.id, onServer: try oneOff(f, on: Self.gordonRef), completion: { result = $0 })
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(result == nil, "the rimu Session is not focused in its place")
        let request = try #require(f.store.windows.flatMap(\.pendingStartupTrusts).first)
        #expect(request.openID == requestID)
        #expect(request.canRemember, "the saved server keeps its stored approval")
        f.store.resolveStartupTrust(requestID: request.id, choice: .run(rememberApproval: false))
        await awaitTaskBounded(f.store.projectOpenTask)
        let opened = try #require(try result?.get())
        #expect(opened.wasCreated)
        #expect(opened.session.id != away.session.id)
        #expect(opened.session.remoteHome?.server.pin == "aa11")
        #expect(opened.session.startupCommandsHashRun == f.project.startupCommandsHash)
    }

    @Test func openOnServerOnTheSavedServerFocusesASessionThere() async throws {
        let f = try RemoteProjectFixture(servers: [RemoteProjectFixture.gordon, Self.rimu])
        defer { f.tearDown() }
        let plain = try f.store.openProject(id: f.project.id)
        #expect(plain.session.remoteHome?.server.pin == "aa11")
        _ = try f.store.openProject(id: f.project.id, onServer: oneOff(f, on: Self.rimuRef))
        let again = try f.store.openProject(id: f.project.id, onServer: oneOff(f, on: Self.gordonRef))
        #expect(!again.wasCreated)
        #expect(again.session.id == plain.session.id)
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        f.store.requestOpenProject(id: f.project.id, onServer: try oneOff(f, on: Self.gordonRef), completion: { result = $0 })
        await awaitTaskBounded(f.store.projectOpenTask)
        let requested = try #require(try result?.get())
        #expect(!requested.wasCreated)
        #expect(requested.session.id == plain.session.id)
    }

    @Test func openOnServerWithTheGateClosedOpensNothing() async throws {
        let f = try RemoteProjectFixture(optIn: false, localRootExists: true, plainSession: true)
        defer { f.tearDown() }
        let window = f.store.windows[0]
        #expect(f.store.openProjectOnServer(id: f.project.id, in: window) == .gateClosed)
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(f.store.openProjectOnServer(id: f.project.id, server: Self.gordonRef) == .gateClosed)
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(!f.store.windows.flatMap(\.sessions).contains { $0.projectID == f.project.id })
        #expect(window.remoteSheet == nil)
        #expect(f.requests.isEmpty)
    }

    @Test func openOnServerWithSeveralServersPresentsTheSelector() async throws {
        let f = try RemoteProjectFixture(plainSession: true, servers: [RemoteProjectFixture.gordon, Self.rimu])
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f, remote: nil)
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: f.defaults)
        let window = f.store.windows[0]
        #expect(f.store.openProjectOnServer(id: saved.id, in: window) == .choosing)
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(window.remoteSheet == .openProjectOnServer(projectID: saved.id, servers: [Self.rimuRef, Self.gordonRef], preselectedPin: "bb22"))
        #expect(!f.store.windows.flatMap(\.sessions).contains { $0.projectID == saved.id })
    }

    @Test func restoredOneOffSessionKeepsItsServer() throws {
        let f = try RemoteProjectFixture(plainSession: true)
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f)
        let window = f.store.windows[0]
        let session = try #require(window.sessions.first)
        session.linkProject(id: saved.id, symbol: nil, symbolName: nil)
        session.remoteOverride = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "~/one-off")
        f.store.restoreRemoteHomes(in: [window])
        #expect(session.remoteHome == SessionRemoteHome(server: Self.gordonRef, folder: "~/one-off", localRoot: nil))
    }

    @Test func refreshRemoteHomesKeepsTheOneOffServer() throws {
        let f = try RemoteProjectFixture(servers: [RemoteProjectFixture.gordon, Self.rimu])
        defer { f.tearDown() }
        let session = try f.store.openProject(id: f.project.id, onServer: oneOff(f, on: Self.rimuRef)).session
        #expect(session.remoteHome?.server.pin == "bb22")
        f.store.refreshRemoteHomes()
        #expect(session.remoteHome?.server.pin == "bb22", "the saved Project's own server is aa11")
    }

    @Test func cmdTInAOneOffSessionCreatesOnItsServer() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f)
        let session = try f.store.openProject(id: saved.id, onServer: oneOff(f, on: Self.gordonRef)).session
        let tab = try #require(f.store.newTabFollowingHome(in: try f.window(of: session)))
        #expect(tab.isRemote)
        #expect(f.requests.last?.0.pin == "aa11")
        #expect(f.lastCreate?.folder == saved.rootPath)
    }

    @Test func startMyOwnInAOneOffSessionUsesItsFolder() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f)
        let session = try f.store.openProject(id: saved.id, onServer: oneOff(f, on: Self.gordonRef)).session
        let tab = try #require(session.tree.allPanes.first?.tabs.dropFirst().first)
        let projectID = saved.id.uuidString.lowercased()
        tab.remote?.apply(RemoteTerminalSnapshot(
            terminalID: "theirs", connection: .live(.observer), slotResolution: .observing,
            observedSlot: ObservedSlot(origin: .device(name: "MacBook Pro"), projectID: projectID, slot: "0.1")))
        let target = try #require(f.store.startMyOwnTarget(tabID: tab.id))
        #expect(target.request.workingDirectory == saved.rootPath + "/src")
        #expect(target.project.remote?.serverKeyHash == "aa11")
    }

    /// The `SaveSessionAsProjectTests` case, here for this fixture's remote Tabs.
    @Test func updateFromAOneOffSessionKeepsTheSavedRemote() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f)
        let root = "~/one-off/Batty"
        let session = try f.store.openProject(id: saved.id, onServer: ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: root)).session
        let tabs = session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs)
        for (index, (tab, folder)) in zip(tabs, [root, root + "/src", root + "/docs"]).enumerated() {
            tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t\(index)", connection: .connecting, metadata: TerminalMetadata(workingDirectory: folder)))
        }
        let draft = SaveSessionAsProject.draft(for: session, destination: .update(saved.id), store: f.store)
        #expect(draft.remote == saved.remote)
        #expect(draft.opensOn == .thisMac)
        let folders = draft.layout.panes.filter { $0.kind == .terminal }.flatMap(\.tabs).map(\.workingDirectory)
        #expect(folders == [".", "src", "docs"], "the one-off Tabs relativize against the one-off root: \(folders)")
    }

    @Test func unlinkingClearsTheRemoteOverride() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f)
        let session = try f.store.openProject(id: saved.id, onServer: oneOff(f, on: Self.gordonRef)).session
        #expect(session.remoteOverride != nil)
        session.unlinkProject()
        #expect(session.remoteOverride == nil)
    }

    // MARK: - After the Project moves to the one-off's server

    /// A one-off on gordon in `/srv/app`, and the Project as it then opens
    /// there in `/srv`, its second Tab in `app/src`. Not stored yet.
    private func movedToTheOneOffsServer(_ f: RemoteProjectFixture) throws -> (session: SessionRuntime, before: Project, after: Project) {
        let before = try savedOnThisMac(f, remote: ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "/srv/app"))
        let session = try f.store.openProject(id: before.id, onServer: oneOff(f, on: Self.gordonRef)).session
        #expect(session.remoteOverride?.rootPath == "/srv/app")
        var after = try #require(f.store.projectStore.project(id: before.id))
        after.remote?.rootPath = "/srv"
        after.opensOn = .remote
        var panes = after.layout.panes
        panes[0].tabs[1].workingDirectory = "app/src"
        after.layout.root = after.layout.root.withPanes(panes)
        return (session, before, after)
    }

    @Test func startMyOwnAfterTheOneOffIsForgottenUsesTheProjectsFolder() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let (session, before, after) = try movedToTheOneOffsServer(f)
        try f.store.projectStore.upsert(after)
        f.store.applyProjectSave(previous: before, saved: after)
        let tab = try #require(session.tree.allPanes.first?.tabs.dropFirst().first)
        tab.remote?.apply(RemoteTerminalSnapshot(
            terminalID: "theirs", connection: .live(.observer), slotResolution: .observing,
            observedSlot: ObservedSlot(origin: .device(name: "MacBook Pro"), projectID: before.id.uuidString.lowercased(), slot: "0.1")))
        #expect(try #require(f.store.startMyOwnTarget(tabID: tab.id)).request.workingDirectory == "/srv/app/src")
    }

    @Test func newTabFromALocalTabFollowsTheProjectsFolder() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let (session, before, after) = try movedToTheOneOffsServer(f)
        try f.store.projectStore.upsert(after)
        f.store.applyProjectSave(previous: before, saved: after)
        let pane = session.tree.root.firstLeafPane
        let local = TabRuntime(workingDirectory: f.base.path, hostBridgeFactory: .disabled)
        pane.tabs.append(local)
        pane.activeTabID = local.id
        let tab = try #require(f.store.newTabFollowingHome(in: try f.window(of: session), paneID: pane.id))
        #expect(tab.isRemote)
        #expect(f.requests.last?.0.pin == "aa11")
        #expect(f.lastCreate?.folder == "/srv")
    }

    @Test func aSyncedChangeForgetsARedundantOneOff() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let (session, before, after) = try movedToTheOneOffsServer(f)
        try f.store.projectStore.upsert(after)
        f.store.applyRemoteProjectChanges([ProjectRemoteChange(previous: before, merged: after)], isDark: true)
        #expect(session.remoteOverride == nil)
        #expect(session.remoteHome == SessionRemoteHome(server: Self.gordonRef, folder: "/srv", localRoot: nil))
    }

    // MARK: - batty project open --server (the app side)

    private func openForXPC(_ f: RemoteProjectFixture, server typed: String?) async -> (AppStateStore.ProjectOpenXPCOutcome?, String?) {
        var server: RemoteServerRef?
        if let typed {
            switch await f.store.projectOpenServerForXPC(typed) {
            case .failure(let refusal): return (nil, refusal.message)
            case .success(let found): server = found
            }
        }
        var outcome: AppStateStore.ProjectOpenXPCOutcome?
        f.store.openProjectForXPC(name: f.project.name, openNew: false, server: server) { outcome = $0 }
        await awaitTaskBounded(f.store.projectOpenTask)
        return (outcome, nil)
    }

    @Test func projectOpenWithServerOpensOnIt() async throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f)
        let (outcome, refusal) = await openForXPC(f, server: "gordon")
        #expect(refusal == nil)
        guard case .opened(let reply)? = outcome else {
            Issue.record("expected opened, got \(String(describing: outcome))")
            return
        }
        #expect(reply.server == "gordon" && reply.created)
        let session = try #require(f.store.windows.flatMap(\.sessions).first { $0.id == reply.sessionID })
        #expect(session.remoteHome?.server.pin == "aa11")
        #expect(f.store.projectStore.project(id: saved.id)?.opensOn == .thisMac)
    }

    @Test func projectOpenWithUnknownServerFails() async throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let (outcome, refusal) = await openForXPC(f, server: "nobody")
        #expect(outcome == nil)
        #expect(refusal?.hasPrefix("remote: no paired server named \"nobody\"") == true)
        #expect(!f.store.windows.flatMap(\.sessions).contains { $0.projectID == f.project.id })
    }

    @Test func projectOpenWithDeniedServerFails() async throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        f.directory.noteCreateRefused(pin: "aa11")
        let (_, refusal) = await openForXPC(f, server: "gordon")
        #expect(refusal == "remote: gordon doesn't let this Mac create terminals")
    }

    @Test func projectOpenWithServerAndGateOffFails() async throws {
        let f = try RemoteProjectFixture(optIn: false)
        defer { f.tearDown() }
        let (outcome, refusal) = await openForXPC(f, server: "gordon")
        #expect(outcome == nil)
        #expect(refusal?.hasPrefix("remote: ") == true)
        #expect(f.requests.isEmpty)
    }

    @Test func projectOpenWithoutServerRepliesNoServer() async throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let (outcome, _) = await openForXPC(f, server: nil)
        guard case .opened(let reply)? = outcome else {
            Issue.record("expected opened, got \(String(describing: outcome))")
            return
        }
        #expect(reply.server == nil)
        #expect(reply.onThisMac == nil)
    }

    // MARK: - A Project with a Tab and a Pane image (#0932)

    /// The `savedOnThisMac` Project with an image on the "build" Tab and on
    /// the "docs" Pane. Each is a real copy whose stored path is nil, so an
    /// open resolves it and re-reads the stored Project.
    private struct Imaged {
        let saved: Project
        let tabPath: String
        let panePath: String
    }

    private func savedWithImages(_ f: RemoteProjectFixture) async throws -> Imaged {
        func copy(width: Int) async throws -> (path: String, image: ProjectTabImage) {
            let source = f.base.appendingPathComponent("source-\(UUID().uuidString).png")
            try BackgroundTestImage.encoded(width: width).write(to: source)
            let importer = TerminalBackgroundImageImporter(directory: f.store.projectBackgrounds.directory, cleanup: .unreferenced)
            let path = try await importer.importImage(from: source)
            let digest = try #require(TerminalBackgroundImageImporter.digest(ofPath: path))
            return (path, .custom(digest: digest, name: "Photo \(width)"))
        }
        let tab = try await copy(width: 256)
        let pane = try await copy(width: 128)
        var project = f.project
        var panes = project.layout.panes
        panes[0].tabs[0].background = projectBackgroundValue(path: nil)
        panes[0].tabs[0].image = tab.image
        panes[2].background = projectBackgroundValue(path: nil)
        panes[2].image = pane.image
        project.layout.root = project.layout.root.withPanes(panes)
        project.remote = ProjectRemote(serverKeyHash: "cc33", serverName: "elsewhere", rootPath: "~/elsewhere")
        project.opensOn = .thisMac
        try f.store.projectStore.upsert(project)
        let saved = try #require(f.store.projectStore.project(id: project.id))
        #expect(!saved.tabImages.isEmpty)
        return Imaged(saved: saved, tabPath: tab.path, panePath: pane.path)
    }

    /// The open ran `resolveTabImages`: the stored Project now has both paths.
    private func expectResolved(_ f: RemoteProjectFixture, _ imaged: Imaged) {
        let panes = f.store.projectStore.project(id: imaged.saved.id)?.layout.panes
        #expect(panes?[0].tabs[0].background?.imagePath == imaged.tabPath)
        #expect(panes?[2].background?.imagePath == imaged.panePath)
    }

    private func terminalTabs(_ session: SessionRuntime) -> [TabRuntime] {
        session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs)
    }

    @Test func openOnServerWithImagesBuildsRemoteSlotsOnTheChosenServer() async throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let imaged = try await savedWithImages(f)
        let remote = try oneOff(f, on: Self.gordonRef)
        let session = try f.store.openProject(id: imaged.saved.id, mode: .openNew, onServer: remote).session
        await f.store.tabImageRequest?.value
        expectResolved(f, imaged)
        #expect(!terminalTabs(session).isEmpty && terminalTabs(session).allSatisfy { $0.isRemote })
        #expect(!f.requests.isEmpty && f.requests.allSatisfy { $0.0.pin == "aa11" })
        #expect(session.remoteHome == SessionRemoteHome(server: Self.gordonRef, folder: imaged.saved.rootPath, localRoot: nil))
        #expect(session.remoteOverride == remote)
    }

    @Test func openOnServerWithImagesFocusExistingOrOpenOpensRemotely() async throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let imaged = try await savedWithImages(f)
        let first = try f.store.openProject(id: imaged.saved.id, mode: .focusExistingOrOpen, onServer: oneOff(f, on: Self.gordonRef))
        await f.store.tabImageRequest?.value
        expectResolved(f, imaged)
        #expect(first.wasCreated)
        #expect(terminalTabs(first.session).allSatisfy { $0.isRemote })
        #expect(first.session.remoteHome?.server.pin == "aa11")
        let again = try f.store.openProject(id: imaged.saved.id, mode: .focusExistingOrOpen, onServer: oneOff(f, on: Self.gordonRef))
        await f.store.tabImageRequest?.value
        #expect(!again.wasCreated)
        #expect(again.session.id == first.session.id)
    }

    @Test func openOnServerWithImagesLeavesTheSavedProjectUnchanged() async throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let imaged = try await savedWithImages(f)
        _ = try f.store.openProject(id: imaged.saved.id, onServer: oneOff(f, on: Self.gordonRef))
        await f.store.tabImageRequest?.value
        expectResolved(f, imaged)
        var after = try #require(f.store.projectStore.project(id: imaged.saved.id))
        #expect(after.opensOn == .thisMac)
        #expect(after.remote?.serverKeyHash == "cc33")
        after.lastOpenedAt = imaged.saved.lastOpenedAt
        var expected = imaged.saved
        var panes = expected.layout.panes
        panes[0].tabs[0].background = projectBackgroundValue(path: imaged.tabPath)
        panes[2].background = projectBackgroundValue(path: imaged.panePath)
        expected.layout.root = expected.layout.root.withPanes(panes)
        #expect(after == expected, "only the resolved image paths and lastOpenedAt change")
    }

    @Test func requestOpenOnServerWithImagesAnsweredTrustOpensOnTheServer() async throws {
        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.tearDown() }
        let imaged = try await savedWithImages(f)
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        let requestID = f.store.requestOpenProject(id: imaged.saved.id, onServer: try oneOff(f, on: Self.gordonRef), completion: { result = $0 })
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(result == nil)
        let request = try #require(f.store.windows.flatMap(\.pendingStartupTrusts).first)
        #expect(request.openID == requestID)
        f.store.resolveStartupTrust(requestID: request.id, choice: .run(rememberApproval: false))
        await awaitTaskBounded(f.store.projectOpenTask)
        let opened = try #require(try result?.get())
        await f.store.tabImageRequest?.value
        expectResolved(f, imaged)
        #expect(opened.wasCreated)
        #expect(terminalTabs(opened.session).allSatisfy { $0.isRemote })
        #expect(opened.session.remoteHome?.server.pin == "aa11")
        let oneOffHash = imaged.saved.opening(on: try oneOff(f, on: Self.gordonRef)).startupCommandsHash
        #expect(opened.session.startupCommandsHashRun == oneOffHash)
    }

    /// A one-off approval is never remembered by the sheet, but `decide`
    /// accepts a stored approval of the one-off's own hash.
    @Test func requestOpenOnServerWithImagesPreApprovedOpensOnTheServer() async throws {
        let f = try RemoteProjectFixture(startupCommand: "make")
        defer { f.tearDown() }
        let imaged = try await savedWithImages(f)
        let remote = try oneOff(f, on: Self.gordonRef)
        let hash = imaged.saved.opening(on: remote).startupCommandsHash
        try f.store.projectStore.recordApproval(id: imaged.saved.id, .asNamed(hash))
        let approved = try #require(f.store.projectStore.project(id: imaged.saved.id))
        #expect(ProjectStartupTrust.decide(approved.opening(on: remote)) == .runWithoutPrompt)
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        f.store.requestOpenProject(id: imaged.saved.id, onServer: remote, completion: { result = $0 })
        await awaitTaskBounded(f.store.projectOpenTask)
        #expect(f.store.windows.allSatisfy { $0.pendingStartupTrusts.isEmpty }, "no sheet")
        let opened = try #require(try result?.get())
        await f.store.tabImageRequest?.value
        expectResolved(f, imaged)
        #expect(opened.wasCreated)
        #expect(terminalTabs(opened.session).allSatisfy { $0.isRemote })
        #expect(opened.session.remoteHome?.server.pin == "aa11")
        #expect(opened.session.startupCommandsHashRun == hash)
    }

    @Test func projectOpenWithServerAndImagesOpensOnIt() async throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let imaged = try await savedWithImages(f)
        let (outcome, refusal) = await openForXPC(f, server: "gordon")
        #expect(refusal == nil)
        guard case .opened(let reply)? = outcome else {
            Issue.record("expected opened, got \(String(describing: outcome))")
            return
        }
        await f.store.tabImageRequest?.value
        expectResolved(f, imaged)
        #expect(reply.server == "gordon")
        #expect(reply.onThisMac == nil)
        let session = try #require(f.store.windows.flatMap(\.sessions).first { $0.id == reply.sessionID })
        #expect(terminalTabs(session).allSatisfy { $0.isRemote })
        #expect(session.remoteHome?.server.pin == "aa11")
    }

    /// gordon is this Mac's own server: rule 3 of `ProjectOpenTarget.resolve`.
    private func localServerFixture() async throws -> RemoteProjectFixture {
        let f = try RemoteProjectFixture(localRootExists: true, localKeyHashes: { ["aa11"] })
        await f.directory.refreshLocalServerKeys()
        #expect(f.directory.localServerKeyHashes == ["aa11"])
        return f
    }

    @Test func projectOpenOnThisMacsOwnServerRepliesOnThisMac() async throws {
        let f = try await localServerFixture()
        defer { f.tearDown() }
        let imaged = try await savedWithImages(f)
        var outcome: AppStateStore.ProjectOpenXPCOutcome?
        f.store.openProjectForXPC(name: f.project.name, openNew: false, server: Self.gordonRef) { outcome = $0 }
        await awaitTaskBounded(f.store.projectOpenTask)
        guard case .opened(let reply)? = outcome else {
            Issue.record("expected opened, got \(String(describing: outcome))")
            return
        }
        await f.store.tabImageRequest?.value
        expectResolved(f, imaged)
        #expect(reply.server == nil)
        #expect(reply.onThisMac == true)
        let session = try #require(f.store.windows.flatMap(\.sessions).first { $0.id == reply.sessionID })
        #expect(!terminalTabs(session).contains { $0.isRemote })
        #expect(session.remoteHome == nil)
        #expect(session.remoteOverride == nil)
    }

    @Test func localLandingGainsNoRemoteHomeOnRestoreOrRefresh() async throws {
        let f = try await localServerFixture()
        defer { f.tearDown() }
        let imaged = try await savedWithImages(f)
        let session = try f.store.openProject(id: imaged.saved.id, onServer: oneOff(f, on: Self.gordonRef)).session
        await f.store.tabImageRequest?.value
        expectResolved(f, imaged)
        #expect(session.remoteHome == nil)
        #expect(session.remoteOverride == nil)
        f.store.restoreRemoteHomes(in: f.store.windows)
        #expect(session.remoteHome == nil)
        f.store.refreshRemoteHomes()
        #expect(session.remoteHome == nil)
        #expect(!terminalTabs(session).contains { $0.isRemote })
    }

    @Test func restoredOneOffSessionWithImagesKeepsItsServer() async throws {
        let f = try RemoteProjectFixture(servers: [RemoteProjectFixture.gordon, Self.rimu])
        defer { f.tearDown() }
        let imaged = try await savedWithImages(f)
        let session = try f.store.openProject(id: imaged.saved.id, onServer: oneOff(f, on: Self.rimuRef)).session
        await f.store.tabImageRequest?.value
        expectResolved(f, imaged)
        session.remoteHome = nil
        f.store.restoreRemoteHomes(in: f.store.windows)
        #expect(session.remoteHome?.server.pin == "bb22")
        #expect(!terminalTabs(session).isEmpty && terminalTabs(session).allSatisfy { $0.isRemote })
        #expect(f.requests.allSatisfy { $0.0.pin == "bb22" })
    }

    @Test func refreshRemoteHomesWithImagesKeepsTheOneOffServer() async throws {
        let f = try RemoteProjectFixture(servers: [RemoteProjectFixture.gordon, Self.rimu])
        defer { f.tearDown() }
        let imaged = try await savedWithImages(f)
        let session = try f.store.openProject(id: imaged.saved.id, onServer: oneOff(f, on: Self.rimuRef)).session
        await f.store.tabImageRequest?.value
        expectResolved(f, imaged)
        #expect(session.remoteHome?.server.pin == "bb22")
        f.store.refreshRemoteHomes()
        #expect(session.remoteHome?.server.pin == "bb22")
        #expect(terminalTabs(session).allSatisfy { $0.isRemote })
    }
}
