// ProgramShowSeveralTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import GhosttyTerminal
import Testing

/// One `terminal.show` for several terminals: one lookup, one question, Panes stacked on the right
/// (#1330).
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

    // MARK: - The question

    @Test func oneRequestOneLookupOneQuestionOneBell() async throws {
        try await ask(["a", "b", "c"], reason: "three agents wait")
        #expect(f.lookups == 1)
        #expect(f.answers.isEmpty)
        let question = try #require(f.question)
        #expect(question.kind == .show(terminalIDs: ["a", "b", "c"]))
        #expect(question.title == "A program on cameron wants to show 3 terminals")
        #expect(question.groups.map(\.title) == ["Claude: a", "Claude: b", "Claude: c"])
        #expect(question.groups.allSatisfy { $0.rows.map(\.label) == ["You can", "Says it runs", "Folder", "Started"] })
        #expect(f.block(1)["You can"] == "Type in it")
        #expect(f.block(1)["Folder"] == "/srv/b")
        #expect(f.block(1)["Started"]?.hasSuffix(", from this terminal") == true)
        #expect(question.rows.map(\.label) == ["Opens", "The program says"])
        #expect(question.rows.map(\.after) == ["In 3 new Panes to the right, one below the other", "three agents wait"])
        #expect(question.note == "Closing a Pane doesn't end its terminal. Check what each one shows before you type a password or approve anything.")
        #expect(f.store.bellFeed.entries.map(\.message) == ["A program on cameron asks to show 3 terminals"])
        f.expectNothingOpened()
    }

    // MARK: - Opening

    @Test func allowOpensThemInAColumn() async throws {
        try await ask(["b", "a", "c"])
        try await f.allow()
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
        }
        #expect(f.tab.remote?.notice == nil)
    }

    @Test func withoutASplitTheyAreTabsInOrder() async throws {
        try await ask(["b", "a", "c"], placement: nil)
        #expect(f.row("Opens") == "In 3 new Tabs beside this one")
        #expect(f.question?.note?.hasPrefix("Closing a Tab doesn't end its terminal.") == true)
        try await f.allow()
        #expect(f.session.tree.allPanes.count == 1)
        #expect(f.pane.tabs.map { $0.remote?.terminalID } == [nil, "asking", "b", "a", "c", nil])
    }

    /// Room for two Panes of 8 rows.
    @Test func aLowPaneStacksTheRestAsTabsAsTheQuestionSaid() async throws {
        f.tab.terminal.terminalDidResize(TerminalGridMetrics(columns: 80, rows: 16, widthPixels: 800, heightPixels: 320, cellWidthPixels: 10, cellHeightPixels: 20))
        await awaitTerminalStatePublish { f.tab.terminal.surfaceSize?.rows == 16 }
        try await ask(["a", "b", "c", "d"])
        #expect(f.row("Opens") == "In 2 new Panes to the right, one below the other. The last one has 3 Tabs.")
        try await f.allow()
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
        try await f.allow()
        #expect(f.opened.count == 2)
        #expect(window.selectedSessionID == selected)
        #expect(f.pane.activeTabID == active)
        #expect(f.session.tree.focusedPaneID == focused)
    }

    // MARK: - Some can't be shown

    @Test func eachBadIDIsNamedAndTheOthersAreAsked() async throws {
        var kind = Self.agent("kind")
        kind.state = .unknown("frozen")
        try await ask(["a", "gone", "ended", "kind"], listed: [Self.agent("a"), Self.agent("ended", state: .exited(code: 1)), kind])
        #expect(f.question?.title == "A program on cameron wants to show another terminal")
        #expect(f.question?.groups.map(\.title) == ["Claude: a", "gone", "ended", "kind"])
        #expect(f.row("Opens") == "In a new Pane to the right")
        #expect((1...3).map { f.block($0) } == [
            ["Not shown": "cameron doesn't list it, or this Mac may not see it"], ["Not shown": "It has ended"],
            ["Not shown": "This version of Batty doesn't know its kind"],
        ])
        try await f.allow()
        #expect(openedIDs == ["a"])
        #expect(f.statuses == [.ok])
        let results = try f.results()
        #expect(results.map(\.terminalID) == ["a", "gone", "ended", "kind"])
        #expect(results.map(\.state) == ["opened", "notShown", "notShown", "notShown"])
        #expect(results.map(\.reason) == [nil, "notListed", "ended", "unknownKind"])
        #expect(results[1].message == ChannelTerminalShow.notListedMessage)
        // The question said so already.
        #expect(f.tab.remote?.notice == nil)
    }

    @Test func noneLeftAsksNothing() async throws {
        try await ask(["gone", "ended"], listed: [Self.agent("ended", state: .exited(code: 1))])
        #expect(f.question == nil && f.store.bellFeed.entries.isEmpty && !f.offers.isBusy)
        #expect(f.statuses == [.failed])
        #expect(f.answers.first?.message == "gone: there is no such terminal, or this Mac may not see it; ended: that terminal has ended")
        f.expectNothingOpened()
    }

    // MARK: - Shown already

    @Test func oneShownAlreadyIsLeftWhereItIs() async throws {
        try await ask(["a", "asking", "b"], listed: [Self.agent("a"), Self.agent("b"), Self.agent("asking")])
        #expect(f.question?.title == "A program on cameron wants to show 2 terminals")
        #expect(f.block(1) == ["Open already": "In this Session. It stays there, and you can type in it."])
        try await f.allow()
        #expect(openedIDs == ["a", "b"])
        let results = try f.results()
        #expect(results.map(\.state) == ["opened", "shown", "opened"])
        #expect(results[1].tabID == f.tab.id && results[1].paneID == f.pane.id)
    }

    @Test func allShownAlreadyAsksNothing() async throws {
        try await ask(["a", "b"])
        try await f.allow()
        let lookups = f.lookups
        try f.send(["ids": Fixture.ids("b", "asking", "a")])
        #expect(f.lookups == lookups && f.question == nil)
        #expect(f.statuses == [.ok, .ok])
        #expect(try f.results(1).map(\.state) == ["shown", "shown", "shown"])
        #expect(f.opened.count == 2)
    }

    @Test func oneOpenedByHandMeanwhileIsNotOpenedTwice() async throws {
        try await ask(["a", "b"])
        _ = f.pane.addRemoteTab(f.store.remoteTabSpecFactory(Fixture.server, .attach(terminalID: "a", role: .observer)), select: false)
        try await f.allow()
        #expect(openedIDs == ["a", "b"])
        #expect(try f.results().map(\.state) == ["shown", "opened"])
        #expect(try f.results()[0].role == "observer")
    }

    // MARK: - Changed before Allow

    @Test func oneThatEndedBeforeAllowIsNamedAndTheOthersOpen() async throws {
        try await ask(["a", "b", "c"])
        f.serve([Self.agent("a"), Self.agent("b", state: .exited(code: 0))])
        try await f.allow()
        #expect(openedIDs == ["a"])
        #expect(f.session.tree.allPanes.count == 2)
        #expect(try f.results().map(\.reason) == [nil, "ended", "notListed"])
        #expect(f.tab.remote?.notice == "Not opened: Claude: b (it has ended), Claude: c (cameron doesn't list it any more).")
    }

    @Test func aReplacedOneIsNotOpened() async throws {
        try await ask(["a", "b"])
        f.serve([Self.agent("a", command: "other"), Self.agent("b")])
        try await f.allow()
        #expect(openedIDs == ["b"])
        #expect(try f.results()[0].reason == "changed")
        #expect(f.tab.remote?.notice == "Not opened: Claude: a (it isn't the one you were asked about any more).")
    }

    @Test func aServerThatDoesNotAnswerAfterAllowOpensNoneOfThem() async throws {
        try await ask(["a", "b"])
        f.calls.answer("terminals", with: .failure(.belfry(.http(status: 500, message: "no"))))
        try await f.allow()
        #expect(f.statuses == [.failed])
        #expect(f.tab.remote?.notice == "The terminals couldn't be opened: cameron didn't answer.")
        f.expectNothingOpened()
    }

    // MARK: - Declined

    @Test func declineCountsForEach() async throws {
        try await ask(["a", "ended", "b"], listed: [Self.agent("a"), Self.agent("b"), Self.agent("ended", state: .exited(code: 0))])
        try f.decline()
        f.expectNothingOpened()
        await f.clock.advance(by: .seconds(61))
        for id in ["a", "b", "ended"] { try f.send(["ids": Fixture.ids(id)]) }
        #expect(f.statuses == [.declined, .declined, .declined, .declined])
        #expect(f.lookups == 1)
    }

    @Test func aDeclinedIDIsLeftOutAfterAMinute() async throws {
        try await ask(["a"])
        try f.decline()
        try f.send(["ids": Fixture.ids("a", "b")])
        #expect(f.statuses == [.declined, .declined])
        await f.clock.advance(by: .seconds(61))
        try await ask(["a", "b"])
        #expect(f.block(0) == ["Not shown": "You chose Don't Allow for it less than 10 minutes ago"])
        try await f.allow()
        #expect(openedIDs == ["b"])
        #expect(try f.results(2).map(\.reason) == ["declined", nil])
    }

    // MARK: - Another Session

    @Test func anotherSessionsTabIsNotToldToTheProgram() async throws {
        let theirs = try #require(f.front.tree.allPanes[0].addRemoteTab(
            f.store.remoteTabSpecFactory(Fixture.server, .attach(terminalID: "a", role: .controller)), select: false))
        theirs.remoteBridge?.start()
        theirs.remoteBridge?.handleResize(RemoteTerminalBridgeTests.grid)
        try await ask(["a", "b"])
        #expect(f.block(0)["You can"]?.contains("another Tab on this Mac") == true)
        try await f.allow()
        #expect(openedIDs == ["a", "b"])
        #expect(f.front.tree.allPanes[0].tabs.contains { $0.id == theirs.id })
        let text = String(decoding: try #require(f.bytes.first), as: UTF8.self)
        for secret in [theirs.id.uuidString, f.front.id.uuidString, "another Tab", "Other"] { #expect(!text.contains(secret), "\(secret)") }
    }
}
