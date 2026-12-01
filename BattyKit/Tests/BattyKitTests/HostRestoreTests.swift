// HostRestoreTests.swift

import AppKit
@testable import BattyKit
import BattyXPCCore
import Foundation
import HostProtocol
import Testing

nonisolated struct HostRestorePlannerTests {
    private func info(_ id: UUID, _ state: HostSessionInfo.State, paneID: UUID? = nil, attached: Bool = false) -> HostSessionInfo {
        HostSessionInfo(id: id, pid: 100, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 0), state: state, clientMetadata: HostClientPlacement(paneID: paneID, sessionID: nil).encoded(), attached: attached)
    }

    @Test func runningAttachesExitedIsShownAndMissingOrClosingStartFresh() {
        let running = UUID(), exited = UUID(), missing = UUID(), closing = UUID()
        let plan = HostRestorePlanner.plan(
            restoredTabIDs: [running, exited, missing, closing],
            restoredPaneIDs: [],
            sessions: [info(running, .running), info(exited, .exited(status: 3)), info(closing, .closing)]
        )
        #expect(plan.outcomes == [running: .attach, exited: .exited(status: 3), missing: .fresh, closing: .fresh])
        #expect(plan.claimed == [running, exited])
        #expect(plan.placements.isEmpty)
    }

    @Test func unlistedSessionGoesBackIntoItsRestoredPane() {
        let pane = UUID(), orphan = UUID()
        let plan = HostRestorePlanner.plan(restoredTabIDs: [], restoredPaneIDs: [pane], sessions: [info(orphan, .running, paneID: pane)])
        #expect(plan.placements == [HostRestorePlanner.Placement(tabID: orphan, paneID: pane)])
        #expect(plan.claimed == [orphan])
    }

    /// Left unclaimed, so the helper closes it after the grace window.
    @Test func unlistedSessionWithoutARestoredPaneIsNotClaimed() {
        let unknownPane = UUID(), noMetadata = UUID(), exited = UUID(), attached = UUID()
        let plan = HostRestorePlanner.plan(
            restoredTabIDs: [],
            restoredPaneIDs: [UUID()],
            sessions: [
                info(UUID(), .running, paneID: unknownPane),
                HostSessionInfo(id: noMetadata, pid: 1, cols: 80, rows: 24, createdAt: Date(), state: .running),
                info(exited, .exited(status: 0), paneID: unknownPane),
                info(attached, .running, paneID: unknownPane, attached: true),
            ]
        )
        #expect(plan.placements.isEmpty)
        #expect(plan.claimed.isEmpty)
    }

    @Test func placementComesFromTheSpecsBattyIDs() {
        let pane = UUID(), session = UUID()
        let spec = SpawnSpec(path: "/bin/zsh", argv: ["-zsh"], env: ["BATTY_PANE_ID": pane.uuidString, "BATTY_SESSION_ID": session.uuidString], cwd: "/", cols: 80, rows: 24)
        #expect(HostClientPlacement.decode(HostClientPlacement(spec: spec).encoded()) == HostClientPlacement(paneID: pane, sessionID: session))
    }
}

@MainActor
struct HostRestoreCoordinatorTests {
    /// A client that never connects; `send` reports failure and does nothing.
    private let client = HostClient(opener: FailingOpener(), protocolVersion: HostProtocolVersion.current)

    private func restoredTab(_ coordinator: HostRestoreCoordinator, transport: FakeTransport) -> TabRuntime {
        let factory = HostBridgeFactory { id, inputs in
            HostTerminalBridge.makeLive(tabID: id, inputs: inputs, transport: transport, mode: .restore)
        }
        return coordinator.makeTab(HostLayoutSnapshot.Tab(id: UUID(), titleOverride: "t", workingDirectory: "/tmp"), factory: factory)
    }

