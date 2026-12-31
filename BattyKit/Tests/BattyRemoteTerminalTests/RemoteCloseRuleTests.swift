// RemoteCloseRuleTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Which remote terminals are the user's alone (#1331).
@MainActor
struct RemoteCloseRuleTests {
    private typealias Fixture = RemoteCloseFixture
    private static let good = RemoteCloseRule.Tab(terminalID: "t1", isInControl: true, isShownTwice: false, isAgreed: false, isRunMember: false)

    private func isAlone(_ info: TerminalInfo = Fixture.terminal(), _ tab: RemoteCloseRule.Tab = good, permissions: [String] = ["controlOwn"], key: String = "abc") -> Bool {
        RemoteCloseRule.isAlone(info: info, tab: tab,
                                access: RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: key, permissions: permissions), clientName: "batty"),
                                myClient: "batty")
    }

    @Test func aloneNeedsEveryCondition() {
        #expect(isAlone())
        #expect(isAlone(Fixture.terminal { $0.controllerStream = nil }), "a server that names no streams")
        #expect(isAlone(Fixture.terminal { $0.client = nil }))

        let others: [(String, (inout TerminalInfo) -> Void)] = [
            ("another terminal", { $0.id = "t2" }),
            ("another Mac made it", { $0.creator = .device(name: "Joe", keyHash: "dd44") }),
            ("the server's own user made it", { $0.creator = .local(client: "batty") }),
            ("nobody says who made it", { $0.creator = nil }),
            ("another program made it", { $0.client = "belfry" }),
            ("a program in a terminal made it", { $0.parent = "t0" }),
            ("it has ended", { $0.state = .exited(code: 0) }),
            ("an agent's", { $0.purpose = .agent }),
            ("an agent's by its labels", { $0.labels = [RemoteAgentLabels.agentKey: "claude", RemoteAgentLabels.nameKey: "Build"] }),
            ("a running Project's", { $0.labels = [ProjectRuns.runLabel: "r1"] }),
            ("somebody watches", { $0.observerCount = 1 }),
            ("nobody controls it", { ($0.controller, $0.controlledBy, $0.controllerStream) = (nil, nil, nil) }),
            ("another program of this Mac controls it", { $0.controllerStream = "11111111-1111-1111-1111-111111111111" }),
            ("another Mac controls it", { $0.controlledBy = .device(name: "Joe", keyHash: "dd44") }),
            ("somebody without a key controls it", { $0.controlledBy = nil }),
        ]
        for (name, change) in others { #expect(!isAlone(Fixture.terminal(change)), "\(name)") }

        let tabs: [(String, WritableKeyPath<RemoteCloseRule.Tab, Bool>)] = [
            ("not in control", \.isInControl), ("shown twice", \.isShownTwice), ("a program's request", \.isAgreed), ("a place in a Project", \.isRunMember),
        ]
        for (name, path) in tabs {
            var tab = Self.good
            tab[keyPath: path].toggle()
            #expect(!isAlone(Fixture.terminal(), tab), "\(name)")
        }
        var unknown = Self.good
        unknown.terminalID = nil
        #expect(!isAlone(Fixture.terminal(), unknown))
        #expect(!isAlone(permissions: ["observeOthers"]), "this Mac may not end it")
        #expect(!isAlone(key: "other"))
    }

    @Test func staleOrMissingKnowledgeDisconnects() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let registry = f.store.remoteTerminalRegistry

        f.lists([])
        await registry.refresh(pins: ["aa11"])
        #expect(f.store.closeEffect(of: tab) == .disconnects, "not in the list")
        f.lists([Fixture.terminal()])
        await registry.refresh(pins: ["aa11"])
        try #require(f.store.closeEffect(of: tab) == .ends)
        f.calls.answer("terminals", with: .failure(Fixture.unreachable))
        await registry.refresh(pins: ["aa11"])
        #expect(f.store.closeEffect(of: tab) == .disconnects, "the list is old")
        #expect(registry.snapshots["aa11"]?.shown.isEmpty == false, "though it is still there")
    }

    @Test func whatTheTabKnowsCountsToo() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let remote = try #require(tab.remote)
        func effect(_ snapshot: RemoteTerminalSnapshot) -> RemoteCloseEffect {
            remote.apply(snapshot)
            return f.store.closeEffect(of: tab)
        }
        #expect(effect(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller), isSilent: true)) == .disconnects)
        #expect(effect(RemoteTerminalSnapshot(terminalID: "t1", connection: .reconnecting(attempt: 1))) == .disconnects)
        #expect(effect(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer))) == .disconnects)
        #expect(effect(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller))) == .ends)
        #expect(effect(RemoteTerminalSnapshot(terminalID: "t1", connection: .ended(exitCode: 0))) == .onlyCloses)
    }

    @Test func aSecondTabOrAProgramsRequestDisconnects() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        let other = f.store.openWindowRuntime(for: WindowID())
        let pane = try #require(other.selectedSession?.focusedTerminalPane)
        let spec = RemoteTabSpec(server: Fixture.server, request: .attach(terminalID: "t1", role: .observer), channel: FakeRemoteChannel(), clock: TestClock())
        let second = try #require(f.store.openRemoteTerminal(spec, inPaneID: pane.id))
        #expect(second.remote?.connection == .connecting, "whatever its connection")
        #expect(f.store.closeEffect(of: tab) == .disconnects)
        other.closeTab(id: second.id)
        #expect(f.store.closeEffect(of: tab) == .ends)

        let g = Fixture()
        defer { g.tearDown() }
        g.channel.reply(RemoteTerminalBridgeFixtures.serving([Fixture.terminal { ($0.controller, $0.controlledBy, $0.controllerStream) = (nil, nil, nil) }],
                                                          capabilities: RemoteTerminalBridgeFixtures.offered))
        let agreed = try await g.open { $0.isAgreed = true }
        try #require(agreed.remote?.connection == .live(.controller))
        #expect(g.store.closeEffect(of: agreed) == .disconnects)
    }

    @Test func theTitleFollowsTheEffect() async throws {
        #expect(WindowRuntime.closeTitle(for: .ends) == "Close Tab")
        #expect(WindowRuntime.closeTitle(for: .onlyCloses) == "Close Tab")
        #expect(WindowRuntime.closeTitle(for: .disconnects) == "Disconnect")
        #expect(RemoteTabStatusText.closeHelp(.ends, server: "gordon") == "Close Tab. Ends the terminal on gordon.")
        #expect(RemoteTabStatusText.closeHelp(.disconnects, server: "gordon") == "Disconnect. The terminal keeps running on gordon.")

        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.openAlone()
        #expect(f.window.closeFocusedItemTitle == "Close Tab")
        f.lists([Fixture.terminal { $0.observerCount = 1 }])
        await f.store.remoteTerminalRegistry.refresh(pins: ["aa11"])
        #expect(f.window.closeFocusedItemTitle == "Disconnect")
        #expect(f.window.closeTitle(of: tab) == "Disconnect")
        #expect(f.window.closeTitle(of: f.base.firstPane.tabs[0]) == "Close Tab", "a local Tab")
    }
}
