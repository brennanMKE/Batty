// ProgramShowControlTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// What the user can do in each terminal that `terminal.show` opens: what the question says, and
/// that Allow gives no more, and says when it gives less (#1330).
@MainActor
struct ProgramShowControlTests {
    typealias Fixture = ProgramShowFixture
    private typealias Base = RemoteTerminalBridgeTests
    private let f = Fixture()

    private static let moves = "Type in it. Control moves here from another Tab on this Mac."

    private static func terminal(_ id: String = "theirs", controller: String? = nil) -> TerminalInfo {
        Fixture.terminal(id, controller: controller, description: "Claude: \(id)", parent: "asking")
    }

    /// Controlled with this Mac's key, by the stream named `stream`.
    private static func controlledHere(_ id: String = "theirs", stream: String?) -> TerminalInfo {
        var info = terminal(id, controller: "This Mac")
        info.controlledBy = .device(name: "This Mac", keyHash: Fixture.myKey)
        info.controllerStream = stream
        return info
    }

    /// Of a Tab here, by its name.
    private static func ownStream(_ id: String = "theirs") -> String {
        ControllerStreamName.of(GatewayStreamName.of(terminalID: id, client: "batty-test"))
    }

    /// A Tab in the other Session that controls the terminal.
    @discardableResult
    private func holdHere(_ id: String = "theirs", channel: FakeRemoteChannel = FakeRemoteChannel()) throws -> TabRuntime {
        let spec = RemoteTabSpec(server: Fixture.server, request: .attach(terminalID: id, role: .controller), channel: channel, clock: f.clock)
        let tab = try #require(f.front.tree.allPanes[0].addRemoteTab(f.store.stampingRemoteControl(spec), select: false))
        tab.remoteBridge?.start()
        tab.remoteBridge?.handleResize(Base.grid)
        #expect(f.store.remoteInputOwner(pin: Fixture.server.pin, terminalID: id) == .person)
        return tab
    }

    private func role(_ index: Int = 0) -> TerminalRole? { f.opened[index].remoteBridge?.persistedRecord?.role }

    // MARK: - What the question says

    @Test func theQuestionSaysThatControlMoves() async throws {
        f.store.belfryClientName = "batty-test"
        let holder = try holdHere()
        // As the server sees that Tab: by its stream's name, without one, or not at all while it reconnects.
        for terminal in [Self.controlledHere(stream: Self.ownStream()), Self.controlledHere(stream: nil), Self.terminal()] {
            f.serve([terminal])
            try await f.ask()
            #expect(f.row("You can") == Self.moves)
            #expect(holder.remoteBridge?.controlClaim != nil)
            try f.decline()
            await f.clock.advance(by: .seconds(600))
        }
        #expect(holder.remoteBridge?.controlClaim != nil)
        #expect(f.opened.isEmpty)
    }

    @Test func everyWatchHasItsReason() async throws {
        f.store.belfryClientName = "batty-test"
        var agents = Self.terminal()
        agents.labels = RemoteAgentLabels.createLabels(name: "build", reason: nil, agent: "claude")
        var others = Self.terminal()
        others.creator = .device(name: "MacBook", keyHash: "ffee")
        let offered = [ServerCapability.streamIfUncontrolled]
        let cases: [(TerminalInfo, [String], [String], String)] = [
            (Self.terminal(controller: "MacBook Pro"), ["controlOwn"], offered, ": another device controls it"),
            (Self.controlledHere(stream: "other"), ["controlOwn"], offered, ": another program on this Mac controls it"),
            (Self.controlledHere(stream: nil), ["controlOwn"], offered, ": another program on this Mac controls it"),
            (agents, ["controlOwn"], offered, ": an agent controls it"),
            (others, ["controlOwn", "observeOthers"], offered, ": it wasn't started from this Mac"),
            (Self.terminal(), ["observeOthers"], offered, ": this Mac may only watch on this server"),
            (Self.terminal(), ["controlOwn"], [], ": Belfry on the server may need an update"),
        ]
        for (terminal, permissions, capabilities, reason) in cases {
            f.serve([terminal], permissions: permissions, capabilities: capabilities)
            try await f.ask()
            #expect(f.row("You can") == "Only watch it" + reason)
            try f.decline()
            await f.clock.advance(by: .seconds(600))
        }
        f.serve([Self.terminal()])
        try await f.ask(["mode": .string("observe")])
        #expect(f.row("You can") == "Only watch it")
    }

