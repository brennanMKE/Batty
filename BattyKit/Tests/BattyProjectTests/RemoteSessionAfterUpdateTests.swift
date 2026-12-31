// RemoteSessionAfterUpdateTests.swift

@testable import BattyHostTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Sessions that are open while Batty is updated from 1.6.10, which noted the
/// server in the Project and not in the Session.
@MainActor
struct RemoteSessionAfterUpdateTests {
    private static let folder = "~/Developer/Batty"

    /// Opens it on the server, where its terminals run.
    private func openThere(_ f: RemoteProjectFixture) throws -> SessionRuntime {
        var terminals = 0
        f.store.remoteTabSpecFactory = { server, _ in
            terminals += 1
            return RemoteTabSpec(server: server, request: .attach(terminalID: "t\(terminals)", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())
        }
        return try f.open()
    }

    /// The layout file as 1.6.10 wrote it for a Project that was set to `remote`,
    /// opened on `opensOn`.
    private func layout1610(_ f: RemoteProjectFixture, opensOn: String = "remote", hasBase: Bool = true) throws -> Data {
        let data = try HostLayoutSnapshot.capture(windows: f.store.windows) { _ in nil }.encoded()
        var root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        // It holds up to four copies of the Windows, each for another Batty.
        var removed = 0
        for key in ["windowsWithAllPanes", "windowsWithRemote", "windowsWithViews", "windows"] {
            root[key] = (root[key] as? [[String: Any]])?.map { window in
                var window = window
                window["sessions"] = (window["sessions"] as? [[String: Any]])?.map { session in
                    let kept = session.filter { !["remoteServerPin", "remoteServerName", "remoteRoot"].contains($0.key) }
                    removed += session.count - kept.count
                    return kept
                }
                return window
            }
        }
        if opensOn == "remote", f.store.windows.flatMap(\.sessions).contains(where: { $0.remoteOverride != nil }) { try #require(removed >= 3) }
        root["projectBases"] = hasBase ? try #require(root["projectBases"] as? [String: String]).mapValues { text in
            var base = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            base["remote"] = ["serverKeyHash": f.remote.serverKeyHash, "serverName": f.remote.serverName, "rootPath": f.remote.rootPath]
            base["opensOn"] = opensOn
            return String(decoding: try JSONSerialization.data(withJSONObject: base, options: .sortedKeys), as: UTF8.self)
        } : nil
        return try JSONSerialization.data(withJSONObject: root)
    }

    private func relaunch(_ f: RemoteProjectFixture, _ layout: Data) throws -> (store: AppStateStore, session: SessionRuntime) {
        let snapshot = try #require(HostLayoutSnapshot.decode(layout))
        let store = AppStateStore(
            localFolders: .unhurried(), preferences: f.defaults, projectsFileURL: f.base.appendingPathComponent("projects.json"),
            featureFlags: f.store.featureFlags, layoutSnapshot: snapshot,
            remoteRestoreSpec: { RemoteTabSpec(server: $0, request: $1, channel: FakeRemoteChannel(), clock: TestClock()) })
        store.remoteServerDirectory = f.directory
        store.refreshRemoteHomes()
        return (store, try #require(store.windows.flatMap(\.sessions).first { $0.projectID == f.project.id }))
    }

    private func expectOnServer(_ session: SessionRuntime, _ location: SourceLocation = #_sourceLocation) {
        #expect(session.remoteOverride?.serverKeyHash == "aa11" && session.remoteOverride?.rootPath == Self.folder, sourceLocation: location)
        #expect(session.remoteHome?.server.pin == "aa11" && session.remoteHome?.folder == Self.folder, sourceLocation: location)
        let tabs = session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs)
        #expect(!tabs.isEmpty && tabs.allSatisfy { $0.isRemote }, sourceLocation: location)
    }

    @Test func aSessionOpenedBy1610StaysOnItsServer() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        _ = try openThere(f)
        let (store, session) = try relaunch(f, layout1610(f))
        expectOnServer(session)
        // The next file says it by itself.
        let next = try HostLayoutSnapshot.capture(windows: store.windows) { _ in nil }.encoded()
        expectOnServer(try relaunch(f, next).session)
    }

