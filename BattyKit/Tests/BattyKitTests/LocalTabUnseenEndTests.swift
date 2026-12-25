// LocalTabUnseenEndTests.swift

@testable import BattyKit
import AppKit
import Foundation
import GhosttyTerminal
import HostProtocol
import Testing

/// A local Tab whose shell ended after a relaunch before anyone looked at it
/// (#1156) stays in the layout file and in its Project, as a remote one does
/// (#1278).
@MainActor
struct LocalTabUnseenEndTests {
    private static let build = ProjectTab(title: "build", startupCommand: "make")
    private static let shell = ProjectTab(title: "shell")

    /// One run of Batty after a relaunch, with the Project's Session not selected.
    @MainActor
    private struct Run {
        let store: AppStateStore
        let session: SessionRuntime
        let transports: Transports

        var tabs: [TabRuntime] { session.tree.allPanes.flatMap(\.tabs) }

        func quit() throws -> HostLayoutSnapshot {
            try #require(HostLayoutSnapshot.decode(try HostLayoutSnapshot.capture(windows: store.windows) { _ in nil }.encoded()))
        }
    }

    @MainActor
    private final class Transports {
        var all: [UUID: FakeTransport] = [:]
    }

    /// What the helper answers for the Tabs: those in `ended` ended before this launch.
    private func relaunch(_ f: ProjectBackgroundFixture, _ snapshot: HostLayoutSnapshot, ended: Set<UUID> = []) throws -> Run {
        let transports = Transports()
        let factory = HostBridgeFactory { id, inputs in
            let transport = FakeTransport(keepsRunningAfterQuit: true)
            MainActor.assumeIsolated { transports.all[id] = transport }
            return HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: transport, mode: .restore)
        }
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero), localFolders: .unhurried(), preferences: f.testDefaults.defaults,
            projectsFileURL: f.projectsFile, backgroundGate: .acceptingEveryImage(defaults: f.testDefaults.defaults),
            layoutSnapshot: snapshot, restoredBridgeFactory: factory)
        store.projectBackgrounds = f.library
        let list = store.windows.flatMap(\.sessions).flatMap { $0.tree.allPanes }.flatMap(\.tabs).map {
            HostSessionInfo(id: $0.id, pid: 7, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 1), state: ended.contains($0.id) ? .exited(status: 0) : .running)
        }
        store.hostRestore.apply(list, client: HostClient(opener: FailingOpener(), protocolVersion: HostProtocolVersion.current), store: store)
        return Run(store: store, session: try #require(store.windows.flatMap(\.sessions).first { $0.projectID != nil }), transports: transports)
    }

    /// Opens the Project, then relaunches with another Session selected.
    private func start(_ f: ProjectBackgroundFixture) throws -> Run {
        let store = f.appStore()
        let project = f.project(name: "Keep", background: nil, layout: ProjectLayout(root: .pane(.terminal(tabs: [Self.build, Self.shell])), preset: .singlePane))
        try store.projectStore.upsert(project)
        let session = try store.openProject(id: project.id, mode: .openNew, contentFactory: { _ in nil }).session
        let window = try #require(store.windows.first { $0.sessions.contains { $0 === session } })
        window.selectedSessionID = try #require(window.sessions.first { $0 !== session }?.id)
        let snapshot = try #require(HostLayoutSnapshot.decode(try HostLayoutSnapshot.capture(windows: store.windows) { _ in nil }.encoded()))
        return try relaunch(f, snapshot)
    }

    /// The Tab's shell ends while the Tab only listens.
    private func end(_ index: Int, _ run: Run) async throws {
        let transport = try #require(run.transports.all[run.tabs[index].id])
        #expect(transport.calls == [.attach(run.tabs[index].id)], "test setup: it listens")
        transport.emit(.attached)
        transport.emit(.output(Data("last words".utf8)))
        transport.emit(.exited(status: 0, runtimeMilliseconds: 60_000))
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    private func updated(_ run: Run) throws -> [ProjectTab] {
        let id = try #require(run.session.projectID)
        let model = ProjectEditorViewModel(store: run.store.projectStore, folders: .allPresent(), backgrounds: run.store.projectBackgrounds)
        ProjectEditorWindowController.connectSaves(of: model, to: run.store)
        model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: run.session, destination: .update(id), store: run.store)))
        model.save()
        #expect(model.pendingConflict == nil)
        return run.store.projectStore.project(id: id)?.layout.panes.flatMap(\.tabs) ?? []
    }

    @Test func aSessionWhoseShellsEndedUnseenStaysInTheLayoutFile() async throws {
        let f = try ProjectBackgroundFixture()
        let run = try start(f)
        let ids = run.tabs.map(\.id)
        for index in 0..<2 { try await end(index, run) }
        let snapshot = try run.quit()
        let saved = snapshot.restorable.flatMap(\.sessions).first { $0.id == run.session.id }
        #expect(saved?.layout.panes.flatMap(\.tabs).map(\.id) == ids)
        #expect(saved?.layout.panes.flatMap(\.tabs).map(\.titleOverride) == ["build", "shell"])
        // Another relaunch: still there, and nothing is started for them unseen.
        let again = try relaunch(f, snapshot, ended: Set(ids))
        #expect(again.tabs.map(\.id) == ids)
        #expect(ids.allSatisfy { again.transports.all[$0]?.calls == [] })
    }

    @Test(arguments: [false, true])
    func anUpdateRemovesNothing(afterAnotherRelaunch: Bool) async throws {
        let f = try ProjectBackgroundFixture()
        var run = try start(f)
        let ids = run.tabs.map(\.id)
        for index in 0..<2 { try await end(index, run) }
        if afterAnotherRelaunch { run = try relaunch(f, try run.quit(), ended: Set(ids)) }
        let tabs = try updated(run)
        #expect(tabs.map(\.title) == ["build", "shell"])
        #expect(tabs.map(\.startupCommand) == ["make", nil])
    }

    /// What the first showing then does is libghostty's: it closes the surface of
    /// a shell that ended, whatever its status, once its output is drawn.
    @Test(.enabled(if: SlowTests.enabled, "slow: run with ./build.sh unit --full"), arguments: [Int32(0), 3])
    func theFirstShowingClosesIt(status: Int32) async throws {
        let transport = FakeTransport(keepsRunningAfterQuit: true)
        let id = UUID()
        let inputs = HostSpawnInputs(tabID: id, paneID: nil, sessionID: nil, commandOverride: nil, shell: "/bin/zsh", workingDirectory: "/tmp", baseEnvironment: [:], resourcesDirectory: nil, homeDirectory: "/Users/me", bundlePath: "/App.app", cursorBlink: true, termProgramVersion: "v")
        let (bridge, session) = HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: transport, mode: .restore)
        bridge.resolveRestore(.attach)
        #expect(bridge.startListening { _ in })
        transport.emit(.attached)
        transport.emit(.exited(status: status, runtimeMilliseconds: 60_000))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = NSView(frame: window.contentLayoutRect)
        let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let state = TerminalViewState(controller: TerminalController())
        var closed = false
        state.onClose = { _ in closed = true }
        view.delegate = state
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
        view.controller = state.controller
        window.contentView?.addSubview(view)
        defer {
            view.controller = nil
            view.removeFromSuperview()
            window.contentView = nil
        }
        await awaitTerminalStatePublish(maxTurns: 200) { bridge.isStarted }
        try #require(bridge.isStarted, "no surface in the unit host")
        #expect(!closed)
        transport.emit(.snapshot(Data("last words".utf8)))
        transport.emit(.attached)
        transport.emit(.exited(status: status, runtimeMilliseconds: 60_000))
        #expect(session.waitForPendingOutput())
        await awaitTerminalStatePublish(maxTurns: 200) {
            state.controller.tick()
            return closed
        }
        #expect(closed)
    }
}