    /// The Tab here still claims control, but the server gave it to somebody else.
    @Test func theServersAnswerCountsBeforeATabHere() async throws {
        try holdHere()
        f.serve([Self.terminal(controller: "MacBook Pro")])
        try await f.ask()
        #expect(f.row("You can") == "Only watch it: another device controls it")
    }

    @Test func anAgentTakenOverHereMoves() async throws {
        try holdHere()
        var agents = Self.terminal()
        agents.labels = RemoteAgentLabels.createLabels(name: "build", reason: nil, agent: "claude")
        f.serve([agents])
        try await f.ask()
        #expect(f.row("You can") == Self.moves)
    }

    @Test func aServerWithoutIfUncontrolledMovesNothing() async throws {
        let holder = try holdHere()
        f.serve([Self.terminal()], capabilities: [])
        try await f.ask()
        #expect(f.row("You can") == "Only watch it: Belfry on the server may need an update")
        try await f.allow()
        #expect(role() == .observer)
        #expect(holder.remoteBridge?.controlClaim != nil)
    }

    // MARK: - On Allow

    /// From the click to the new Tab's own attach.
    @Test func allowMovesControlFromTheTabHere() async throws {
        let holding = FakeRemoteChannel()
        let holder = try holdHere(channel: holding)
        try #require(await holding.opens.next()).events(.frame(.replayEnd))
        #expect(holder.remoteBridge?.snapshot.connection == .live(.controller))
        let channel = FakeRemoteChannel()
        channel.reply(Base.serving([Base.slotInfo("theirs", client: "belfry")], capabilities: Base.offered))
        let clock = f.clock
        f.store.remoteTabSpecFactory = { RemoteTabSpec(server: $0, request: $1, channel: channel, clock: clock) }
        try await f.ask()
        #expect(holder.remoteBridge?.controlClaim != nil)
        try await f.allow()
        #expect(try f.shown().role == "controller")
        let new = try #require(f.opened.first?.remoteBridge)
        new.start()
        new.handleResize(Base.grid)
        let open = try #require(await channel.opens.next())
        await new.pendingAttach?.value
        #expect(open.role == .controller && open.ifUncontrolled)
        #expect(holder.remoteBridge?.snapshot.connection == .live(.observer))
        #expect(f.front.tree.allPanes[0].tabs.contains { $0 === holder })
        #expect(f.tab.remote?.notice == nil)
        new.close()
        holder.remoteBridge?.close()
    }