    @Test func helperReplyResolvesEveryRestoredTab() throws {
        let coordinator = HostRestoreCoordinator()
        let running = FakeTransport(), exited = FakeTransport(), missing = FakeTransport()
        let runningTab = restoredTab(coordinator, transport: running)
        let exitedTab = restoredTab(coordinator, transport: exited)
        let missingTab = restoredTab(coordinator, transport: missing)
        #expect(coordinator.pendingTabIDs == [runningTab.id, exitedTab.id, missingTab.id])
        #expect(runningTab.titleOverride == "t")
        for tab in [runningTab, exitedTab, missingTab] {
            tab.hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        }
        #expect(running.calls.isEmpty && exited.calls.isEmpty && missing.calls.isEmpty)

        coordinator.apply([
            HostSessionInfo(id: runningTab.id, pid: 1, cols: 80, rows: 24, createdAt: Date(), state: .running),
            HostSessionInfo(id: exitedTab.id, pid: 2, cols: 80, rows: 24, createdAt: Date(), state: .exited(status: 1)),
        ], client: client, store: AppStateStore())

        #expect(running.calls == [.attach(runningTab.id), .resize(80, 24)])
        #expect(exited.calls == [.attach(exitedTab.id), .resize(80, 24)])
        guard case .start(let id, _)? = missing.calls.first else {
            Issue.record("missing Terminal Session should start fresh")
            return
        }
        #expect(id == missingTab.id)
        #expect(coordinator.pendingTabIDs.isEmpty)
    }

    @Test func noReplyStartsEveryRestoredTabFresh() {
        let coordinator = HostRestoreCoordinator()
        let transport = FakeTransport()
        let tab = restoredTab(coordinator, transport: transport)
        coordinator.apply(nil, client: client, store: AppStateStore())
        tab.hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        guard case .start? = transport.calls.first else {
            Issue.record("expected a fresh start")
            return
        }
    }

    @Test func unlistedSessionIsAddedToItsPaneWithoutTakingFocus() throws {
        let coordinator = HostRestoreCoordinator()
        let store = AppStateStore()
        let pane = try #require(store.windows[0].sessions.first?.tree.allPanes.first)
        let active = pane.activeTabID
        coordinator.noteRestoredPanes([pane.id])
        let orphan = UUID()
        coordinator.apply([
            HostSessionInfo(id: orphan, pid: 7, cols: 80, rows: 24, createdAt: Date(), state: .running, clientMetadata: HostClientPlacement(paneID: pane.id, sessionID: nil).encoded()),
        ], client: client, store: store)
        #expect(pane.tabs.last?.id == orphan)
        #expect(pane.activeTabID == active)
        #expect(pane.tabs.last?.hostBridge?.mode == .restore)
    }
}

@MainActor
struct AppStateStoreLayoutRestoreTests {
    @Test func snapshotReplacesTheSeededWindow() {
        let tabID = UUID()
        let paneID = UUID()
        let snapshot = HostLayoutSnapshot(windows: [
            HostLayoutSnapshot.Window(id: UUID(), frame: HostLayoutSnapshot.Rect(x: 0, y: 0, width: 500, height: 400), sessions: [
                HostLayoutSnapshot.Session(id: UUID(), title: "Restored", titleOverride: true, colorIndex: 2, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: paneID,
                                           layout: .pane(HostLayoutSnapshot.Pane(id: paneID, isHidden: false, activeTabID: tabID, tabs: [HostLayoutSnapshot.Tab(id: tabID)]))),
            ], selectedSessionID: nil),
            HostLayoutSnapshot.Window(id: UUID(), frame: nil, sessions: [
                HostLayoutSnapshot.Session(id: UUID(), title: "Second", titleOverride: false, colorIndex: 0, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil,
                                           layout: .pane(HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [HostLayoutSnapshot.Tab(id: UUID())]))),
            ], selectedSessionID: nil),
        ])
        let store = AppStateStore(layoutSnapshot: snapshot)
        #expect(store.windows.map(\.id.value) == snapshot.windows.map(\.id))
        #expect(store.initialWindowID.value == snapshot.windows[0].id)
        #expect(store.windows[0].sessions.map(\.title) == ["Restored"])
        let tab = store.windows[0].sessions[0].tree.allPanes[0].tabs[0]
        #expect(tab.id == tabID)
        #expect(tab.hostBridge?.mode == .restore)
        #expect(store.hostRestore.pendingTabIDs.count == 2)
    }

    @Test func noSnapshotKeepsTheSeededSession() {
        let store = AppStateStore()
        #expect(store.windows.count == 1)
        #expect(store.windows[0].sessions.count == 1)
        #expect(store.hostRestore.pendingTabIDs.isEmpty)
    }
}

