// RunSessionActionTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// What the Tabs of a Session on a running Project do (#1023).
@MainActor
struct RunSessionActionTests {
    private typealias Fixtures = RunningProjectFixtures
    private nonisolated static let grid = RemoteTerminalBridgeFixtures.grid
    private nonisolated static let otherKey = RunMemberControlFixtures.otherKey

    private struct Unexpected: Error {}

    // MARK: - A server that is scripted

    private nonisolated static func info(_ id: String, _ description: String? = nil, state: TerminalState = .running, labels: [String: String] = [:], creatorKey: String = RunMemberControlFixtures.myKey) -> TerminalInfo {
        TerminalInfo(id: id, title: "zsh", workingDirectory: "/Users/someone/Developer/Batty", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
                     state: state, creator: .device(name: "Mac", keyHash: creatorKey), client: "batty", labels: labels, description: description)
    }

    /// A stored Project on gordon, and the Session on its run "run".
    @MainActor
    private final class World {
        let f: RemoteProjectFixture
        let calls = FakeTargetedGatewayCalls()
        private(set) var channels: [String: FakeRemoteChannel] = [:]
        private(set) var lastSpec: RemoteTabSpec?
        var store: AppStateStore { f.store }
        var id: UUID { f.project.id }
        var projectLabel: String { id.uuidString.lowercased() }

        init(_ tabs: [ProjectTab] = [ProjectTab(title: "build", startupCommand: "make")], servers: [GatewayPairedServer] = [RemoteProjectFixture.gordon]) throws {
            f = try RemoteProjectFixture(panes: [.terminal(tabs: tabs)], servers: servers)
            var project = f.project
            project.layout.root = .pane(.terminal(tabs: tabs))
            try store.projectStore.upsert(project)
            store.remoteCalls = calls
            store.remoteTerminalRegistry = store.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: nil)
            let make = store.remoteTabSpecFactory
            store.remoteTabSpecFactory = { [unowned self] server, request in
                let spec = make(server, request)
                if case .runMember(let id) = request { channels[id] = spec.channel as? FakeRemoteChannel }
                return spec
            }
        }

        func attach(_ slots: [RunSlot], _ terminals: [TerminalInfo], arrangement: RunArrangement? = nil) throws -> SessionRuntime {
            var run = Fixtures.run(slots)
            run.arrangement = arrangement?.encoded()
            guard case .opened(let session, _) = try store.attachSession(id: id, pin: "aa11", run: run, terminals: terminals, folders: [f.localRoot.path: .missing], onServer: f.remote) else { throw Unexpected() }
            return session
        }

        /// The server's answer about the run from now on.
        func serve(_ slots: [RunSlot], id: String = "run", state: RunState = .running) {
            var run = Fixtures.run(slots, state: state)
            run.id = id
            calls.answer("run", pin: "aa11", with: .success(.run(run)))
        }

        func removals() async -> [String] {
            await store.runPlaceTask?.value
            return calls.calls.compactMap { if case .runRemoveSlot(_, _, let slot) = $0 { slot } else { nil } }
        }

        /// What was removed and forgotten once a Tab closed, in order.
        func cleaned() async -> [String] {
            await store.runPlaceTask?.value
            return calls.calls.compactMap { call in
                switch call {
                case .runRemoveSlot(_, _, let slot): "place \(slot)"
                case .forget(_, let id): "record \(id)"
                default: nil
                }
            }
        }

        /// A Tab of the run, live on its server.
        func live(_ tab: TabRuntime, role: TerminalRole = .controller, _ info: TerminalInfo, permissions: [String] = ["controlOwn", "controlOthers"]) async throws -> FakeRemoteChannel.Open {
            let channel = try #require(channels[info.id])
            let serving = RemoteTerminalBridgeFixtures.serving([info], capabilities: RemoteTerminalBridgeFixtures.offered)
            channel.reply { call in
                if case .device = call { return .success(.device(RunMemberControlFixtures.device(permissions))) }
                return serving(call)
            }
            tab.remoteBridge?.handleResize(RunSessionActionTests.grid)
            let open = try #require(await channel.opens.next())
            await tab.remoteBridge?.pendingAttach?.value
            #expect(open.role == role)
            open.replay("$ ")
            return open
        }

