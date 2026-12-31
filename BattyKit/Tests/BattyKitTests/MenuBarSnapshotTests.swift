// MenuBarSnapshotTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

@MainActor
struct MenuBarSnapshotTests {
    private func snapshot(_ f: RemoteCreateFixture) -> MenuBarSnapshot {
        content(f).snapshot
    }

    private func content(_ f: RemoteCreateFixture) -> MenuBarContent {
        MenuBarContent.make(store: f.store, shortcuts: ShortcutsStore(userDefaults: f.defaults), isDark: true)
    }

    @Test func noWindowGivesDisabledItems() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        f.store.terminateHandler = {}
        f.store.removeWindow(id: f.window.id)
        let made = snapshot(f)
        #expect(!made.hasWindow)
        #expect(!made.hasSession)
        #expect(!made.hasTerminalPane)
        #expect(!made.newItemEnabled)
        #expect(!made.canFocusAdjacentPane)
        #expect(content(f).sessionRows.isEmpty)
        #expect(content(f).tabRows.isEmpty)
        #expect(!made.saveSession.isEnabled)
        #expect(made.closeEnabled, "Close still closes the Project Editor")
    }

    @Test func sessionAndTabRowsCarryIDs() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        f.window.addSession()
        f.window.selectSession(at: 0)
        f.firstPane.addTab()
        let made = snapshot(f)
        let rows = content(f)
        #expect(rows.sessionRows.map(\.id) == f.window.sessions.map(\.id))
        #expect(rows.sessionRows.map(\.title) == f.window.sessions.map(\.title))
        #expect(rows.tabRows.map(\.id) == f.firstPane.tabs.map(\.id))
        #expect(made.hasSeveralTabs)
        #expect(made.focusedTabID == f.firstPane.activeTabID)
        #expect(made.selectedSessionID == f.window.selectedSessionID)
    }

    @Test func hasReminderFollowsTheSelectedSession() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        f.window.addSession()
        f.window.selectSession(at: 0)
        #expect(!snapshot(f).hasReminder)
        try #require(f.store.setReminder(.after(minutes: 5), forSessionID: f.window.sessions[0].id) != nil)
        #expect(snapshot(f).hasReminder)
        f.window.selectSession(at: 1)
        #expect(!snapshot(f).hasReminder)
    }

    @Test func disconnectIsAnAlternateOnlyOnTheCloseKeyWithOption() {
        let optionCommandW = ShortcutAction.disconnectRemoteTab.defaultBinding
        let another = ShortcutBinding(key: "e", modifiers: optionCommandW.modifiers)
        var made = MenuBarSnapshot()
        #expect(made.disconnectItem == .none, "Remote Terminals is off")
        made.remote = MenuBarSnapshot.Remote()
        #expect(made.disconnectItem == .none, "not a remote Tab")
        made.remote?.canDisconnect = true
        made.closeTitle = "Disconnect"
        #expect(made.disconnectItem == .closeAlternate)
        made.bindings = [.closeTab: another]
        #expect(made.disconnectItem == .ownItem, "the close item has another key")
        made.bindings = [.disconnectRemoteTab: another]
        #expect(made.disconnectItem == .ownItem)
        made.bindings = [.disconnectRemoteTab: ShortcutBinding(key: "w", modifiers: ShortcutAction.exitShell.defaultBinding.modifiers)]
        #expect(made.disconnectItem == .ownItem, "\u{21E7}\u{2318}W isn't \u{2325} and the close key")
    }

    /// The key is another action's, so an alternate would show a key that does something else.
    @Test func disconnectWithoutAKeyIsNoSecondItemOfTheSameName() {
        var made = MenuBarSnapshot()
        made.remote = MenuBarSnapshot.Remote()
        made.remote?.canDisconnect = true
        made.closeTitle = "Disconnect"
        for bindings in [[ShortcutAction.disconnectRemoteTab: .unbound], [.endRemoteTerminal: ShortcutAction.disconnectRemoteTab.defaultBinding]] {
            made.bindings = bindings
            #expect(made.uncontestedShortcut(for: .disconnectRemoteTab) == nil)
            #expect(made.disconnectItem == .none)
        }
        made.closeTitle = "Close Tab"
        #expect(made.disconnectItem == .ownItem)
        made.bindings = [.switchSession: ShortcutAction.disconnectRemoteTab.defaultBinding]
        #expect(made.disconnectItem == .closeAlternate, "Disconnect comes before Switch Session")
    }

    @Test func disconnectFollowsTheFocusedTab() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        #expect(snapshot(f).remote?.canDisconnect == false)
        let tab = try await RemoteFinishing.openLive(f, channel: FakeRemoteChannel(), role: .controller)
        #expect(snapshot(f).disconnectItem == .closeAlternate)
        #expect(snapshot(f).closeTitle == "Disconnect")
        #expect(snapshot(f).optionalShortcut(for: .endRemoteTerminal) == nil)
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .ended(exitCode: 0)))
        #expect(snapshot(f).disconnectItem == .none)
    }

    @Test func rowsStopAtNine() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        for _ in 0..<10 { f.window.addSession() }
        #expect(content(f).sessionRows.count == 9)
    }

    @Test func remoteItemsFollowGateServersAndDenied() throws {
        let closed = RemoteCreateFixture(optIn: false)
        defer { closed.tearDown() }
        #expect(snapshot(closed).remote == nil)
        let unpaired = RemoteCreateFixture(servers: [])
        defer { unpaired.tearDown() }
        #expect(snapshot(unpaired).remote == nil)

        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        let both = try #require(snapshot(f).remote)
        #expect(Set(both.servers.map(\.pin)) == ["aa11", "bb22"])
        f.store.remoteServerDirectory.noteCreateRefused(pin: "aa11")
        let one = try #require(snapshot(f).remote)
        #expect(one.servers.map(\.pin) == ["bb22"])
        f.store.remoteServerDirectory.noteCreateRefused(pin: "bb22")
        let none = try #require(snapshot(f).remote, "the remote items stay, disabled")
        #expect(none.servers.isEmpty)
    }

    @Test func keyedServerMatchesTheCreateRule() throws {
        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        f.store.remoteCalls = FakeTargetedGatewayCalls()
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: f.defaults)
        #expect(snapshot(f).remote?.keyedPin == "bb22")
        #expect(snapshot(f).remote?.servers.first?.pin == "bb22")
        #expect(snapshot(f).remote?.defaultPin == "bb22")
        _ = try #require(f.tab(f.store.createRemoteTerminal(on: RemoteServerRef(pin: "aa11", name: "gordon"), in: f.window)))
        #expect(snapshot(f).remote?.keyedPin == "aa11", "the focused remote Tab's server wins")
        _ = f.store.createRemoteTerminal(in: f.window)
        #expect(f.requests.last?.0.pin == "aa11", "the create picks the same server")
    }

    // MARK: - Running Projects (#1133)

    private static func run(_ id: String, _ name: String, state: RunState = .running, terminals: Int = 2) -> RunSummary {
        RunningProjectRowFixtures.run(id, run: "run-\(name)", name: name, icon: RunIcon(symbol: "hammer.fill"), state: state, running: terminals)
    }

    private static func id(_ n: Int) -> String { String(format: "6f1c1d2a-6e43-4c49-9c1b-%012x", n) }

    @Test func nothingNewShowsWithoutARunningProject() async throws {
        let f = MenuBarFixture(projectRuns: true)
        defer { f.tearDown() }
        let before = f.model.snapshot
        #expect(before.remote?.running == [] && before.remote?.hasMoreRunning == false && before.remote?.canDetach == false)
        await f.answerRuns([])
        #expect(snapshot(f.remote) == before)
        // Over, being ended, or without a terminal that runs.
        await f.answerRuns([Self.run(Self.id(1), "A", state: .ended), Self.run(Self.id(2), "B", state: .ending), Self.run(Self.id(3), "C", terminals: 0)])
        #expect(snapshot(f.remote) == before)
        await f.answerRuns([Self.run(Self.id(9), "Site")])
        #expect(snapshot(f.remote) != before)
    }

    @Test func runningProjectsAreListedByName() async throws {
        let f = MenuBarFixture(servers: [RemoteCreateFixture.joe, RemoteCreateFixture.gordon], projectRuns: true)
        defer { f.tearDown() }
        await f.answerRuns([Self.run(Self.id(1), "site 10"), Self.run(Self.id(2), "Web")])
        await f.answerRuns([Self.run(Self.id(2), "Web"), Self.run(Self.id(3), "Site 9")], pin: "bb22")
        let items = try #require(snapshot(f.remote).remote).running
        #expect(items.map { "\($0.name) \($0.isOn)" } == ["Site 9 on joe", "site 10 on gordon", "Web on gordon", "Web on joe"])
        #expect(items.allSatisfy { $0.systemImage == "hammer.fill" && !$0.isOpen } && Set(items.map(\.id)).count == 4)
        // Its last rows stay when a server can't be asked.
        f.calls.answer("runs", pin: "bb22", with: .failure(RunCallProxy.lost))
        _ = await f.store.runningProjects.ask("bb22").value
        #expect(snapshot(f.remote).remote?.running == items)
        // Asked only by the test: making a snapshot asks nothing.
        #expect(f.calls.calls.count == 3)
    }

    @Test func moreThanTwentyEndWithThePicker() async throws {
        let f = MenuBarFixture(projectRuns: true)
        defer { f.tearDown() }
        await f.answerRuns((1...20).map { Self.run(Self.id($0), "P\($0)") })
        #expect(snapshot(f.remote).remote?.running.count == 20 && snapshot(f.remote).remote?.hasMoreRunning == false)
        await f.answerRuns((1...23).map { Self.run(Self.id($0), "P\($0)") })
        #expect(snapshot(f.remote).remote?.running.map(\.name) == (1...20).map { "P\($0)" } && snapshot(f.remote).remote?.hasMoreRunning == true)
    }

    @Test func aNewCountChangesNoMenu() async throws {
        let f = MenuBarFixture(projectRuns: true)
        defer { f.tearDown() }
        await f.answerRuns([Self.run(Self.id(9), "Site", terminals: 1)])
        f.turns.runOne()
        #expect(f.model.snapshot.remote?.running.map(\.name) == ["Site"])
        let makes = f.makes, before = f.model.snapshot
        let flag = MenuChangeFlag()
        withObservationTracking { _ = f.model.snapshot } onChange: { flag.fired = true }
        var more = Self.run(Self.id(9), "Site", terminals: 5)
        more.connected = [RunConnection(controlledBy: .device(name: "MacBook", keyHash: "k"), name: "MacBook", slots: ["a"])]
        await f.answerRuns([more])
        f.turns.runOne()
        #expect(f.makes == makes + 1 && !flag.fired && f.model.snapshot == before)
    }

    /// Batty (Prod): no question, no item, also with a run in the server's terminal list.
    @Test func withTheFlagOffTheMenusAreAsBefore() async throws {
        let f = MenuBarFixture(projectRuns: false)
        defer { f.tearDown() }
        let before = f.model.snapshot
        f.window.sessions[0].run = SessionRun(pin: "aa11", projectID: UUID(), runID: "run")
        f.window.sessions[0].runEnd = .lost
        await f.answerRuns([Self.run(Self.id(9), "Site")])
        #expect(snapshot(f.remote) == before && f.store.runningProjectItems().isEmpty)
        #expect(!f.store.canDetach(f.window.sessions[0]) && !f.store.canEndProject(f.window.sessions[0]) && !f.store.canStartAgain(f.window.sessions[0]))
        f.window.sessions[0].tree.allPanes[0].tabs[0].needsConfirmCloseOverride = true
        f.window.requestRemoveSession(id: f.window.sessions[0].id, endsRemote: true)
        #expect(f.window.pendingCloseRequest?.kind == .session(sessionID: f.window.sessions[0].id))
    }

    /// End Project (#1022) follows Detach Project, and names the server.
    @Test func endProjectIsThereOnlyWithARun() async {
        let f = MenuBarFixture(projectRuns: true)
        defer { f.tearDown() }
        let session = f.window.sessions[0]
        #expect(f.model.snapshot.remote?.endProjectTitle == nil)
        session.run = SessionRun(pin: "aa11", projectID: UUID(), runID: "run")
        f.turns.runOne()
        #expect(f.model.snapshot.remote?.endProjectTitle == "End Project on gordon\u{2026}" && f.model.snapshot.remote?.canDetach == true)
        // It says nothing more about a server that is away, and isn't there when the server doesn't let this Mac end anything.
        for (permissions, isThere) in [([], false), (["observeOthers"], false), (["controlOwn"], true)] as [([String], Bool)] {
            f.calls.answer("device", pin: "aa11", with: .success(.device(DeviceInfo(deviceName: "Mac", keyHash: "me", permissions: permissions))))
            f.calls.answer("terminals", pin: "aa11", with: .success(.terminals([])))
            f.calls.answer("info", pin: "aa11", with: .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: "aa11", capabilities: []))))
            await f.store.remoteTerminalRegistry.refresh(pins: ["aa11"])
            #expect((snapshot(f.remote).remote?.endProjectTitle != nil) == isThere, "\(permissions)")
            #expect(snapshot(f.remote).remote?.canDetach == true)
        }
        // End Project ended it, and the Session stays for its other Tabs.
        session.endedRunID = "run"
        #expect(snapshot(f.remote).remote?.endProjectTitle == nil && snapshot(f.remote).remote?.canDetach == false)
        session.endedRunID = "older"
        #expect(snapshot(f.remote).remote?.endProjectTitle != nil)
        f.store.remoteServerDirectory.replace(with: [])
        #expect(snapshot(f.remote).remote == nil && !f.store.canEndProject(session))
    }

    /// An item chosen in an open menu acts on the Session it was shown for, or on nothing.
    @Test func endProjectActsOnTheSessionItWasShownFor() async throws {
        let f = MenuBarFixture(projectRuns: true)
        defer { f.tearDown() }
        let commands = BattyCommands(model: f.model, store: f.store)
        let first = f.window.sessions[0], second = f.window.addSession()
        let ids = [UUID(), UUID()]
        for (session, id) in zip([first, second], ids) { session.run = SessionRun(pin: "aa11", projectID: id, runID: id.uuidString) }
        f.window.setSelectedSession(id: first.id)
        f.menus.begin(f.menus.main)
        f.window.setSelectedSession(id: second.id)
        commands.endProject(shownFor: first.id, in: f.window, event: nil)
        #expect(f.store.pendingProjectEnds.isEmpty)
        f.menus.end(f.menus.main)
        commands.endProject(shownFor: second.id, in: f.window, event: nil)
        #expect(f.store.pendingProjectEnds.values.map(\.key.projectID) == [ids[1]])
        f.store.cancelProjectEnd(id: try #require(f.store.pendingProjectEnds.keys.first))
        await awaitTaskBounded(f.store.projectEndTask)
        #expect(f.window.sessions.count == 2 && !f.calls.calls.contains { $0.kind == "runEnd" })
    }

    /// Start Project Again (#1135) is where Detach Project was, once the server said why.
    @Test func startAgainIsThereOnlyWhenItIsOver() {
        let f = MenuBarFixture(projectRuns: true)
        defer { f.tearDown() }
        let session = f.window.sessions[0]
        func shows() -> (start: Bool?, detach: Bool?) {
            f.turns.runOne()
            let remote = f.model.snapshot.remote
            return (remote?.canStartAgain, remote?.canDetach)
        }
        #expect(shows() == (false, false))
        session.run = SessionRun(pin: "aa11", projectID: UUID(), runID: "run")
        #expect(shows() == (false, true))
        for (end, isThere) in [(RemoteProjectEnd.lost, true), (.ended, false), (.startedAgain, false)] {
            session.runEnd = end
            #expect(shows() == (isThere, false), "\(end)")
        }
        // Started again elsewhere, perhaps by this Session's own start, whose answer was lost.
        f.store.unclearStartsAgain[session.id] = "older"
        #expect(shows().start == false)
        f.store.unclearStartsAgain[session.id] = "run"
        #expect(shows().start == true)
        f.store.unclearStartsAgain = [:]
        session.runEnd = .lost
        #expect(f.store.canStartAgain(session))
        f.store.remoteServerDirectory.replace(with: [])
        #expect(!f.store.canStartAgain(session))
    }

    /// An item chosen in an open menu acts on the Session it was shown for, or on nothing.
    @Test func startAgainActsOnTheSessionItWasShownFor() async throws {
        let f = MenuBarFixture(projectRuns: true)
        defer { f.tearDown() }
        let commands = BattyCommands(model: f.model, store: f.store)
        let first = f.window.sessions[0], second = f.window.addSession()
        for session in [first, second] {
            session.run = SessionRun(pin: "aa11", projectID: UUID(), runID: "run")
            session.runEnd = .lost
        }
        f.window.setSelectedSession(id: second.id)
        commands.startProjectAgain(shownFor: first.id, in: f.window, event: nil)
        #expect(f.store.pendingStartsAgain.isEmpty)
        commands.startProjectAgain(shownFor: second.id, in: f.window, event: nil)
        #expect(f.store.pendingStartsAgain.values.map(\.sessionID) == [second.id])
        f.store.cancelStartAgain(id: try #require(f.store.pendingStartsAgain.keys.first))
        await awaitTaskBounded(f.store.startAgainTask)
        #expect(!f.calls.calls.contains { $0.kind == "runStart" })
    }

    /// The menus follow the Session, not only the servers.
    @Test func detachFollowsTheSelectedSession() {
        let f = MenuBarFixture(projectRuns: true)
        defer { f.tearDown() }
        let first = f.window.sessions[0]
        first.run = SessionRun(pin: "aa11", projectID: UUID(), runID: "run")
        f.turns.runOne()
        #expect(f.model.snapshot.remote?.canDetach == true)
        f.window.addSession()
        f.turns.runOne()
        #expect(f.model.snapshot.remote?.canDetach == false)
        f.window.setSelectedSession(id: first.id)
        first.forgetRun()
        f.turns.runOne()
        #expect(f.model.snapshot.remote?.canDetach == false)
    }
}
