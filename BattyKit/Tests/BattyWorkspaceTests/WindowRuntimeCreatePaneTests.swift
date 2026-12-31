// WindowRuntimeCreatePaneTests.swift

@testable import BattyHostTestSupport
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Covers `WindowRuntime.createPane(kind:direction:contentFactory:)` (#0331)
/// — the menu / Command Palette / keyboard-shortcut counterpart to #0315's
/// CLI `batty pane split --view <kind>`. `BattyCommands`' "New Pane"
/// submenus, `BattyShortcuts`' NSEvent-monitor cases, and
/// `CommandPaletteView.dispatch(_:)`'s new cases all call this one method,
/// so its own behavior (kind, direction, focus, no-session guard) is what
/// every surface actually depends on.
@MainActor
struct WindowRuntimeCreatePaneTests {

    @Test func createPaneAddsATypedPaneAndReturnsIt() {
        let store = AppStateStore()
        let window = store.windows[0]
        let session = window.selectedSession!
        let countBefore = session.tree.allPanes.count

        // contentFactory: { _ in nil } — this test is about the split
        // mechanics (count, kind, focus), not about a kind's real content.
        // Without it, `.gitStatus`'s real conformer would start a real
        // FSEventStream as a side effect of this unrelated test.
        let newPane = window.createPane(kind: .gitStatus, contentFactory: { _ in nil })

        #expect(newPane != nil)
        #expect(newPane?.content == nil)
        #expect(newPane?.kind == .gitStatus)
        #expect(session.tree.allPanes.count == countBefore + 1)
        #expect(session.tree.allPanes.contains { $0.id == newPane?.id })
    }

    @Test func createPaneMovesFocusToTheNewPane() {
        let store = AppStateStore()
        let window = store.windows[0]
        let session = window.selectedSession!
        let originalFocused = session.tree.focusedPaneID

        // contentFactory: { _ in nil } — see the comment above; this test
        // is about focus, not about `.systemMetrics`'s real sampling loop.
        let newPane = window.createPane(kind: .systemMetrics, contentFactory: { _ in nil })

        #expect(newPane != nil)
        #expect(session.tree.focusedPaneID == newPane?.id)
        #expect(session.tree.focusedPaneID != originalFocused)
    }

    @Test func createPaneDefaultsToHorizontalDirection() {
        let store = AppStateStore()
        let window = store.windows[0]
        let session = window.selectedSession!
        let sourcePane = session.tree.focusedPane

        // contentFactory: { _ in nil } — avoids `.processStatus`'s real
        // polling Task; this test is only about split geometry.
        let newPane = window.createPane(kind: .processStatus, contentFactory: { _ in nil })

        // A horizontal split places the new pane as a same-row sibling in
        // the next column (`docs`'s "2/1 is a horizontal sibling (second
        // column, first row)").
        let positions = session.tree.panePositions
        #expect(positions[sourcePane.id]?.row == positions[newPane!.id]?.row)
        #expect(positions[sourcePane.id]?.column != positions[newPane!.id]?.column)
    }

    @Test func createPaneRespectsAnExplicitVerticalDirection() {
        let store = AppStateStore()
        let window = store.windows[0]
        let session = window.selectedSession!
        let sourcePane = session.tree.focusedPane

        // contentFactory: { _ in nil } — avoids `.lmStudioDashboard`'s
        // real subprocess/HTTP polling; this test is only about split
        // geometry.
        let newPane = window.createPane(kind: .lmStudioDashboard, direction: .vertical, contentFactory: { _ in nil })

        let positions = session.tree.panePositions
        #expect(positions[sourcePane.id]?.column == positions[newPane!.id]?.column)
        #expect(positions[sourcePane.id]?.row != positions[newPane!.id]?.row)
    }

    @Test func createPaneReturnsNilWhenThereIsNoSelectedSession() {
        let store = AppStateStore()
        let window = store.windows[0]
        let countBefore = window.selectedSession!.tree.allPanes.count
        window.selectedSessionID = nil

        let newPane = window.createPane(kind: .gitStatus, contentFactory: { _ in nil })

        #expect(newPane == nil)
        window.selectedSessionID = store.sessions[0].id
        #expect(window.selectedSession!.tree.allPanes.count == countBefore,
                "createPane must not mutate any tree when there is no selected Session")
    }

    // MARK: - #0331: at least one full round trip through the real
    // production dispatch, not just the injected-factory mechanics above.
    // `.processStatus`'s real conformer is the one kind this suite already
    // constructs for real elsewhere (`AppStateStorePaneSplitTests`), with
    // deterministic `closePane` cleanup rather than leaving its 1s
    // sampling Task to the rest of the test process.

    @Test func dispatchSplitHorizontalProcessStatusCreatesARealProcessStatusPane() {
        let store = AppStateStore()
        let window = store.windows[0]
        let session = window.selectedSession!
        let countBefore = session.tree.allPanes.count
        let view = CommandPaletteView(isPresented: .constant(true), store: store)

        view.dispatch(.splitHorizontalProcessStatus)

        let newPane = session.tree.allPanes.first { $0.kind == .processStatus }
        #expect(newPane != nil)
        #expect(session.tree.allPanes.count == countBefore + 1)

        // Deterministic cleanup, not left to ARC timing (docs/pane-view-
        // lifecycle.md §5) — tears down the real sampling Task this test
        // deliberately constructed above.
        if let newPane { _ = store.closePane(id: newPane.id) }
    }

    /// `#0359`: `createPane` is a second, independent production path into
    /// `SplitTree`'s `.processStatus` construction branch (menus, the
    /// keyboard-shortcut monitors, and — exercised directly here — the
    /// Command Palette, none of which go through `AppStateStore.splitPane`
    /// at all per `WindowRuntime.createPane`'s own doc comment). Confirms the real
    /// conformer built through *this* path also gets a working `tabLookup`
    /// — a `.followingTab` target resolves (doesn't tombstone) rather than
    /// only `AppStateStorePaneSplitTests`'s XPC-path coverage proving it.
    @Test func dispatchSplitHorizontalProcessStatusFollowsTheSourcePanesTabThroughTheRealLookup() {
        let store = AppStateStore()
        let window = store.windows[0]
        let session = window.selectedSession!
        let source = session.tree.focusedPane
        let sourceTabID = source.activeTabID
        let view = CommandPaletteView(isPresented: .constant(true), store: store)

        view.dispatch(.splitHorizontalProcessStatus)

        let newPane = session.tree.allPanes.first { $0.kind == .processStatus }
        let content = newPane?.content as? ProcessStatusPaneContent
        #expect(content?.target == .followingTab(sourceTabID))
        // No AppKit surface in this headless test, so `foregroundPid` is
        // nil and the tick reports "no selection" — this asserts the tab
        // *lookup* succeeded, not a tombstone from a broken/absent lookup.
        #expect(content?.hasNoSelection == true)
        guard case .running = content?.runState else {
            Issue.record("expected .running (a successful, if empty, lookup), not a tombstone")
            if let newPane { _ = store.closePane(id: newPane.id) }
            return
        }

        // Deterministic cleanup — see the comment above.
        if let newPane { _ = store.closePane(id: newPane.id) }
    }

    @Test func createPaneGitStatusFromARemoteTabUsesTheWindowGate() throws {
        let store = AppStateStore(featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: false))
        let window = store.windows[0]
        let session = try #require(window.selectedSession)
        let server = RemoteServerRef(pin: "aa11bb22", name: "gordon")
        let spec = RemoteTabSpec(server: server, request: .create(workingDirectory: "/srv/repo", command: nil, labels: [:]), channel: FakeRemoteChannel(), clock: TestClock())
        let remote = try #require(session.tree.focusedPane.addRemoteTab(spec))
        #expect(session.tree.focusedPane.activeTabID == remote.id)
        defer { session.tree.allPanes.forEach { $0.content?.tearDown() } }

        // The store's own gate is closed (remote views flag off): the placeholder.
        let closed = try #require(window.createPane(kind: .gitStatus))
        #expect(closed.source == .thisMac)
        #expect((closed.content as? RemoteViewUnavailablePaneContent)?.server == server)

        session.tree.focusedPaneID = try #require(session.tree.allPanes.first { $0.kind == .terminal }).id
        window.remoteViewsGate = { true }
        let open = try #require(window.createPane(kind: .gitStatus))
        #expect(open.source == .server(server))
        let content = try #require(open.content as? GitStatusPaneContent)
        #expect(content.server == server)
        #expect(content.directoryPath == "/srv/repo")
    }

    @Test func createPaneProcessStatusAndSystemMetricsFromARemoteTabUseTheWindowGate() throws {
        let store = AppStateStore(featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: false))
        let window = store.windows[0]
        let session = try #require(window.selectedSession)
        let server = RemoteServerRef(pin: "aa11bb22", name: "gordon")
        let spec = RemoteTabSpec(server: server, request: .create(workingDirectory: "/srv/repo", command: nil, labels: [:]), channel: FakeRemoteChannel(), clock: TestClock())
        let terminal = session.tree.focusedPane
        let remote = try #require(terminal.addRemoteTab(spec))
        #expect(terminal.activeTabID == remote.id)
        defer { session.tree.allPanes.forEach { $0.content?.tearDown() } }

        // The store's own gate is closed: the Process Status placeholder, and
        // System Metrics stays on this Mac.
        let closedProcess = try #require(window.createPane(kind: .processStatus))
        #expect(closedProcess.source == .thisMac)
        #expect((closedProcess.content as? RemoteViewUnavailablePaneContent)?.server == server)
        session.tree.focusedPaneID = terminal.id
        let closedMetrics = try #require(window.createPane(kind: .systemMetrics))
        #expect(closedMetrics.source == .thisMac)
        #expect((closedMetrics.content as? SystemMetricsPaneContent)?.server == nil)

        window.remoteViewsGate = { true }
        session.tree.focusedPaneID = terminal.id
        let openProcess = try #require(window.createPane(kind: .processStatus))
        #expect(openProcess.source == .server(server))
        let process = try #require(openProcess.content as? ProcessStatusPaneContent)
        #expect(process.server == server)
        #expect(process.target == .followingTab(remote.id))
        session.tree.focusedPaneID = terminal.id
        let openMetrics = try #require(window.createPane(kind: .systemMetrics))
        #expect(openMetrics.source == .server(server))
        #expect((openMetrics.content as? SystemMetricsPaneContent)?.server == server)
    }

    @Test func theStoreInstallsItsRemoteViewsGateOnTheWindow() throws {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let pane = PaneRuntime(tabs: [TabRuntime(workingDirectory: NSHomeDirectory(), hostBridgeFactory: .disabled)])
        let session = SessionRuntime(tree: SplitTree(root: .leaf(pane)))
        let store = AppStateStore(sessions: [session], preferences: testDefaults.defaults, featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: true))
        let directory = RemoteServerDirectory(calls: FakeGatewayCalls(), awaitConnected: { .disabled }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults)
        directory.replace(with: [GatewayPairedServer(pin: "aa11", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")])
        store.remoteServerDirectory = directory
        let window = try #require(store.windows.first { $0.sessions.contains { $0 === session } })
        let server = RemoteServerRef(pin: "aa11", name: "gordon")
        let spec = RemoteTabSpec(server: server, request: .create(workingDirectory: "/srv/repo", command: nil, labels: [:]), channel: FakeRemoteChannel(), clock: TestClock())
        _ = try #require(pane.addRemoteTab(spec))
        session.tree.focusedPaneID = pane.id
        defer { session.tree.allPanes.forEach { $0.content?.tearDown() } }

        // No hand-set hook: the store's open gate reaches the menu split.
        #expect(window.remoteViewsGate())
        let made = try #require(window.createPane(kind: .gitStatus))
        #expect(made.source == .server(server))
        #expect((made.content as? GitStatusPaneContent)?.directoryPath == "/srv/repo")

        // The hook reads the store's gate when called, not when installed.
        testDefaults.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(!window.remoteViewsGate())
    }
}