        func tearDown() {
            for window in store.windows { window.tearDownAllPaneContent() }
            f.tearDown()
        }
    }

    private func tabs(_ session: SessionRuntime) -> [TabRuntime] {
        session.tree.allPanes.filter { $0.kind == .terminal }.flatMap(\.tabs)
    }

    // MARK: - New Tabs

    @Test func commandTSplitAndDuplicateJoinTheRun() throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach([Fixtures.running("a")], [Self.info("t-a", "build")])
        let window = try w.f.window(of: session)
        let first = tabs(session)[0]
        var slots: [String] = []
        func check(_ tab: TabRuntime?) throws {
            let tab = try #require(tab)
            guard case .create(_, let command, let labels, let tags, _)? = w.f.requests.last?.1 else { throw Unexpected() }
            let slot = try #require(labels[ProjectRuns.slotLabel])
            #expect(labels == ["batty.project": w.projectLabel, "belfry.run": "run", "belfry.slot": slot])
            #expect(command == nil && tags == BelfryTerminalTags.project(named: "Batty"))
            #expect(tab.runSlot == slot && UUID(uuidString: slot) != nil && !slots.contains(slot))
            #expect(tab.projectStartupCommand == nil && tab.isAddedToRun)
            slots.append(slot)
        }
        try check(w.store.newTabFollowingHome(in: window))
        w.store.splitFollowingHome(in: window, direction: .horizontal)
        try check(session.tree.focusedPane.activeTab)
        w.store.splitFollowingHome(in: window, direction: .vertical)
        try check(session.tree.focusedPane.activeTab)
        w.store.duplicateRemoteTab(tabID: first.id)
        try check(session.tree.focusedPane.activeTab)
        #expect(w.store.addTabFromTabBarPlus(paneID: session.tree.allPanes[0].id, optionHeld: false) == nil)
        try check(session.tree.allPanes[0].activeTab)
        #expect(slots.count == 5)
    }

    @Test func aTabOnAnotherServerDoesNotJoin() throws {
        let w = try World(servers: [RemoteProjectFixture.gordon, RemoteCreateFixture.joe])
        defer { w.tearDown() }
        let session = try w.attach([Fixtures.running("a")], [Self.info("t-a", "build")])
        let window = try w.f.window(of: session)
        _ = w.store.createRemoteTerminal(on: RemoteServerRef(pin: "bb22", name: "joe"), in: window)
        #expect(w.f.requests.last?.0.pin == "bb22" && w.f.lastCreate?.labels == [:])
        #expect(session.tree.focusedPane.activeTab?.runSlot == nil)
        let local = try #require(w.store.newLocalTab(in: window))
        #expect(!local.isRemote && local.runSlot == nil)
        // The same for a Session of the Project that shows no run.
        session.run = nil
        _ = w.store.newTabFollowingHome(in: window)
        #expect(w.f.lastCreate?.labels == ["batty.project": w.projectLabel])
    }

    // MARK: - Ended Tabs

    private enum How: CaseIterable { case closeTab, closePane, forget }

    @Test func closingAnEndedTabRemovesItsPlace() async throws {
        for how in How.allCases {
            let w = try World()
            defer { w.tearDown() }
            var ended = Fixtures.running("a")
            ended.state = .exited
            let session = try w.attach([ended, Fixtures.running("b")], [Self.info("t-a", state: .exited(code: 1)), Self.info("t-b")],
                                       arrangement: RunArrangement(root: Fixtures.split(.horizontal, [Fixtures.terminals("a"), Fixtures.terminals("b")])))
            w.serve([ended, Fixtures.running("b")])
            let tab = tabs(session)[0]
            let channel = try #require(w.channels["t-a"])
            channel.reply { call in
                switch call {
                case .device: .success(.device(RunMemberControlFixtures.device(["controlOwn"])))
                case .terminals: .success(.terminals([Self.info("t-a", state: .exited(code: 1))]))
                default: .success(.done)
                }
            }
            tab.remoteBridge?.handleResize(Self.grid)
            await tab.remoteBridge?.pendingAttach?.value
            #expect(tab.remoteBridge?.snapshot.connection == .ended(exitCode: 1))
            switch how {
            case .closeTab: w.store.closeTab(id: tab.id)
            case .closePane: _ = w.store.closePane(id: session.tree.allPanes[0].id)
            case .forget: w.store.closeTabUnrecorded(id: tab.id)
            }
            #expect(tabs(session).count == 1)
            #expect(await w.removals() == ["a"], "\(how)")
        }
    }

    /// A Tab that this Mac controls closes by itself when its program exits.
    @Test func aTabThatClosesByItselfUnseenKeepsItsPlace() async throws {
        for onScreen in [true, false] {
            let w = try World()
            defer { w.tearDown() }
            let session = try w.attach([Fixtures.running("a"), Fixtures.running("b")], [Self.info("t-a"), Self.info("t-b")])
            let tab = tabs(session)[0]
            let bridge = try #require(tab.remoteBridge)
            let open = try await w.live(tab, Self.info("t-a"))
            bridge.setOnScreen(onScreen)
            open.events(.frame(.exited(code: 1, runtimeMilliseconds: 9)))
            var ended = Fixtures.running("a")
            ended.state = .exited
            w.serve([ended, Fixtures.running("b")])
            w.store.closeTab(id: tab.id)
            bridge.close()
            // The record has the last output, for the next Open, and says whose the place is until that is gone.
            #expect(await w.cleaned() == (onScreen ? ["place a", "record t-a"] : []))
            #expect(bridge.closeForget == nil)
        }
    }

    /// Closing the last Pane closes the Session too, and is still the user's act on the Tab.
    @Test func closingTheLastPaneIsDoneWithItsEndedTab() async throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach([Fixtures.running("a")], [Self.info("t-a")])
        try w.f.window(of: session).addSession()
        let tab = tabs(session)[0]
        let bridge = try #require(tab.remoteBridge)
        let open = try await w.live(tab, Self.info("t-a"))
        await bridge.pendingControlLookup?.value
        bridge.setOnScreen(true)
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        var ended = Fixtures.running("a")
        ended.state = .exited
        w.serve([ended], state: .ended)
        _ = w.store.closePane(id: session.tree.allPanes[0].id)
        bridge.close()
        #expect(await w.cleaned() == ["place a", "record t-a"])
        #expect(bridge.closeForget == nil)
    }

    @Test func endingATabRemovesItsPlaceAlsoBehindAnother() async throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach([Fixtures.running("a"), Fixtures.running("b")], [Self.info("t-a"), Self.info("t-b")])
        let tab = tabs(session)[0]
        let open = try await w.live(tab, Self.info("t-a"))
        tab.remoteBridge?.setOnScreen(false)
        guard case .success = await w.store.endRemoteTerminal(tabID: tab.id) else { throw Unexpected() }
        open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
        var ended = Fixtures.running("a")
        ended.state = .exited
        w.serve([ended, Fixtures.running("b")])
        w.store.closeTab(id: tab.id)
        #expect(await w.removals() == ["a"])
    }

    /// The server answers before the program is gone, and the Tab closes at once.
    @Test func endingItWithTheCLIRemovesItsPlaceOnceItHasExited() async throws {
        let w = try World()
        defer { w.tearDown() }
        let clock = TestClock()
        w.store.remoteForgetClock = clock
        let session = try w.attach([Fixtures.running("a"), Fixtures.running("b")], [Self.info("t-a"), Self.info("t-b")])
        let tab = tabs(session)[0]
        _ = try await w.live(tab, Self.info("t-a"))
        tab.remoteBridge?.setOnScreen(false)
        w.serve([Fixtures.running("a"), Fixtures.running("b")])
        w.calls.answer("terminals", pin: "aa11", with: .success(.terminals([Self.info("t-a"), Self.info("t-b")])))
        let answer = Task { await w.store.remoteTerminateForCLI(RemoteTerminateRequest(terminalID: "t-a")) }
        #expect(await clock.waitForSleepers(1))
        #expect(tabs(session).count == 1)
        #expect(!w.calls.calls.contains { $0.kind == "forget" }, "its place is found by its record")
        var ended = Fixtures.running("a")
        ended.state = .exited
        w.serve([ended, Fixtures.running("b")])
        await clock.advance(by: AppStateStore.remoteForgetRetryInterval)
        _ = try await answer.value.get()
        #expect(await w.cleaned() == ["place a", "record t-a"])
    }

    enum Closing: CaseIterable { case shortcut, cli, pane, otherTabs }

    /// It had ended before this Mac opened the Project. The user closes its Tab, looked at or not.
    @Test(arguments: Closing.allCases, [false, true])
    func closingATabThatHadEndedBeforeTheOpenRemovesItsPlace(by closing: Closing, wasShown: Bool) async throws {
        let w = try World()
        defer { w.tearDown() }
        var ended = Fixtures.running("a")
        ended.state = .exited
        let slots = [ended, Fixtures.running("b"), Fixtures.running("c")]
        let info = Self.info("t-a", state: .exited(code: 7))
        let session = try w.attach(slots, [info, Self.info("t-b"), Self.info("t-c")],
                                   arrangement: RunArrangement(root: Fixtures.split(.horizontal, [closing == .pane ? Fixtures.terminals("a") : Fixtures.terminals("a", "c"), Fixtures.terminals("b")])))
        w.serve(slots)
        let pane = session.tree.allPanes[0]
        let tab = pane.tabs[0]
        if wasShown {
            let serving = RemoteTerminalBridgeFixtures.serving([info], capabilities: RemoteTerminalBridgeFixtures.offered)
            try #require(w.channels["t-a"]).reply { call in
                if case .device = call { return .success(.device(RunMemberControlFixtures.device(["controlOwn"]))) }
                return serving(call)
            }
            tab.remoteBridge?.setOnScreen(true)
            tab.remoteBridge?.handleResize(Self.grid)
            await tab.remoteBridge?.pendingAttach?.value
            #expect(tab.remoteBridge?.snapshot.connection == .ended(exitCode: 7))
        }
        switch closing {
        case .shortcut: w.store.closeTab(id: tab.id)
        case .cli: _ = w.store.closeTabForXPC(id: tab.id)
        case .pane: _ = w.store.closePane(id: pane.id)
        case .otherTabs: try w.f.window(of: session).closeOtherTabs(in: pane, keeping: pane.tabs[1].id)
        }
        #expect(!tabs(session).contains { $0.id == tab.id })
        #expect(await w.removals() == ["a"])
    }

    private func mainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    @Test func aTabThatHadEndedSaysSoBeforeItIsShown() async throws {
        let w = try World()
        defer { w.tearDown() }
        var ended = Fixtures.running("a")
        ended.state = .exited
        let info = Self.info("t-a", state: .exited(code: 7))
        let session = try w.attach([ended, Fixtures.running("b")], [info, Self.info("t-b")])
        let (tab, running) = (tabs(session)[0], tabs(session)[1])
        await mainTurn()
        let indicator = try #require(tab.remote?.chipIndicator(title: "zsh"))
        #expect(indicator.help == "zsh, on gordon, ended")
        #expect(!indicator.rotates && indicator.closeHelp == nil)
        #expect(tab.remote?.connection == .connecting)
        #expect(running.remote?.chipIndicator(title: "zsh").rotates == true)
        #expect(running.remote?.keepsRunningOnServer == true)

        let serving = RemoteTerminalBridgeFixtures.serving([info], capabilities: RemoteTerminalBridgeFixtures.offered)
        try #require(w.channels["t-a"]).reply { call in
            if case .device = call { return .success(.device(RunMemberControlFixtures.device(["controlOwn"]))) }
            return serving(call)
        }
        tab.remoteBridge?.setOnScreen(true)
        tab.remoteBridge?.handleResize(Self.grid)
        await tab.remoteBridge?.pendingAttach?.value
        #expect(tab.remoteBridge?.snapshot.connection == .ended(exitCode: 7))
        #expect(tab.remoteBridge?.snapshot.isKnownOver == false)
    }

    /// A state that a newer server adds may be one of a terminal that runs.
    @Test(arguments: [(.exited, true), (.lost, true), (.running, false), (.unknown("paused"), false)] as [(RunSlotState, Bool)])
    func onlyAnEndedPlaceMakesItsNewTabSayEnded(state: RunSlotState, isOver: Bool) throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach([Fixtures.running("a"), Fixtures.running("b")], [Self.info("t-a"), Self.info("t-b")])
        let old = tabs(session)[0]
        var slot = Fixtures.running("a")
        slot.terminal = "t-new"
        slot.state = state
        w.store.replaceRunTab(old, on: try #require(old.remote?.server), with: slot)
        let new = tabs(session)[0]
        #expect(new.id != old.id && new.remote?.terminalID == "t-new")
        #expect(new.remoteBridge?.snapshot.isKnownOver == isOver)
        #expect(new.remoteBridge?.givesUpPlace == isOver)
    }

    /// One that doesn't end keeps its place, and nothing asks for ever.
    @Test func aTerminalThatSurvivesItsEndKeepsItsPlace() async throws {
        let w = try World()
        defer { w.tearDown() }
        let clock = TestClock()
        w.store.remoteForgetClock = clock
        let session = try w.attach([Fixtures.running("a"), Fixtures.running("b")], [Self.info("t-a"), Self.info("t-b")])
        let tab = tabs(session)[0]
        _ = try await w.live(tab, Self.info("t-a"))
        w.serve([Fixtures.running("a"), Fixtures.running("b")])
        tab.remoteBridge?.noteEndAsked(true)
        w.store.closeTab(id: tab.id)
        for _ in 1..<AppStateStore.remoteForgetAttempts {
            #expect(await clock.waitForSleepers(1))
            await clock.advance(by: AppStateStore.remoteForgetRetryInterval)
        }
        #expect(await w.removals().isEmpty)
    }

    /// Whatever the Tab believes, the place of a terminal that runs, of another
    /// one, or in another run stays.
    @Test func aPlaceThatIsNotThisEndedTabsStays() async throws {
        var other = Fixtures.running("a", terminal: "t-new")
        other.state = .exited
        var exited = Fixtures.running("a")
        exited.state = .exited
        for (slots, run) in [([Fixtures.running("a")], "run"), ([other], "run"), ([exited], "next"), ([], "run")] {
            let w = try World()
            defer { w.tearDown() }
            let session = try w.attach([Fixtures.running("a"), Fixtures.running("b")], [Self.info("t-a"), Self.info("t-b")])
            w.serve(slots, id: run)
            let tab = tabs(session)[0]
            let channel = try #require(w.channels["t-a"])
            // The server doesn't list it, as when a permission was taken away.
            channel.reply { call in
                if case .device = call { return .success(.device(RunMemberControlFixtures.device(["controlOwn"]))) }
                return RemoteTerminalBridgeFixtures.serving([], capabilities: nil)(call)
            }
            tab.remoteBridge?.handleResize(Self.grid)
            await tab.remoteBridge?.pendingAttach?.value
            #expect(tab.remoteBridge?.snapshot.connection == .stopped(.gone))
            w.store.closeTab(id: tab.id)
            #expect(await w.removals().isEmpty)
            #expect(w.calls.calls.contains { if case .run = $0 { true } else { false } })
        }
    }

    /// Its record is gone, so the server hides the place from this Mac, and another Mac's terminal
    /// that ended in it looks the same.
    @Test func aPlaceThatAnotherMacRestartedStays() async throws {
        for others in [RunSlot(slot: "a", state: .exited, visible: false), Fixtures.running("a", terminal: "t-new")] {
            let w = try World()
            defer { w.tearDown() }
            let session = try w.attach([Fixtures.running("a"), Fixtures.running("b")], [Self.info("t-a"), Self.info("t-b")])
            let tab = tabs(session)[0], bridge = try #require(tab.remoteBridge)
            let open = try await w.live(tab, Self.info("t-a"))
            bridge.setOnScreen(true)
            open.events(.frame(.exited(code: 1, runtimeMilliseconds: 9)))
            w.serve([others, Fixtures.running("b")])
            w.store.closeTab(id: tab.id)
            #expect(await w.cleaned() == ["record t-a"], "no place needs it any more")
        }
    }

    /// Without the server's word, nothing is forgotten either.
    @Test func aRecordStaysWithItsPlaceWhileTheServerIsAway() async throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach([Fixtures.running("a"), Fixtures.running("b")], [Self.info("t-a"), Self.info("t-b")])
        let tab = tabs(session)[0], bridge = try #require(tab.remoteBridge)
        let open = try await w.live(tab, Self.info("t-a"))
        bridge.setOnScreen(true)
        open.events(.frame(.exited(code: 1, runtimeMilliseconds: 9)))
        w.calls.answer("run", pin: "aa11", with: .failure(RunCallProxy.lost))
        w.store.closeTab(id: tab.id)
        #expect(await w.cleaned().isEmpty)
        #expect(bridge.closeForget == nil)
    }

    /// The server has no run of the Project any more, so no place needs the record.
    @Test func aRecordGoesWhenItsRunIsGone() async throws {
        let answers: [GatewayCallError] = [.runRefused(RunRefusal(error: "no run", code: BelfryErrorCode.notFound)), .belfry(.http(status: 404, message: ""))]
        for answer in answers {
            let w = try World()
            defer { w.tearDown() }
            let session = try w.attach([Fixtures.running("a"), Fixtures.running("b")], [Self.info("t-a"), Self.info("t-b")])
            let tab = tabs(session)[0], bridge = try #require(tab.remoteBridge)
            let open = try await w.live(tab, Self.info("t-a"))
            bridge.setOnScreen(true)
            open.events(.frame(.exited(code: 1, runtimeMilliseconds: 9)))
            w.calls.answer("run", pin: "aa11", with: .failure(answer))
            w.store.closeTab(id: tab.id)
            #expect(await w.cleaned() == ["record t-a"])
        }
    }

    @Test func disconnectingAndClosingTheSessionSendNothing() async throws {
        for closesSession in [false, true] {
            let w = try World()
            defer { w.tearDown() }
            var ended = Fixtures.running("x")
            ended.state = .exited
            let session = try w.attach([Fixtures.running("a"), Fixtures.running("b"), ended], [Self.info("t-a"), Self.info("t-b"), Self.info("t-x", state: .exited(code: 0))],
                                       arrangement: RunArrangement(root: Fixtures.terminals("a", "b", "x")))
            let window = try w.f.window(of: session)
            window.addSession()
            let all = tabs(session)
            let bridges = all.compactMap(\.remoteBridge)
            let open = try await w.live(all[0], Self.info("t-a"))
            if closesSession {
                // Even one that ended meanwhile, before anybody saw it.
                bridges[0].setOnScreen(false)
                open.events(.frame(.exited(code: 0, runtimeMilliseconds: 9)))
                window.removeSession(id: session.id)
            } else {
                w.store.closeTab(id: all[0].id)
            }
            bridges.forEach { $0.close() }
            #expect(w.store.runPlaceTask == nil && bridges.allSatisfy { $0.closeForget == nil })
            #expect(!w.calls.calls.contains { ["run", "runRemoveSlot", "runEnd", "terminate", "forget"].contains($0.kind) })
            #expect(!w.channels.values.contains { $0.calls.buffered.contains(where: RemoteRunMemberTabFixtures.isWrite) })
        }
    }

    // MARK: - Reconnect

    @Test func reconnectNeverReplacesAnotherTerminalsTab() throws {
        let w = try World([ProjectTab(title: "build"), ProjectTab(title: "web")])
        defer { w.tearDown() }
        // Both have the place 0.0 of the saved Project, as after Start My Own.
        let labels = ["batty.project": w.projectLabel, "batty.slot": "0.0", "belfry.run": "run"]
        let session = try w.attach([Fixtures.running("a"), Fixtures.running("b"), Fixtures.running("c")],
                                   [Self.info("t-a", labels: labels), Self.info("t-b", labels: labels), Self.info("t-c")])
        let window = try w.f.window(of: session)
        let (stopped, closed) = (tabs(session)[0], tabs(session)[1])
        stopped.remote?.apply(RemoteTerminalSnapshot(terminalID: "t-a", connection: .stopped(.displaced)))
        w.store.closeTab(id: closed.id)
        window.addSession()
        let b = try #require(w.store.reattachRemoteTerminal(
            on: RemoteReconnectPlacementTests.server, terminalID: "t-b", labels: labels, request: .attach(terminalID: "t-b", role: .controller), in: window))
        #expect(tabs(session).map { $0.remote?.terminalID } == ["t-a", "t-c", "t-b"])
        #expect(b.runSlot == "b" && w.f.requests.last?.1 == .runMember(terminalID: "t-b"))
        #expect(window.selectedSession === session)

        // Its own Tab is replaced where it is, and its place stays.
        let a = try #require(w.store.reattachRemoteTerminal(
            on: RemoteReconnectPlacementTests.server, terminalID: "t-a", labels: labels, request: .attach(terminalID: "t-a", role: .controller), in: window))
        #expect(tabs(session).map(\.id).first == a.id && tabs(session).count == 3 && !tabs(session).contains { $0 === stopped })
        #expect(a.runSlot == "a")
        #expect(w.store.runPlaceTask == nil)
    }

    /// An older terminal of the Project beside the run has a place in the saved
    /// layout, which says nothing here.
    @Test func aStrayOpensInTheSessionAndReplacesNothing() throws {
        let w = try World([ProjectTab(title: "build"), ProjectTab(title: "web")])
        defer { w.tearDown() }
        let session = try w.attach([Fixtures.running("a")], [Self.info("t-a", labels: ["batty.project": w.projectLabel, "batty.slot": "0.0"])])
        let window = try w.f.window(of: session)
        tabs(session)[0].remote?.apply(RemoteTerminalSnapshot(terminalID: "t-a", connection: .stopped(.displaced)))
        let labels = ["batty.project": w.projectLabel, "batty.slot": "0.0"]
        _ = try #require(w.store.reattachRemoteTerminal(
            on: RemoteReconnectPlacementTests.server, terminalID: "old", labels: labels, request: .attach(terminalID: "old", role: .controller), in: window))
        #expect(tabs(session).map { $0.remote?.terminalID } == ["t-a", "old"])
        #expect(w.f.requests.last?.1 == .attach(terminalID: "old", role: .controller))
    }

    @Test func aClosedTabOnAnotherMacsTerminalCanBeReopened() async throws {
        for permissions in [["controlOwn", "controlOthers"], ["controlOwn"]] {
            let mayControl = permissions.count == 2
            let w = try World()
            defer { w.tearDown() }
            let theirs = Self.info("t-a", creatorKey: Self.otherKey)
            let session = try w.attach([Fixtures.running("a"), Fixtures.running("b")], [theirs, Self.info("t-b")])
            let window = try w.f.window(of: session)
            let tab = tabs(session)[0]
            _ = try await w.live(tab, role: mayControl ? .controller : .observer, theirs, permissions: permissions)
            await tab.remoteBridge?.pendingControlLookup?.value
            tab.remote?.apply(try #require(tab.remoteBridge?.snapshot))
            #expect(tab.remote?.control?.creatorIsMine == false)
            w.store.closeTab(id: tab.id)
            #expect((w.store.lastClosedRemoteTab?.terminalID == "t-a") == mayControl)
            guard mayControl else { continue }
            // Also once the Session has closed.
            window.addSession()
            window.removeSession(id: session.id)
            w.store.lastClosedRemoteTab = ClosedRemoteTab(server: RemoteReconnectPlacementTests.server, terminalID: "t-a", role: .controller, isRunMember: true)
            _ = try #require(w.store.reconnectLastRemoteTerminal(in: window))
            #expect(w.f.requests.last?.1 == .runMember(terminalID: "t-a"))
        }
    }

    /// Without a run, as when this Mac may not adopt an older Batty's terminals.
    @Test func aClosedTabOfAWatchedProjectIsReopenedAsOne() async throws {
        let w = try World()
        defer { w.tearDown() }
        let theirs = Self.info("t-a", creatorKey: Self.otherKey)
        guard case .opened(let session, _) = try w.store.attachSession(
            id: w.id, pin: "aa11", run: nil, terminals: [theirs, Self.info("t-b")], folders: [w.f.localRoot.path: .missing], onServer: w.f.remote) else { throw Unexpected() }
        let tab = try #require(tabs(session).first { $0.remote?.terminalID == "t-a" })
        _ = try await w.live(tab, theirs)
        await tab.remoteBridge?.pendingControlLookup?.value
        tab.remote?.apply(try #require(tab.remoteBridge?.snapshot))
        w.store.closeTab(id: tab.id)
        #expect(w.store.lastClosedRemoteTab?.isRunMember == true)
        _ = try #require(w.store.reconnectLastRemoteTerminal(in: try w.f.window(of: session)))
        #expect(w.f.requests.last?.1 == .runMember(terminalID: "t-a"))
    }

    /// A program can give any label to a terminal it makes.
    @Test func aCopiedRunLabelMakesNoMember() throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach([Fixtures.running("a")], [Self.info("t-a")])
        let window = try w.f.window(of: session)
        for isCopied in [true, false] {
            var made = Self.info(isCopied ? "copied" : "real", labels: ["batty.project": w.projectLabel, "belfry.run": "run", "belfry.slot": "z"])
            if isCopied { made.parent = "t-a" }
            let tab = try #require(w.store.reattachRemoteTerminal(
                on: RemoteReconnectPlacementTests.server, terminalID: made.id, labels: made.placementLabels,
                request: .attach(terminalID: made.id, role: .observer), isAgreed: isCopied, in: window))
            #expect(w.f.requests.last?.1 == (isCopied ? .attach(terminalID: made.id, role: .observer) : .runMember(terminalID: made.id)))
            #expect(tab.runSlot == (isCopied ? nil : "z"))
        }
    }

    @Test func observingFromTheListOnlyWatches() async throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach([Fixtures.running("a"), Fixtures.running("b")], [Self.info("t-a"), Self.info("t-b")])
        let window = try w.f.window(of: session)
        w.store.closeTab(id: tabs(session)[0].id)
        let tab = try #require(w.store.reattachRemoteTerminal(
            on: RemoteReconnectPlacementTests.server, terminalID: "t-a", labels: [:], request: .attach(terminalID: "t-a", role: .observer), in: window))
        #expect(w.f.requests.last?.1 == .runMember(terminalID: "t-a"))
        _ = try await w.live(tab, role: .observer, Self.info("t-a"))
    }

    /// The list names no labels for it, but the Project's Session knows it.
    @Test func aSplitInAnotherSessionOpensItAsAMember() throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach([Fixtures.running("a"), Fixtures.running("b")], [Self.info("t-a"), Self.info("t-b")])
        let window = try w.f.window(of: session)
        w.store.closeTab(id: tabs(session)[0].id)
        window.addSession()
        #expect(window.selectedSession !== session)
        let tab = try #require(w.store.openRemoteTerminalInSplit(on: RemoteReconnectPlacementTests.server, .attach(terminalID: "t-a", role: .controller), in: window))
        #expect(w.f.requests.last?.1 == .runMember(terminalID: "t-a"))
        #expect(tab.runSlot == nil && window.selectedSession?.tree.allPanes.contains { $0.tabs.contains { $0 === tab } } == true)
    }

    // MARK: - Save as Project

    private func saveAs(_ name: String, _ session: SessionRuntime, _ w: World) throws -> Project {
        let model = ProjectEditorViewModel(store: w.store.projectStore, initialSelection: nil, folders: .allPresent(), backgrounds: w.store.projectBackgrounds)
        ProjectEditorWindowController.connectSaves(of: model, to: w.store)
        var draft = SaveSessionAsProject.draft(for: session, destination: .newProject, store: w.store)
        draft.name = name
        draft.rootPath = w.f.localRoot.path
        model.requestNavigation(.newDraft(draft))
        try #require(model.save() != nil)
        return try #require(w.store.projectStore.projects.first { $0.name == name })
    }

    @Test func saveAsProjectLeavesTheSessionWithItsRun() throws {
        let w = try World()
        defer { w.tearDown() }
        var slot = Fixtures.running("a")
        slot.command = "make"
        let session = try w.attach([slot, Fixtures.running("b")], [Self.info("t-a", "build"), Self.info("t-b", "notes")])
        let window = try w.f.window(of: session)
        let base = session.projectBase
        let copy = try saveAs("Copy", session, w)
        #expect(copy.id != w.id && copy.layout.panes.flatMap(\.tabs).map(\.title) == ["build", "notes"])
        #expect(session.projectID == w.id && session.title == "Batty")
        #expect(session.run == SessionRun(pin: "aa11", projectID: w.id, runID: "run"))
        #expect(session.projectBase == base && session.remoteHome != nil)
        #expect(tabs(session).map(\.runSlot) == ["a", "b"])
        #expect(!w.store.openProjectIDs.contains(copy.id))
        // A new Tab still joins the running one, and an Update is its own.
        _ = w.store.newTabFollowingHome(in: window)
        #expect(w.f.lastCreate?.labels["batty.project"] == w.projectLabel && w.f.lastCreate?.labels["belfry.run"] == "run")
        #expect(try w.store.projectStore.project(id: w.id)?.layout.panes.flatMap(\.tabs).map(\.title) == ["build"])
    }

    @Test func aSavedCopyStartsItsOwnRunAfterAsking() throws {
        let w = try World()
        defer { w.tearDown() }
        var slot = Fixtures.running("a")
        slot.command = "make"
        let session = try w.attach([slot], [Self.info("t-a", "build")])
        let copy = try saveAs("Copy", session, w)
        #expect(copy.startupCommands.map(\.command) == ["make"])
        #expect(copy.approvedCommandsHash == nil && copy.hosts["aa11"]?.approvedHash == nil)
        #expect(try ProjectRunDefinition.make(copy.opening(on: w.f.remote)).project.id == copy.id.uuidString.lowercased())
        // The open Session isn't the copy's.
        #expect(!w.store.windows.flatMap(\.sessions).contains { $0.projectID == copy.id })
    }

    /// Deleted here, it still runs, and can be attached again (#1133). Once it is over there is nothing left to keep.
    @Test func withoutItsProjectTheSessionJoinsTheNewOneOnceItsRunIsOver() throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach([Fixtures.running("a")], [Self.info("t-a", "build")])
        try w.store.projectStore.delete(id: w.id)
        _ = try saveAs("Copy", session, w)
        #expect(session.projectID == w.id && session.run?.runID == "run")
        for tab in tabs(session) { tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t-a", connection: .ended(exitCode: 0))) }
        let second = try saveAs("Second", session, w)
        #expect(session.projectID == second.id && session.run == nil)
    }

    // MARK: - An added Tab and a saved one that isn't running

    private func editor(_ session: SessionRuntime, _ w: World) -> ProjectEditorViewModel {
        let model = ProjectEditorViewModel(store: w.store.projectStore, initialSelection: nil, folders: .allPresent(), backgrounds: w.store.projectBackgrounds)
        ProjectEditorWindowController.connectSaves(of: model, to: w.store)
        model.requestNavigation(.newDraft(SaveSessionAsProject.draft(for: session, destination: .update(w.id), store: w.store)))
        return model
    }

    private func withAnAddedTab(_ w: World, named name: String?, labels: [String: String] = ["batty.create": "x"]) throws -> SessionRuntime {
        var web = Fixtures.running("a")
        web.command = "npm start"
        return try w.attach([web, Fixtures.running("x")], [Self.info("t-a", "web", labels: ["batty.start": "s"]), Self.info("t-x", name, labels: labels)])
    }

    @Test(arguments: [nil, "added", "tests"] as [String?])
    func anAddedTabIsNotTakenForASavedOne(name: String?) throws {
        var saved = ProjectTab(title: name == "tests" ? "tests" : nil, startupCommand: "make")
        saved.background = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.4)
        let w = try World([ProjectTab(title: "web", startupCommand: "npm start"), saved])
        defer { w.tearDown() }
        let session = try withAnAddedTab(w, named: name)
        let added = tabs(session)[1]
        #expect(added.isAddedToRun && !tabs(session)[0].isAddedToRun)
        // With a name of its own it is asked about. Here it matters what happens without that.
        #expect(session.baseIsRearranged == (name == "added"))
        session.baseIsRearranged = false

        // Another Tab's new name is saved, and nothing of the saved Tab goes to the added one.
        tabs(session)[0].titleOverride = "site"
        let model = editor(session, w)
        #expect(model.openConflicts.isEmpty)
        try #require(model.save() != nil)
        var layout = try #require(w.store.projectStore.project(id: w.id)).layout
        #expect(layout.panes[0].tabs == [ProjectTab(title: "site", startupCommand: "npm start"), saved])
        #expect(added.projectStartupCommand == nil && added.projectBackgroundSeed == nil && added.backgroundOverride == nil)
        #expect(tabs(session)[0].projectStartupCommand == "npm start" && tabs(session)[0].projectBackgroundSeed?.tab == 0)

        // A later change of the saved Tab doesn't reach it either.
        let before = try #require(w.store.projectStore.project(id: w.id))
        var changed = before
        layout.root = layout.root.mappingPanes { _, pane in
            var pane = pane
            pane.tabs[1].background = TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.7)
            pane.tabs[1].startupCommand = "make all"
            return pane
        }
        changed.layout = layout
        try w.store.projectStore.upsert(changed)
        w.store.applyProjectSave(previous: before, saved: changed)
        #expect(added.projectStartupCommand == nil && added.backgroundOverride == nil)

        // Its own new name would be the saved Tab's, so that is asked.
        added.titleOverride = "notes"
        let second = editor(session, w)
        #expect(second.openConflicts == [.layout])
        #expect(second.save() == nil && second.pendingConflict != nil)
    }

    /// The Tabs are then in the order of their age, so a place says even less.
    @Test func aWatchedProjectsTabIsNotTakenForASavedOne() throws {
        let saved = ProjectTab(title: "tests", startupCommand: "make")
        let w = try World([ProjectTab(title: "web", startupCommand: "npm start"), saved])
        defer { w.tearDown() }
        guard case .opened(let session, _) = try w.store.attachSession(
            id: w.id, pin: "aa11", run: nil, terminals: [Self.info("t-a", "web"), Self.info("t-x", "logs")], folders: [w.f.localRoot.path: .missing], onServer: w.f.remote) else { throw Unexpected() }
        let other = tabs(session)[1]
        tabs(session)[0].titleOverride = "site"
        let model = editor(session, w)
        #expect(model.openConflicts.isEmpty)
        try #require(model.save() != nil)
        #expect(try #require(w.store.projectStore.project(id: w.id)).layout.panes[0].tabs.map(\.title) == ["site", "tests"])
        #expect(other.projectStartupCommand == nil && other.projectBackgroundSeed == nil)
        other.titleOverride = "notes"
        #expect(editor(session, w).openConflicts == [.layout])
    }

    @Test func movingAnAddedTabDoesNotMoveASavedOne() throws {
        let w = try World([ProjectTab(title: "web", startupCommand: "npm start"), ProjectTab(startupCommand: "make")])
        defer { w.tearDown() }
        let session = try withAnAddedTab(w, named: nil)
        #expect(editor(session, w).openConflicts.isEmpty)
        session.tree.allPanes[0].tabs.reverse()
        #expect(editor(session, w).openConflicts == [.layout])
    }

    /// One of the start is found by its name, wherever it runs now.
    @Test func aTabOfTheStartIsStillUpdated() throws {
        let w = try World([ProjectTab(title: "web", startupCommand: "npm start"), ProjectTab(title: "tests", startupCommand: "make")])
        defer { w.tearDown() }
        let session = try withAnAddedTab(w, named: "tests", labels: ["batty.start": "s", "batty.create": "x"])
        #expect(!tabs(session)[1].isAddedToRun)
        tabs(session)[1].titleOverride = "checks"
        let model = editor(session, w)
        #expect(model.openConflicts.isEmpty)
        try #require(model.save() != nil)
        #expect(try #require(w.store.projectStore.project(id: w.id)).layout.panes[0].tabs.map(\.title) == ["web", "checks"])
    }

    @Test func aTabAddedHereAndSavedIsAnOrdinaryOne() throws {
        let w = try World()
        defer { w.tearDown() }
        let session = try w.attach([Fixtures.running("a")], [Self.info("t-a", "build")])
        let added = try #require(w.store.newTabFollowingHome(in: try w.f.window(of: session)))
        added.titleOverride = "notes"
        let model = editor(session, w)
        #expect(model.openConflicts.isEmpty)
        try #require(model.save() != nil)
        #expect(try #require(w.store.projectStore.project(id: w.id)).layout.panes[0].tabs.map(\.title) == ["build", "notes"])
        #expect(!added.isAddedToRun && added.projectBackgroundSeed?.tab == 1)
    }

    // MARK: - A real server

    /// The Project runs on a `BelfryServer` on 127.0.0.1, started and shown by Batty's own code.
    @MainActor
    private final class Running {
        let harness: EndToEndHarness
        let f: RemoteProjectFixture
        let proxy: CreateProxy
        let session: SessionRuntime
        var store: AppStateStore { f.store }
        var window: WindowRuntime { get throws { try f.window(of: session) } }
        private let projectID: String

        init(_ harness: EndToEndHarness) async throws {
            self.harness = harness
            let server = GatewayPairedServer(pin: harness.target.pin, name: "loopback", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "loopback")
            f = try RemoteProjectFixture(panes: [.terminal(tabs: [ProjectTab(title: "build", startupCommand: "make")])], servers: [server])
            var project = f.project
            project.rootPath = "/"
            project.runStartupCommandsOnOpen = true
            project.layout.root = .pane(.terminal(tabs: [ProjectTab(title: "build", startupCommand: "make")]))
            try f.store.projectStore.upsert(project)
            projectID = project.id.uuidString.lowercased()
            let proxy = CreateProxy(harness.client)
            self.proxy = proxy
            let clock = ShortSleepClock()
            f.store.remoteCalls = harness.client
            f.store.remoteTabSpecFactory = { server, request in RemoteTabSpec(server: server, request: request, channel: proxy, clock: clock) }
            let ref = RemoteServerRef(pin: harness.target.pin, name: "loopback")
            // Which start of the server this is, as every open asks.
            _ = await harness.call(.info(harness.target))
            let opening = project.opening(on: ProjectRemote(serverKeyHash: ref.pin, serverName: ref.name, rootPath: "/"))
            let opener = ProjectRunOpener(projectID: project.id, server: ref, calls: harness.client, clock: TestClock()) { _ in }
            guard await opener.look() == .notRunning(isLost: false) else { throw Unexpected() }
            let definition = try ProjectRunDefinition.make(opening)
            guard case .running(let running) = await opener.start(definition, of: opening) else { throw Unexpected() }
            guard case .opened(let session, _) = try f.store.attachSession(
                id: project.id, pin: ref.pin, run: running.run, terminals: running.terminals, start: ProjectRunStart(definition: definition, layout: project.layout),
                folders: [f.localRoot.path: .missing], onServer: opening.remote) else { throw Unexpected() }
            self.session = session
        }

        func run() async throws -> RunStatus {
            guard case .success(.run(let run)) = await harness.call(.run(harness.target, projectID: projectID)) else { throw Unexpected() }
            return run
        }

        /// ⌘T, until the Tab has its terminal or stops.
        func newTab() async throws -> TabRuntime {
            let tab = try #require(store.newTabFollowingHome(in: try window))
            let bridge = try #require(tab.remoteBridge)
            bridge.handleResize(RunSessionActionTests.grid)
            while bridge.snapshot.terminalID == nil {
                if case .stopped = bridge.snapshot.connection { break }
                // Each try leaves the next one, whose pause is over at once.
                await bridge.pendingAttach?.value
            }
            await bridge.pendingAttach?.value
            return tab
        }

        func terminals() async -> [TerminalInfo] { await harness.provider.terminals() }

        func tearDown() {
            for tab in store.remoteTabs() { tab.remoteBridge?.close() }
            for window in store.windows { window.tearDownAllPaneContent() }
            f.tearDown()
        }
    }

    private func withRun(_ body: (Running) async throws -> Void) async throws {
        let harness = try await EndToEndHarness(permissions: [.controlOwn, .observeOthers], attachesIfUncontrolled: true, instanceID: "start1", runs: true)
        do {
            let running = try await Running(harness)
            defer { running.tearDown() }
            try await body(running)
        } catch {
            await harness.shutdown()
            throw error
        }
        await harness.shutdown()
    }

    @Test func aNewTabJoinsOnceAndTheNextOpenShowsIt() async throws {
        try await withRun { r in
            let tab = try await r.newTab()
            let id = try #require(tab.remoteBridge?.snapshot.terminalID)
            let run = try await r.run()
            #expect(run.slots.filter { $0.terminal == id }.map(\.slot) == [tab.runSlot])
            #expect(run.slots.count == 2)
            #expect(r.harness.provider.typed == ["make\n"])
            // An older Batty finds it too.
            #expect(await r.terminals().allSatisfy { $0.labels["batty.project"] == r.f.project.id.uuidString.lowercased() })
        }
    }

    enum Loss: CaseIterable { case answer, request }

    @Test(arguments: Loss.allCases)
    func aNewTabWhoseAnswerWasLostJoinsOnce(loss: Loss) async throws {
        try await withRun { r in
            r.proxy.lose(loss == .answer ? .answer : .request)
            let tab = try await r.newTab()
            let id = try #require(tab.remoteBridge?.snapshot.terminalID)
            await tab.remoteBridge?.pendingRunJoin?.value
            let run = try await r.run()
            #expect(run.slots.filter { $0.terminal == id }.count == 1 && run.slots.count == 2)
            #expect(await r.terminals().count == 2)
            #expect(!r.proxy.kinds.contains("runAddMembers"))
        }
    }

    /// The server started the terminal and then failed to add it to the run.
    @Test func aTabThatCouldNotJoinIsShownAndAddedLater() async throws {
        try await withRun { r in
            r.proxy.lose(.join)
            let tab = try await r.newTab()
            let id = try #require(tab.remoteBridge?.snapshot.terminalID)
            await tab.remoteBridge?.pendingRunJoin?.value
            #expect(try await r.run().slots.compactMap(\.terminal).contains(id))
            #expect(await r.terminals().count == 2 && r.proxy.creates == 1)
            #expect(r.proxy.kinds.contains("runAddMembers"))
        }
    }

    @Test func aNewTabAfterTheRunEndedLeavesNoTerminal() async throws {
        try await withRun { r in
            let first = try #require(await r.terminals().first)
            guard case .success = await r.harness.call(.terminate(r.harness.target, id: first.id)) else { throw Unexpected() }
            let tab = try await r.newTab()
            let snapshot = try #require(tab.remoteBridge?.snapshot)
            #expect(snapshot.terminalID == nil)
            #expect(RemoteTabStatusText.strip(snapshot.connection, server: "cameron") == "This Project has ended on cameron. Open it again to start it.")
            #expect(!RemoteTabControl.canRetry(snapshot.connection))
            #expect(await r.terminals().filter { $0.state == .running }.isEmpty)
        }
    }

    /// ⌘T, where this Mac has the Project and where it hasn't.
    @Test(arguments: [true, false])
    func aNewTabAfterTheEndOffersAnOpenOnlyForASavedProject(isSaved: Bool) async throws {
        try await withRun { r in
            if !isSaved { try r.store.projectStore.delete(id: r.f.project.id) }
            let first = try #require(await r.terminals().first)
            guard case .success = await r.harness.call(.terminate(r.harness.target, id: first.id)) else { throw Unexpected() }
            let tab = try await r.newTab()
            let remote = try #require(tab.remote)
            remote.apply(try #require(tab.remoteBridge).snapshot)
            let text = isSaved ? "This Project has ended on loopback. Open it again to start it." : "This Project has ended on loopback."
            #expect(remote.stripText == text && remote.statusLine == text)
            guard !isSaved else { return }
            // The server said meanwhile that it runs again.
            remote.noteProjectEnd(RemoteProjectEnd(reason: .startedAgain, canOpen: false))
            #expect(remote.stripText == "This Project was started again on loopback. Choose File \u{203A} Attach Project to see it.")
        }
    }

    /// Forgetting a terminal alone would leave its place, which could read as lost.
    @Test func removingATabNeverMakesTheProjectLookLost() async throws {
        try await withRun { r in
            let tab = try await r.newTab(), bridge = try #require(tab.remoteBridge)
            let id = try #require(bridge.snapshot.terminalID)
            r.harness.provider.change(id) { $0.state = .exited(code: 0) }
            bridge.noteEndAsked(true)
            r.store.closeTab(id: tab.id)
            await r.store.runPlaceTask?.value
            let run = try await r.run()
            #expect(run.state == .running && run.slots.map(\.state) == [.running] && !run.slots.contains { $0.terminal == id })
        }
    }

    @Test func anEndedTabsPlaceGoesAndADisconnectedOneStays() async throws {
        try await withRun { r in
            let added = try await r.newTab()
            let (id, bridge) = (try #require(added.remoteBridge?.snapshot.terminalID), try #require(added.remoteBridge))
            r.store.closeTab(id: added.id)
            bridge.close()
            #expect(r.store.runPlaceTask == nil)
            #expect(try await r.run().slots.compactMap(\.terminal).contains(id))

            let second = try await r.newTab()
            let ended = try #require(second.remoteBridge?.snapshot.terminalID)
            guard case .success? = await second.remoteBridge?.endOnServer().value else { throw Unexpected() }
            r.store.closeTab(id: second.id)
            await r.store.runPlaceTask?.value
            let run = try await r.run()
            #expect(!run.slots.contains { $0.terminal == ended } && run.slots.count == 2)
            #expect(await r.terminals().filter { $0.state == .running }.count == 2)
        }
    }
}

/// `TestClock`, except that the short pauses of a Tab are over at once.
nonisolated final class ShortSleepClock: SchedulingClock, @unchecked Sendable {
    private let base = TestClock()
    var now: Date { base.now }
    var uptime: Duration { base.uptime }
    func sleepStrictly(for duration: Duration) async { await base.sleepStrictly(for: duration) }
    func sleep(for duration: Duration) async {
        if duration > RunJoin.grace { await base.sleep(for: duration) }
    }
}

/// The real gateway client, except that it loses the next create.
nonisolated final class CreateProxy: RemoteGatewayChannel, @unchecked Sendable {
    enum Loss: Sendable {
        /// The server does it.
        case answer
        /// It never arrives.
        case request
        /// The server starts the terminal, can't add it to the run and says 500.
        case join
    }

    private let client: GatewayClient
    private let lock = NSLock()
    private var loss: Loss?
    private var recorded: [String] = []

    init(_ client: GatewayClient) { self.client = client }

    var kinds: [String] { lock.withLock { recorded } }
    var creates: Int { kinds.filter { $0 == "create" }.count }
    func lose(_ loss: Loss) { lock.withLock { self.loss = loss } }

    func awaitConnected() async -> GatewayClient.Status { await client.awaitConnected() }
    func lastInstanceID(pin: String) -> String? { client.lastInstanceID(pin: pin) }

    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, since: UInt64?, advertisement: ClientAdvertisement?, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle {
        client.openRemoteStream(target: target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, advertisement: advertisement, events: events)
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        let loss = lock.withLock { () -> Loss? in
            recorded.append(call.kind)
            guard case .create = call else { return nil }
            defer { self.loss = nil }
            return self.loss
        }
        guard let loss, case .create(let target, var body) = call else { return try await client.call(call) }
        switch loss {
        case .answer: _ = try await client.call(call)
        case .request: break
        case .join:
            body.labels[ProjectRuns.runLabel] = nil
            body.labels[ProjectRuns.slotLabel] = nil
            _ = try await client.call(.create(target, body))
            throw .belfry(.http(status: 500, message: "can't save the runs"))
        }
        throw RunCallProxy.lost
    }
}