    /// Without the Project it was opened with, its terminals and the server that the Project opened on say it.
    @Test(arguments: [true, false]) func aSessionWithoutItsProjectsVersion(wasOpenedThere: Bool) throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        _ = try openThere(f)
        var project = try #require(f.store.projectStore.project(id: f.project.id))
        #expect(project.hosts.keys.sorted() == ["aa11"])
        if !wasOpenedThere {
            try f.store.projectStore.delete(id: project.id)
            project.hosts = [:]
            try f.store.projectStore.upsert(project)
        }
        let session = try relaunch(f, layout1610(f, hasBase: false)).session
        #expect((session.remoteOverride?.serverKeyHash == "aa11") == wasOpenedThere)
        #expect((session.remoteHome != nil) == wasOpenedThere)
    }

    /// The Project had a server but was set to This Mac, with a Tab on that server added.
    @Test func aLocalSessionStaysHere() throws {
        let f = try RemoteProjectFixture(localRootExists: true)
        defer { f.tearDown() }
        let session = try f.store.openProject(id: f.project.id, contentFactory: nil).session
        let there = TabRuntime(remote: RemoteTabSpec(
            server: RemoteServerRef(pin: "aa11", name: "gordon"),
            request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock()))
        session.tree.root = .leaf(PaneRuntime(tabs: [TabRuntime(workingDirectory: f.localRoot.path, hostBridgeFactory: .disabled), there]))
        let again = try relaunch(f, layout1610(f, opensOn: "this-mac")).session
        #expect(again.remoteOverride == nil && again.remoteHome == nil)
        #expect(again.tree.allPanes.flatMap(\.tabs).map(\.isRemote) == [false, true])
    }

    /// Set to the server, but opened on this Mac, since the server couldn't be used then.
    @Test func aSessionThatOpenedHereInsteadStaysHere() throws {
        let f = try RemoteProjectFixture(localRootExists: true)
        defer { f.tearDown() }
        _ = try f.store.openProject(id: f.project.id, contentFactory: nil).session
        let again = try relaunch(f, layout1610(f)).session
        #expect(again.remoteOverride == nil && again.remoteHome == nil)
    }

    @Test func newTabsFollowTheSession() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        _ = try openThere(f)
        let (store, session) = try relaunch(f, layout1610(f))
        var folders: [String?] = []
        store.remoteTabSpecFactory = { server, request in
            if case .create(let folder, _, _, _, _) = request { folders.append(folder) }
            return RemoteTabSpec(server: server, request: request, channel: FakeRemoteChannel(), clock: TestClock())
        }
        let window = try #require(store.windows.first { $0.sessions.contains { $0 === session } })
        window.setSelectedSession(id: session.id)
        let tab = try #require(store.newTabFollowingHome(in: window))
        #expect(tab.remote?.server.pin == "aa11" && folders == [Self.folder])
    }

    @Test func aSavedProjectDoesNotMoveIt() throws {
        let f = try RemoteProjectFixture()
        defer { f.tearDown() }
        let session = try openThere(f)
        var project = try #require(f.store.projectStore.project(id: f.project.id))
        project.rootPath = "/srv/other"
        try f.store.projectStore.upsert(project)
        f.store.refreshRemoteHomes()
        expectOnServer(session)
        expectOnServer(try relaunch(f, layout1610(f)).session)
    }

    /// Started by 1.6.10 with the folder written out, and asked for as `~/…` now.
    @Test func aRunWithAnAbsoluteFolderIsNotChanged() {
        let folder = "/Users/ann/Developer/site"
        let project = RunningProjectFixtures.project(tabs: [ProjectTab(workingDirectory: "web", startupCommand: "make serve")])
        let ran = RunCommandApproval([RunSlot(slot: "a", terminal: "t-a", state: .exited, title: "Server", command: "make serve", folder: folder + "/web")])
        #expect(ran.isSaved(in: project, pin: "pin", runFolder: folder, home: "/Users/ann"))
        #expect(!ran.isSaved(in: project, pin: "pin", runFolder: folder, home: "/Users/other"))
        #expect(!ran.isSaved(in: project, pin: "pin", runFolder: folder), "nobody says that it is the same")
    }
}
