// ProgramSplitTests.swift

@testable import BattyHostTestSupport
@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import GhosttyTerminal
import Testing

/// `pane split` in a remote terminal: its new terminal gets a Pane as a local one does, with the focus
/// that a local one gets. Each fact that this rests on comes from the server's list. Without any one
/// of them the terminal opens as any other (`ProgramShowTests`).
@MainActor
struct ProgramSplitTests {
    private typealias F = ProgramShowFixture

    static func pane(_ id: String = "theirs", kind: String? = "command", _ change: (inout TerminalInfo) -> Void = { _ in }) -> TerminalInfo {
        var info = F.terminal(id, command: "make", parent: "asking")
        info.labels = kind.map { ["batty.pane": $0] } ?? [:]
        change(&info)
        return info
    }

    private static let right: [String: ChannelJSON] = ["placement": .string("right")]

    private func fixture(_ terminals: TerminalInfo...) -> F {
        let f = F()
        f.serve(terminals)
        return f
    }

    @Test(arguments: ["right", "down"])
    func aNewPaneOpensAtOnce(placement: String) async throws {
        let f = fixture(Self.pane())
        let tree = f.session.tree, asking = f.pane
        tree.focusedPaneID = asking.id
        asking.activeTabID = f.tab.id
        let bells = f.store.bellFeed.entries.count
        try await f.ask(["placement": .string(placement)])

        #expect(f.tab.remote?.notice == nil)
        #expect(f.statuses == [.ok])
        let opened = try #require(f.opened.first)
        #expect(f.opened.count == 1)
        #expect(try f.shown().tabID == opened.id)
        #expect(try f.shown().role == "controller")
        #expect(try f.shown().state == "opened")
        guard case .split(_, let direction, _, _, _) = tree.root else { throw CancellationError() }
        #expect(direction == (placement == "right" ? .horizontal : .vertical))
        let pane = try #require(tree.allPanes.first { $0.id != asking.id })
        #expect(pane.tabs.map(\.id) == [opened.id])
        let record = try #require(opened.remoteBridge?.persistedRecord)
        #expect(record.terminalID == "theirs" && record.role == .controller && record.agreedToControl)
        // As with a local split: the Session in front stays, and this one's focus goes along.
        #expect(tree.focusedPaneID == pane.id)
        #expect(f.store.windows[0].selectedSessionID == f.front.id)
        #expect(f.store.bellFeed.entries.count == bells)
        #expect(f.lookups == 1)
    }

    @Test func theFocusStaysWhenAnotherPaneHasIt() async throws {
        let f = fixture(Self.pane(), Self.pane("second"))
        let tree = f.session.tree
        try await f.ask(Self.right)
        let first = try #require(tree.allPanes.first { $0.id != f.pane.id })
        tree.focusedPaneID = first.id
        try await f.ask(Self.right.merging(["ids": F.ids("second")]) { $1 })
        #expect(tree.allPanes.count == 3)
        #expect(tree.focusedPaneID == first.id)
    }

    /// As a local Pane of a `--command` does, which keeps the output to read. A shell's closes.
    @Test func onlyACommandsPaneStaysAfterItsEnd() async throws {
        let f = fixture(Self.pane(), Self.pane("shell", kind: "shell"))
        try await f.ask(Self.right)
        try await f.ask(Self.right.merging(["ids": F.ids("shell")]) { $1 })
        let tabs = Dictionary(uniqueKeysWithValues: f.opened.map { ($0.remote?.terminalID ?? "", $0) })
        let command = try #require(tabs["theirs"]), shell = try #require(tabs["shell"])
        func holds(_ tab: TabRuntime) -> Bool { tab.terminal.renderedConfig.contains("wait-after-command = true") }
        #expect(holds(command) && command.holdsAfterExit)
        #expect(!holds(shell) && !shell.holdsAfterExit)
        #expect(!holds(f.tab))
    }

