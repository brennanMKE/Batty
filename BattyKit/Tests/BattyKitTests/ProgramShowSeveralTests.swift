// ProgramShowSeveralTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import GhosttyTerminal
import Testing

/// One `terminal.show` for several terminals, opened at once: Tabs beside the asking one, or Panes
/// stacked on the right (#1330).
@MainActor
struct ProgramShowSeveralTests {
    typealias Fixture = ProgramShowFixture
    private let f = Fixture()

    private static func agent(_ id: String, state: TerminalState = .running, command: String = "claude") -> TerminalInfo {
        Fixture.terminal(id, folder: "/srv/\(id)", command: command, state: state, description: "Claude: \(id)", parent: "asking")
    }

    private func ask(_ ids: [String], placement: String? = "right", listed: [TerminalInfo]? = nil, reason: String? = nil) async throws {
        f.serve(listed ?? ids.map { Self.agent($0) })
        var args: [String: ChannelJSON] = ["ids": .array(ids.map { .string($0) })]
        args["placement"] = placement.map { .string($0) }
        args["reason"] = reason.map { .string($0) }
        try await f.ask(args)
    }

    private var openedIDs: [String?] { f.opened.map { $0.remote?.terminalID } }

    // MARK: - Opening

    @Test func theyOpenInAColumn() async throws {
        try await ask(["b", "a", "c"])
        #expect(f.lookups == 2)
        let panes = f.session.tree.allPanes
        try #require(panes.count == 4)
        #expect(panes[0].tabs.map(\.id) == [f.before.id, f.tab.id, f.after.id])
        #expect(panes.dropFirst().map { $0.tabs.map { $0.remote?.terminalID } } == [["b"], ["a"], ["c"]])
        guard case .split(_, .horizontal, _, .leaf(let left), .split(_, .vertical, _, _, _)) = f.session.tree.root else {
            Issue.record("not stacked on the right")
            return
        }
        #expect(left.id == f.pane.id)
        #expect(f.statuses == [.ok])
        #expect(try f.results() == zip(["b", "a", "c"], panes.dropFirst()).map {
            .init(terminalID: $0, tabID: $1.tabs[0].id, paneID: $1.id, role: "controller", isNew: true)
        })
        for tab in f.opened {
            #expect(tab.remoteBridge?.persistedRecord?.agreedToControl == true)
            #expect(tab.remote?.onProgramRequest != nil && !tab.openedByAgent)
            #expect(tab.remote?.requestedWorkingDirectory == tab.remote?.terminalID.map { "/srv/\($0)" })
        }
        #expect(f.store.bellFeed.entries.isEmpty && f.tab.remote?.notice == nil)
    }

    @Test func withoutASplitTheyAreTabsInOrder() async throws {
        try await ask(["b", "a", "c"], placement: nil)
        #expect(f.session.tree.allPanes.count == 1)
        #expect(f.pane.tabs.map { $0.remote?.terminalID } == [nil, "asking", "b", "a", "c", nil])
    }

    /// Room for two Panes of 8 rows.
    @Test func aLowPaneStacksTheRestAsTabs() async throws {
        f.tab.terminal.terminalDidResize(TerminalGridMetrics(columns: 80, rows: 16, widthPixels: 800, heightPixels: 320, cellWidthPixels: 10, cellHeightPixels: 20))
        await awaitTerminalStatePublish { f.tab.terminal.surfaceSize?.rows == 16 }
        try await ask(["a", "b", "c", "d"])
        #expect(f.session.tree.allPanes.dropFirst().map { $0.tabs.map { $0.remote?.terminalID } } == [["a"], ["b", "c", "d"]])
        #expect(try f.results().map(\.paneID) == [1, 2, 2, 2].map { f.session.tree.allPanes[$0].id })
    }

    @Test(arguments: [false, true], ["right", "tab"])
    func nothingIsFocused(isInFront: Bool, placement: String) async throws {
        let window = f.store.windows[0]
        window.selectedSessionID = isInFront ? f.session.id : f.front.id
        f.pane.activeTabID = isInFront ? f.tab.id : f.before.id
        let (selected, active, focused) = (window.selectedSessionID, f.pane.activeTabID, f.session.tree.focusedPaneID)
        try await ask(["a", "b"], placement: placement)
        #expect(f.opened.count == 2)
        #expect(window.selectedSessionID == selected)
        #expect(f.pane.activeTabID == active)
        #expect(f.session.tree.focusedPaneID == focused)
    }

    /// Each by who controls it.
    @Test func someAreOnlyWatched() async throws {
        var held = Self.agent("b")
        held.controller = "MacBook Pro"
        try await ask(["a", "b", "c"], listed: [Self.agent("a"), held, Self.agent("c")])
        #expect(try f.results().map(\.role) == ["controller", "observer", "controller"])
        #expect(f.opened.map { $0.remoteBridge?.persistedRecord?.role } == [.controller, .observer, .controller])
    }

    // MARK: - Some can't be shown

    @Test func eachBadIDIsNamedAndTheOthersOpen() async throws {
        var kind = Self.agent("kind")
        kind.state = .unknown("frozen")
        try await ask(["a", "gone", "ended", "kind"], listed: [Self.agent("a"), Self.agent("ended", state: .exited(code: 1)), kind])
        #expect(openedIDs == ["a"])
        #expect(f.statuses == [.ok])
        let results = try f.results()
        #expect(results.map(\.terminalID) == ["a", "gone", "ended", "kind"])
        #expect(results.map(\.state) == ["opened", "notShown", "notShown", "notShown"])
        #expect(results.map(\.reason) == [nil, "notListed", "ended", "unknownKind"])
        #expect(results[1].message == ChannelTerminalShow.notListedMessage)
        #expect(f.tab.remote?.notice == nil)
    }

    @Test func noneLeftOpensNothing() async throws {
        try await ask(["gone", "ended"], listed: [Self.agent("ended", state: .exited(code: 1))])
        #expect(f.store.bellFeed.entries.isEmpty)
        #expect(f.statuses == [.failed])
        #expect(f.answers.first?.message == "gone: there is no such terminal, or this Mac may not see it; ended: that terminal has ended")
        f.expectNothingOpened()
    }

    @Test func oneThatEndedBetweenTheLookupsIsNamedAndTheOthersOpen() async throws {
        let gate = f.calls.gate("terminals")
        try f.send(["ids": Fixture.ids("a", "b", "c"), "placement": .string("right")])
        gate.put(.success(.terminals([Self.agent("a"), Self.agent("b"), Self.agent("c")])))
        gate.put(.success(.terminals([Self.agent("a"), Self.agent("b", state: .exited(code: 0))])))
        await f.lookedUp()
        #expect(openedIDs == ["a"])
        #expect(f.session.tree.allPanes.count == 2)
        #expect(try f.results().map(\.reason) == [nil, "ended", "notListed"])
    }

    // MARK: - Shown already

    @Test func oneShownAlreadyIsLeftWhereItIs() async throws {
        try await ask(["a", "asking", "b"], listed: [Self.agent("a"), Self.agent("b"), Self.agent("asking")])
        #expect(openedIDs == ["a", "b"])
        let results = try f.results()
        #expect(results.map(\.state) == ["opened", "shown", "opened"])
        #expect(results[1].tabID == f.tab.id && results[1].paneID == f.pane.id)
    }

    @Test func allShownAlreadyOpensNothing() async throws {
        try await ask(["a", "b"])
        let lookups = f.lookups
        try f.send(["ids": Fixture.ids("b", "asking", "a")])
        #expect(f.lookups == lookups && f.tab.remote?.notice == nil)
        #expect(f.statuses == [.ok, .ok])
        #expect(try f.results(1).map(\.state) == ["shown", "shown", "shown"])
        #expect(f.opened.count == 2)
    }
}