@MainActor
struct HostSessionPersistenceTests {
    private func tempFile() -> HostLayoutFile {
        HostLayoutFile(url: FileManager.default.temporaryDirectory.appendingPathComponent("HostSessionPersistenceTests-\(UUID().uuidString)").appendingPathComponent(HostLayoutFile.fileName))
    }

    @Test func writesOnlyWhenTheLayoutChanges() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore()
        #expect(persistence.persist(store: store))
        #expect(!persistence.persist(store: store))
        store.windows[0].addSession(title: "Another")
        #expect(persistence.persist(store: store))
        #expect(file.read()?.windows.first?.sessions.map(\.title).contains("Another") == true)
    }

    @Test func gateOffNeverReadsOrWrites() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let persistence = HostSessionPersistence(file: file, gate: { false })
        #expect(!persistence.persist(store: AppStateStore()))
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        try file.write(try HostLayoutSnapshot.capture(windows: AppStateStore().windows) { _ in nil }.encoded())
        #expect(HostSessionPersistence.launchSnapshot(file: file, gateOn: false) == nil)
        #expect(HostSessionPersistence.launchSnapshot(file: file, gateOn: true) != nil)
    }

    @Test func finalWriteFreezesTheFile() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore()
        persistence.writeFinal(store: store)
        #expect(persistence.isFrozen)
        let written = try Data(contentsOf: file.url)
        store.windows[0].addSession(title: "After quit")
        #expect(!persistence.persist(store: store))
        #expect(try Data(contentsOf: file.url) == written)
    }

    /// Every Session closed: nothing to restore next launch.
    @Test func emptyLayoutRemovesTheFile() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        let persistence = HostSessionPersistence(file: file, gate: { true })
        let store = AppStateStore()
        persistence.persist(store: store)
        let session = try #require(store.windows[0].sessions.first)
        store.windows[0].removeSession(id: session.id)
        #expect(persistence.persist(store: store))
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        #expect(HostSessionPersistence.launchSnapshot(file: file, gateOn: true) == nil)
    }
}

@MainActor
struct HostRestartTests {
    @Test func menuItemNeedsTheFlagAndTheOptIn() {
        let on = FeatureFlags(sharedProjectImages: false, ptyHost: true)
        let off = FeatureFlags(sharedProjectImages: false, ptyHost: false)
        #expect(HostRestart.isAvailable(flags: on, optIn: true))
        #expect(!HostRestart.isAvailable(flags: on, optIn: false))
        #expect(!HostRestart.isAvailable(flags: off, optIn: true))
        #expect(!HostRestart.isAvailable(flags: off, optIn: false))
    }

    @Test func cancelledQuitMeansNoRestart() {
        var terminated = false
        HostRestart.request(preconfirmedQuit: PreconfirmedQuit()) {
            terminated = true
            HostRestart.quitRequestReceived()
        }
        #expect(terminated)
        #expect(HostRestart.isRequested)
        HostRestart.cancel()
        #expect(!HostRestart.isRequested)
    }

    /// `terminate` returned without asking the delegate (a modal session):
    /// no quit is coming, so a later Cmd-Q must not restart.
    @Test func terminateThatNeverAskedTheDelegateDropsTheRequest() {
        HostRestart.request(preconfirmedQuit: PreconfirmedQuit()) {}
        #expect(!HostRestart.isRequested)
    }

    @Test func pendingQuitKeepsTheRequest() {
        HostRestart.request(preconfirmedQuit: PreconfirmedQuit()) { HostRestart.quitRequestReceived() }
        #expect(HostRestart.isRequested)
        HostRestart.cancel()
    }