    /// Closing such a Pane in the app leaves its command running and asks nothing, also when nobody
    /// else uses the terminal (#1331). `pane close` in the remote terminal is what ends it.
    @Test(arguments: ["tab", "others", "session"])
    func closingItKeepsItsCommandRunning(way: String) async throws {
        let data = FakeRemoteData.inFront("make"), channel = FakeRemoteChannel()
        let f = F(data: data)
        f.serve([Self.pane()])
        f.store.belfryClientName = "belfry"
        f.store.remoteTerminalRegistry = f.store.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: nil)
        f.store.remoteServerDirectory.replace(with: [GatewayPairedServer(
            pin: F.server.pin, name: F.server.name, pairedAt: F.created, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil)])
        f.store.remoteTabSpecFactory = { [clock = f.clock] in RemoteTabSpec(server: $0, request: $1, channel: channel, clock: clock) }
        let listed = Self.pane { $0.creator = .device(name: "This Mac", keyHash: RemoteTerminalBridgeFixtures.ackKeyHash) }
        channel.reply {
            switch $0 {
            case .terminals: .success(.terminals([listed]))
            case .info: .success(.info(ServerInfo(name: "cameron", serverVersion: "1", keyHash: F.server.pin,
                                                  capabilities: [ServerCapability.streamIfUncontrolled])))
            default: .success(.done)
            }
        }
        try await f.ask(Self.right)
        let opened = try #require(f.opened.first), bridge = try #require(opened.remoteBridge)
        bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        let stream = try #require(await channel.opens.next())
        await bridge.pendingAttach?.value
        stream.events(.frame(.replayEnd))
        opened.remote?.apply(bridge.snapshot)
        try #require(opened.remote?.connection == .live(.controller))
        f.serve([Self.pane {
            $0.controller = "This Mac"
            $0.controlledBy = .device(name: "This Mac", keyHash: F.myKey)
        }])
        await f.store.remoteTerminalRegistry.refresh(pins: [F.server.pin])
        try #require(f.store.remoteTerminalRegistry.known(pin: F.server.pin, terminalID: "theirs") != nil)
        #expect(f.store.closeEffect(of: opened) == .disconnects)

