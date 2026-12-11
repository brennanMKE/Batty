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

    @Test func openOnServerBuildsRemoteSlotsOnTheChosenServer() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f)
        #expect(f.store.openProjectOnServer(id: saved.id) == .opening(Self.gordonRef))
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

    @Test func openOnServerWithTheSavedServerIsAPlainOpen() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        #expect(f.store.openProjectOnServer(id: f.project.id, server: Self.gordonRef) == .opening(Self.gordonRef))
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

    @Test func requestOpenOnTheSavedServerDoesNotFocusAOneOffOnAnother() throws {
        let f = try RemoteProjectFixture(servers: [RemoteProjectFixture.gordon, Self.rimu])
        defer { f.tearDown() }
        let away = try f.store.openProject(id: f.project.id, onServer: oneOff(f, on: Self.rimuRef))
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        f.store.requestOpenProject(id: f.project.id, onServer: try oneOff(f, on: Self.gordonRef), completion: { result = $0 })
        let opened = try #require(try result?.get())
        #expect(opened.wasCreated)
        #expect(opened.session.id != away.session.id)
        #expect(opened.session.remoteHome?.server.pin == "aa11")
    }

    @Test func requestOpenOnTheSavedServerAsksTrustInsteadOfSkippingToAOneOff() throws {
        let f = try RemoteProjectFixture(startupCommand: "make", servers: [RemoteProjectFixture.gordon, Self.rimu])
        defer { f.tearDown() }
        let away = try f.store.openProject(id: f.project.id, onServer: oneOff(f, on: Self.rimuRef))
        var result: Result<AppStateStore.ProjectOpenResult, Error>?
        let requestID = f.store.requestOpenProject(
            id: f.project.id, onServer: try oneOff(f, on: Self.gordonRef), completion: { result = $0 })
        #expect(result == nil, "the rimu Session is not focused in its place")
        let request = try #require(f.store.windows.flatMap(\.pendingStartupTrusts).first)
        #expect(request.id == requestID)
        #expect(request.canRemember, "the saved server keeps its stored approval")
        f.store.resolveStartupTrust(requestID: request.id, choice: .run(rememberApproval: false))
        let opened = try #require(try result?.get())
        #expect(opened.wasCreated)
        #expect(opened.session.id != away.session.id)
        #expect(opened.session.remoteHome?.server.pin == "aa11")
        #expect(opened.session.startupCommandsHashRun == f.project.startupCommandsHash)
    }

    @Test func openOnServerOnTheSavedServerFocusesASessionThere() throws {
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
        let requested = try #require(try result?.get())
        #expect(!requested.wasCreated)
        #expect(requested.session.id == plain.session.id)
    }

    @Test func openOnServerWithTheGateClosedOpensNothing() throws {
        let f = try RemoteProjectFixture(optIn: false, localRootExists: true, plainSession: true)
        defer { f.tearDown() }
        let window = f.store.windows[0]
        #expect(f.store.openProjectOnServer(id: f.project.id, in: window) == .gateClosed)
        #expect(f.store.openProjectOnServer(id: f.project.id, server: Self.gordonRef) == .gateClosed)
        #expect(!f.store.windows.flatMap(\.sessions).contains { $0.projectID == f.project.id })
        #expect(window.remoteSheet == nil)
        #expect(f.requests.isEmpty)
    }

    @Test func openOnServerWithSeveralServersPresentsTheSelector() throws {
        let f = try RemoteProjectFixture(plainSession: true, servers: [RemoteProjectFixture.gordon, Self.rimu])
        defer { f.tearDown() }
        let saved = try savedOnThisMac(f, remote: nil)
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: f.defaults)
        let window = f.store.windows[0]
        #expect(f.store.openProjectOnServer(id: saved.id, in: window) == .choosing)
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
    }
}