    /// File › Restart → `applicationShouldTerminate` (no "Quit Batty?", the
    /// quit is preconfirmed) → `.terminateNow` → the relauncher, spawned
    /// exactly once.
    @Test func restartSpawnsTheRelauncherOnce() {
        let store = AppStateStore()
        let quit = PreconfirmedQuit()
        var spawned: [[String]] = []
        let spawn: ([String]) -> Result<pid_t, POSIXError> = { spawned.append($0); return .success(99) }
        let outcome = FileManager.default.temporaryDirectory.appendingPathComponent("restart-\(UUID().uuidString).txt")
        HostRestart.request(preconfirmedQuit: quit) {
            HostRestart.quitRequestReceived()
            let reply = store.handleTerminateRequest(promptsEditor: false, preconfirmedQuit: quit, confirm: { _ in false }, reply: { _ in })
            #expect(reply == .terminateNow)
            #expect(HostRestart.isRequested)
            for _ in 0..<2 {
                HostRestart.launchRelauncherIfRequested(pid: 4321, bundleURL: URL(fileURLWithPath: "/Applications/Batty Beta.app"), bundleIdentifier: "co.sstools.Batty.beta", outcomeURL: outcome, spawn: spawn)
            }
        }
        #expect(spawned.count == 1)
        let argv = spawned.first
        #expect(argv?.first == "/bin/sh")
        #expect(argv?.suffix(5) == ["4321", "/Applications/Batty Beta.app", "co.sstools.Batty.beta", outcome.path, "/usr/bin/open"])
        #expect(!HostRestart.isRequested)
    }

    /// `.terminateLater` (the Project Editor's question): `terminate`
    /// returns while the quit is pending, and the deferred "proceed" still
    /// relaunches.
    @Test func deferredQuitStillRelaunches() {
        var spawned = 0
        HostRestart.request(preconfirmedQuit: PreconfirmedQuit()) { HostRestart.quitRequestReceived() }
        #expect(HostRestart.isRequested)
        HostRestart.launchRelauncherIfRequested(pid: 1, bundleURL: URL(fileURLWithPath: "/tmp/x.app"), bundleIdentifier: "x", outcomeURL: URL(fileURLWithPath: "/tmp/x.txt")) { _ in
            spawned += 1
            return .success(2)
        }
        #expect(spawned == 1)
    }

    @Test func restartMarksAPreconfirmedQuitBeforeTerminate() {
        let quit = PreconfirmedQuit()
        let quitGuard = HostQuitGuard(control: RecordingSuddenTermination())
        var pendingAtTerminate: PreconfirmedQuit.Reason?
        HostRestart.request(quitGuard: quitGuard, preconfirmedQuit: quit) {
            pendingAtTerminate = quit.pending
            HostRestart.quitRequestReceived()
        }
        #expect(pendingAtTerminate == .restart)
        HostRestart.cancel(quitGuard: quitGuard)
        #expect(!HostRestart.isRequested)
    }

    @Test func restartSkipsTheQuitAlert() {
        let store = AppStateStore()
        let quit = PreconfirmedQuit()
        let quitGuard = HostQuitGuard(control: RecordingSuddenTermination())
        var confirmCalls = 0
        var reply: NSApplication.TerminateReply?
        HostRestart.request(quitGuard: quitGuard, preconfirmedQuit: quit) {
            HostRestart.quitRequestReceived()
            reply = store.handleTerminateRequest(
                promptsEditor: false,
                preconfirmedQuit: quit,
                confirm: { _ in confirmCalls += 1; return false },
                reply: { _ in }
            )
        }
        #expect(reply == .terminateNow)
        #expect(confirmCalls == 0)
        #expect(quit.pending == nil)
        #expect(HostRestart.isRequested)
        HostRestart.cancel(quitGuard: quitGuard)
        #expect(!HostRestart.isRequested)
    }

    /// A Restart refused before the delegate was asked leaves no mark, so
    /// the next Cmd-Q still asks "Quit Batty?".
    @Test func droppedRestartClearsTheMark() {
        let store = AppStateStore()
        let quit = PreconfirmedQuit()
        HostRestart.request(quitGuard: HostQuitGuard(control: RecordingSuddenTermination()), preconfirmedQuit: quit) {}
        #expect(quit.pending == nil)
        #expect(!HostRestart.isRequested)
        var confirmCalls = 0
        let reply = store.handleTerminateRequest(
            promptsEditor: false,
            preconfirmedQuit: quit,
            confirm: { _ in confirmCalls += 1; return false },
            reply: { _ in }
        )
        #expect(confirmCalls == 1)
        #expect(reply == .terminateCancel)
    }

    @Test func plainQuitSpawnsNothing() {
        var spawned = 0
        HostRestart.launchRelauncherIfRequested(pid: 1, bundleURL: URL(fileURLWithPath: "/tmp/x.app"), bundleIdentifier: "x", outcomeURL: URL(fileURLWithPath: "/tmp/x.txt")) { _ in
            spawned += 1
            return .success(2)
        }
        #expect(spawned == 0)
    }
}