    @Test func controlTakenHereAfterTheQuestionIsNotMoved() async throws {
        f.serve([Self.terminal()])
        try await f.ask()
        #expect(f.row("You can") == "Type in it")
        let holder = try holdHere()
        try await f.allow()
        #expect(try f.shown().role == "observer")
        #expect(role() == .observer)
        #expect(holder.remoteBridge?.controlClaim != nil)
        #expect(f.tab.remote?.notice == "Only to watch: Claude: theirs (another Tab on this Mac controls it).")
        // Take Control stays one click.
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreedToControl == true)
    }

    @Test(arguments: [false, true])
    func anotherDeviceBeforeAllowKeepsControl(isHeldHere: Bool) async throws {
        let holder = isHeldHere ? try holdHere() : nil
        f.serve([Self.terminal()])
        try await f.ask()
        #expect(f.row("You can") == (isHeldHere ? Self.moves : "Type in it"))
        f.serve([Self.terminal(controller: "MacBook Pro")])
        try await f.allow()
        #expect(role() == .observer)
        if let holder { #expect(holder.remoteBridge?.controlClaim != nil) }
        #expect(f.tab.remote?.notice == "Only to watch: Claude: theirs (another device controls it).")
    }

    @Test func lessThanSaidIsToldInANotice() async throws {
        let long = String(repeating: "n", count: 90)
        var named = Self.terminal("c")
        named.description = long
        f.serve([Self.terminal("a"), Self.terminal("b"), named, Self.terminal("d", controller: "MacBook Pro")])
        try await f.ask(["ids": Fixture.ids("a", "b", "c", "d"), "placement": .string("right")])
        var ended = Self.terminal("a")
        ended.state = .exited(code: 0)
        named.controller = "MacBook Pro"
        f.serve([ended, Self.terminal("b"), named, Self.terminal("d", controller: "MacBook Pro")])
        try await f.allow()
        let name = String(repeating: "n", count: 39) + "…"
        // `b` got what was said, and so did `d`, which was only to be watched.
        #expect(f.tab.remote?.notice == "Not opened: Claude: a (it has ended). Only to watch: \(name) (another device controls it).")
        #expect(try f.results().map(\.role) == [nil, "controller", "observer", "observer"])
    }

    // MARK: - Signing in

    private func signIn() -> SignInKit {
        let kit = SignInKit()
        f.store.accountSignIn = kit.store
        kit.server.authTime = SignInKit.start
        var info = ServerInfo(name: "cameron", serverVersion: "1", keyHash: Fixture.server.pin, capabilities: [ServerCapability.streamIfUncontrolled])
        info.account = FakeOIDCServer.account
        f.serve([Self.terminal("a"), Self.terminal("b"), Self.terminal("c", controller: "MacBook Pro")])
        f.calls.answer("info", with: .success(.info(info)))
        return kit
    }

    private func askForThree() async throws {
        try await f.ask(["ids": Fixture.ids("a", "b", "c"), "placement": .string("right")])
        #expect((0..<3).map { f.block($0)["You can"] }
            == ["Type in it, after you sign in", "Type in it, after you sign in", "Only watch it: another device controls it"])
    }

    @Test func oneSignInForAll() async throws {
        let kit = signIn()
        try await askForThree()
        #expect(kit.presenter.urls.isEmpty)
        f.offers.allow(try #require(f.offers.offer).id)
        f.expectNothingOpened()
        #expect(await f.store.remoteSignInTask?.value == true)
        await f.lookedUp()
        #expect(kit.presenter.urls.count == 1)
        #expect(try f.results().map(\.role) == ["controller", "controller", "observer"])
        #expect(f.tab.remote?.notice == nil)
    }

    @Test func withoutTheSignInTheyWatchAndTheUserIsTold() async throws {
        let kit = signIn()
        kit.presenter.cancels = true
        try await askForThree()
        f.offers.allow(try #require(f.offers.offer).id)
        #expect(await f.store.remoteSignInTask?.value == false)
        await f.lookedUp()
        #expect(try f.results().map(\.role) == ["observer", "observer", "observer"])
        #expect(f.tab.remote?.notice == "Only to watch: Claude: a (typing in it needs a new sign-in), Claude: b (typing in it needs a new sign-in).")
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.agreedToControl == true)
    }

    @Test func toWatchNobodySignsIn() async throws {
        let kit = signIn()
        try await f.ask(["ids": Fixture.ids("a"), "mode": .string("observe")])
        #expect(f.row("You can") == "Only watch it")
        try await f.allow()
        #expect(f.store.remoteSignInTask == nil && kit.presenter.urls.isEmpty)
        #expect(role() == .observer && f.tab.remote?.notice == nil)
    }

    @Test func closingTheTabDuringTheSignInOpensNothing() async throws {
        _ = signIn()
        try await askForThree()
        f.offers.allow(try #require(f.offers.offer).id)
        f.store.closeTab(id: f.tab.id)
        _ = await f.store.remoteSignInTask?.value
        await f.lookedUp()
        #expect(f.openedAnywhere <= 0)
        #expect(f.answers.isEmpty)
    }
}