        let window = f.store.windows[0]
        switch way {
        case "tab":
            window.requestCloseTab(id: opened.id)
            await f.store.remoteClosesInFlight[opened.id]?.task?.value
        case "others":
            let pane = try #require(f.session.tree.allPanes.first { $0.id != f.pane.id })
            let kept = TabRuntime(hostBridgeFactory: .disabled)
            pane.tabs.append(kept)
            window.requestCloseOtherTabs(paneID: pane.id, keepingTabID: kept.id)
        default:
            window.requestRemoveSession(id: f.session.id, endsRemote: true)
        }
        for group in window.closesSeveral { await group.task?.value }
        #expect(window.pendingCloseRequest == nil)
        #expect(!f.store.remoteTabs().contains { $0 === opened }, "it closed")
        #expect(bridge.serverEnd == nil)
        #expect(!(channel.calls.buffered + f.calls.received.buffered).contains(where: RemoteFinishing.isTerminate))
        #expect(data.subscribes.isEmpty, "nor was it asked what runs")
    }

    // MARK: - Beside another Pane

    /// The asking terminal's first Pane, `theirs`.
    private func opened(_ f: F) async throws -> PaneRuntime {
        try await f.ask(Self.right)
        let pane = try #require(f.session.tree.allPanes.first { $0.id != f.pane.id })
        f.forgetAnswers()
        return pane
    }

    @Test func itSplitsAPaneThatThisTerminalOpened() async throws {
        for byTerminal in [true, false] {
            let f = fixture(Self.pane(), Self.pane("second"), Self.pane("third"))
            let first = try await opened(f)
            f.session.tree.focusedPaneID = first.id
            let id = byTerminal ? "theirs" : first.id.uuidString
            try await f.ask(["ids": F.ids("second"), "placement": .string("down"), "pane": F.ids(id)])
            #expect(f.statuses == [.ok])
            let panes = f.session.tree.allPanes
            #expect(panes.map { $0.tabs.last?.remote?.terminalID } == [nil, "theirs", "second"], "beside the one it named")
            #expect(f.session.tree.focusedPaneID == panes[2].id, "from the server's own Pane, as locally")
            try f.send(F.request(for: .tabNew, ["ids": F.ids("third"), "pane": F.ids(id)]))
            await f.lookedUp()
            #expect(first.tabs.map { $0.remote?.terminalID } == ["theirs", "third"] && first.activeTab?.remote?.terminalID == "third")
        }
    }

    /// One that somebody controlled before opens by the other path.
    @Test func aShownTerminalOpensBesideThatPaneToo() async throws {
        let f = fixture(Self.pane(), Self.pane("second") { $0.lastControlledAt = F.created })
        let first = try await opened(f)
        try await f.ask(["ids": F.ids("second"), "placement": .string("down"), "pane": F.ids("theirs")])
        #expect(f.statuses == [.ok] && f.session.tree.allPanes.map(\.id).prefix(2) == [f.pane.id, first.id])
        #expect(f.session.tree.allPanes.last?.activeTab?.remote?.terminalID == "second")
    }

    @Test func itsOwnPaneMayBeNamed() async throws {
        for byTerminal in [true, false] {
            let f = fixture(Self.pane())
            try await f.ask(Self.right.merging(["pane": F.ids(byTerminal ? "asking" : f.pane.id.uuidString)]) { $1 })
            #expect(f.statuses == [.ok] && f.session.tree.allPanes.count == 2)
        }
    }

    @Test func aPaneOfTheUserIsInvalid() async throws {
        let f = fixture(Self.pane())
        let tab = TabRuntime(hostBridgeFactory: .disabled, remote: RemoteTabSpec(
            server: F.server, request: .attach(terminalID: "users", role: .controller), channel: FakeRemoteChannel(), clock: f.clock))
        let users = try #require(f.session.tree.splitPane(id: f.pane.id, direction: .horizontal, tabs: [tab], isSessionSelected: false))
        for id in ["users", users.id.uuidString, f.front.tree.allPanes[0].id.uuidString, UUID().uuidString, "nobody"] {
            for verb in [ChannelVerb.terminalShow, .tabNew] {
                try f.send(F.request(for: verb, ["pane": F.ids(id)]))
                #expect(f.answers.last?.status == .invalid && f.answers.last?.field == "pane")
            }
        }
        #expect(f.lookups == 0 && f.opened.map(\.id) == [tab.id])
    }

    /// The user closes it while the server is asked.
    @Test func aPaneThatGoesMeanwhileOpensNothing() async throws {
        let f = fixture(Self.pane(), Self.pane("second"))
        let first = try await opened(f)
        try f.send(["ids": F.ids("second"), "placement": .string("right"), "pane": F.ids("theirs")])
        #expect(f.store.closePane(id: first.id) != .unknownPane)
        await f.lookedUp()
        #expect(f.statuses == [.failed] && f.answers[0].message == "that Pane is no longer there")
        f.expectNothingOpened()
    }

    // MARK: - What it rests on

    nonisolated enum Lack: CaseIterable {
        case anotherParent, noParent, noLabel, controlled, controlledByName, controlledBefore, controlledBeforeByName
        case observeOnly, asTab, agents

        /// Somebody else controls it, or the program asked for no more.
        var isOnlyWatched: Bool { [.controlled, .controlledByName, .observeOnly, .agents].contains(self) }
    }

    @Test(arguments: Lack.allCases)
    func withoutAnyOneOfThemItOpensWithoutTheFocus(lack: Lack) async throws {
        var args = Self.right
        let pane = Self.pane { info in
            switch lack {
            case .anotherParent: info.parent = "another"
            case .noParent: info.parent = nil
            case .noLabel: info.labels = [:]
            case .controlled: info.controller = "This Mac"
            case .controlledByName: info.controlledBy = .device(name: "This Mac", keyHash: F.myKey)
            case .controlledBefore: info.lastControlledAt = F.created
            case .controlledBeforeByName: info.lastControlledBy = .device(name: "This Mac", keyHash: F.myKey)
            case .observeOnly: args["mode"] = .string("observe")
            case .asTab: args["placement"] = .string("tab")
            case .agents: info.labels.merge(["batty.name": "review", "batty.agent": "claude"]) { $1 }
            }
        }
        let f = fixture(pane)
        f.session.tree.focusedPaneID = f.pane.id
        let active = f.pane.activeTabID
        try await f.ask(args)
        #expect(f.tab.remote?.notice == nil && f.statuses == [.ok])
        #expect(f.opened.count == 1 && f.lookups == 2)
        #expect(f.session.tree.focusedPaneID == f.pane.id && f.pane.activeTabID == active)
        let role: TerminalRole = lack.isOnlyWatched ? .observer : .controller
        #expect(try f.shown().role == role.rawValue)
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.role == role)
    }

    @Test func severalTerminalsOpenWithoutTheFocus() async throws {
        let f = fixture(Self.pane(), Self.pane("second"))
        f.session.tree.focusedPaneID = f.pane.id
        try await f.ask(Self.right.merging(["ids": F.ids("theirs", "second")]) { $1 })
        #expect(f.statuses == [.ok] && f.opened.count == 2)
        #expect(f.session.tree.focusedPaneID == f.pane.id)
    }

    /// Its command waits for somebody who can type there. Here the user never could, so the program is
    /// told instead, and `batty` ends the terminal.
    @Test(arguments: [false, true])
    func oneThatThisMacCouldOnlyEverWatchIsRefused(anotherMacs: Bool) async throws {
        let f = F()
        let pane = Self.pane { if anotherMacs { $0.creator = .device(name: "Other", keyHash: "dd44") } }
        f.serve([pane], permissions: anotherMacs ? ["controlOwn", "observeOthers"] : ["observeOthers"])
        let why = anotherMacs
            ? "another Mac opened this terminal, so the user could only watch a new one from it, and it would never start"
            : "that Mac may only watch terminals on this server, so nobody could start it there"
        for request in [try F.request(Self.right), try F.tabRequest()] {
            try f.send(request)
            await f.lookedUp()
            #expect(f.answers.last?.message == why)
        }
        #expect(f.statuses == [.failed, .failed])
        #expect(f.tab.remote?.notice == nil)
        f.expectNothingOpened()
    }

    /// The command runs there by now, so it is only shown.
    @Test func anotherMacsThatIsControlledOpensToWatch() async throws {
        let f = fixture(Self.pane {
            $0.creator = .device(name: "Other", keyHash: "dd44")
            $0.controller = "Other"
        })
        try await f.ask(Self.right)
        #expect(f.statuses == [.ok])
        #expect(try f.shown().role == "observer")
    }

    /// In the place and with the focus of any split. Take Control there signs in, and the command starts.
    @Test func aSplitThatNeedsASignInOpensToWatch() async throws {
        let f = fixture(Self.pane())
        f.requireSignIn()
        f.session.tree.focusedPaneID = f.pane.id
        f.pane.activeTabID = f.tab.id
        try await f.ask(Self.right)
        #expect(f.tab.remote?.notice == nil && f.store.remoteSignInTask == nil)
        #expect(try f.shown().role == "observer")
        let record = try #require(f.opened.first?.remoteBridge?.persistedRecord)
        #expect(record.role == .observer && record.agreedToControl)
        #expect(f.opened.first?.holdsAfterExit == true)
        #expect(f.session.tree.allPanes.count == 2 && f.session.tree.focusedPaneID != f.pane.id)
    }

    @Test func oneThatHasEndedOrIsUnknownOrTheServersOwnIsNotShown() async throws {
        let ended = fixture(Self.pane { $0.state = .exited(code: 0) })
        try await ended.ask(Self.right)
        let local = fixture(Self.pane { $0.creator = .local(client: "belfry") })
        try await local.ask(Self.right)
        let missing = fixture()
        try await missing.ask(Self.right)
        for f in [ended, local, missing] {
            #expect(f.tab.remote?.notice == nil && f.answers.count == 1)
            #expect(f.answers.first?.status == .failed)
            f.expectNothingOpened()
        }
    }

    @Test func neverRefusesIt() async throws {
        let f = fixture(Self.pane())
        try f.send(Self.right, policy: .never)
        #expect(f.statuses == [.off])
        #expect(f.lookups == 0)
        f.expectNothingOpened()
    }

    /// The Tab lost control while the server was asked.
    @Test func aTabThatOnlyWatchesOpensNothing() async throws {
        let f = fixture(Self.pane())
        try f.send(Self.right)
        f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: .live(.observer)))
        await f.lookedUp()
        f.expectNothingOpened()
        #expect(f.answers.isEmpty && f.tab.remote?.notice == nil)
    }

    // MARK: - Beside other requests

    @Test func aWithdrawnRequestOpensNothing() async throws {
        let f = fixture(Self.pane())
        let cancelled = try f.send(Self.right)
        f.store.cancelProgramRequest(id: cancelled, from: f.tab.id)
        await f.lookedUp()
        try f.send(Self.right)
        f.offers.withdraw()
        await f.lookedUp()
        #expect(f.answers.isEmpty)
        try f.send(Self.right)
        f.offers.turnOff()
        await f.lookedUp()
        #expect(f.statuses == [.off])
        f.expectNothingOpened()
    }

    @Test func onlySoManyAreLookedUpAtOnce() async throws {
        let f = fixture(Self.pane())
        for _ in 0..<RemoteRequestOffers.splitLimit { try f.send(Self.right) }
        #expect(f.answers.isEmpty)
        try f.send(Self.right)
        #expect(f.statuses == [.busy])
        #expect(f.tab.remote?.notice == nil)
        f.offers.withdraw()
        await f.lookedUp()
        f.expectNothingOpened()
        // Their places are free again.
        try await f.ask(Self.right)
        #expect(f.statuses == [.busy, .ok])
    }

    /// Belfry allows fewer; this holds for a server that lets through more.
    @Test func aFloodIsRefusedWithTheReason() async throws {
        let limit = AppStateStore.programSplitLimit
        let f = F()
        f.serve((0...limit + 1).map { Self.pane("p\($0)") })
        for index in 0..<limit { try await f.ask(Self.right.merging(["ids": F.ids("p\(index)")]) { $1 }) }
        #expect(f.statuses == Array(repeating: .ok, count: limit))
        _ = await f.clock.advance(by: .seconds(15))
        try await f.ask(Self.right.merging(["ids": F.ids("p\(limit)")]) { $1 })
        #expect(f.answers.last?.status == .failed)
        #expect(f.answers.last?.message == "too many new Panes and Tabs from this server; try again in 45 s")
        #expect(f.opened.count == limit && f.tab.remote?.notice == nil)
        _ = await f.clock.advance(by: .seconds(45))
        try await f.ask(Self.right.merging(["ids": F.ids("p\(limit + 1)")]) { $1 })
        #expect(f.answers.last?.status == .ok)
    }
}
