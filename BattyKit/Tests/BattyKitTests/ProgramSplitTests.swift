// ProgramSplitTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import GhosttyTerminal
import Testing

/// `pane split` in a remote terminal: its new terminal gets a Pane without a question. Each fact
/// that this rests on comes from the server's list, and without any one of them the user is asked.
@MainActor
struct ProgramSplitTests {
    private typealias F = ProgramShowFixture

    private static func pane(_ id: String = "theirs", kind: String? = "command", _ change: (inout TerminalInfo) -> Void = { _ in }) -> TerminalInfo {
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
        let bells = f.store.bellFeed.entries.count
        try await f.ask(["placement": .string(placement)])

        #expect(f.question == nil)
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

    // MARK: - What it rests on

    nonisolated enum Lack: CaseIterable {
        case anotherParent, noParent, noLabel, anotherMacsTerminal, controlled, controlledByName, controlledBefore, controlledBeforeByName
        case observeOnly, asTab, agents
    }

    @Test(arguments: Lack.allCases)
    func withoutAnyOneOfThemTheUserIsAsked(lack: Lack) async throws {
        var args = Self.right
        let pane = Self.pane { info in
            switch lack {
            case .anotherParent: info.parent = "another"
            case .noParent: info.parent = nil
            case .noLabel: info.labels = [:]
            case .anotherMacsTerminal: info.creator = .device(name: "Other", keyHash: "dd44")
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
        try await f.ask(args)
        #expect(f.question != nil)
        #expect(f.answers.isEmpty)
        f.expectNothingOpened()
        try f.decline()
        #expect(f.statuses == [.declined])
        #expect(f.lookups == 1)
    }

    @Test func severalTerminalsAreAskedAbout() async throws {
        let f = fixture(Self.pane(), Self.pane("second"))
        try await f.ask(Self.right.merging(["ids": F.ids("theirs", "second")]) { $1 })
        #expect(f.question != nil)
        f.expectNothingOpened()
    }

    @Test func aMacThatMayNotTypeThereIsAsked() async throws {
        let f = F()
        f.serve([Self.pane()], permissions: ["observeOthers"])
        try await f.ask(Self.right)
        #expect(f.question != nil)
        f.expectNothingOpened()
    }

    @Test func aSignInIsStillAskedFor() async throws {
        let f = fixture(Self.pane())
        f.requireSignIn()
        try await f.ask(Self.right)
        #expect(f.question != nil)
        f.expectNothingOpened()
    }

    @Test func oneThatHasEndedOrIsUnknownOrTheServersOwnIsNotShown() async throws {
        let ended = fixture(Self.pane { $0.state = .exited(code: 0) })
        try await ended.ask(Self.right)
        let local = fixture(Self.pane { $0.creator = .local(client: "belfry") })
        try await local.ask(Self.right)
        let missing = fixture()
        try await missing.ask(Self.right)
        for f in [ended, local, missing] {
            #expect(f.question == nil && f.answers.count == 1)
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
        #expect(f.answers.isEmpty && f.question == nil)
    }

    // MARK: - Beside other requests

    /// Another program's open question, and the pause after one, are about questions.
    @Test func anOpenQuestionDoesNotHoldItUp() async throws {
        let f = fixture(F.terminal("other"), Self.pane())
        try await f.ask(["ids": F.ids("other")])
        let question = try #require(f.question)
        try f.send(Self.right)
        await f.lookedUp()
        #expect(f.statuses == [.ok])
        #expect(f.opened.count == 1)
        #expect(f.question == question)
        try f.decline()
        // The user said no to that one. A new terminal of its own is another matter.
        f.serve([Self.pane("next"), F.terminal("other")])
        try await f.ask(Self.right.merging(["ids": F.ids("next")]) { $1 })
        #expect(f.statuses == [.ok, .declined, .ok])
        // And what needs a question still waits.
        try await f.ask(Self.right.merging(["ids": F.ids("other")]) { $1 })
        #expect(f.statuses.last == .declined)
    }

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
        #expect(f.question == nil)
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
        #expect(f.answers.last?.message == "too many new Panes from this server; try again in 45 s")
        #expect(f.opened.count == limit && f.question == nil)
        _ = await f.clock.advance(by: .seconds(45))
        try await f.ask(Self.right.merging(["ids": F.ids("p\(limit + 1)")]) { $1 })
        #expect(f.answers.last?.status == .ok)
    }
}
