// ProgramCloseTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `pane close` and `tab close` in a remote terminal: `pane.close` takes away the Tab that the asking
/// terminal opened with `pane split` or `tab new`, and nothing else.
@MainActor
struct ProgramCloseTests {
    private typealias F = ProgramShowFixture

    private func fixture(_ terminals: TerminalInfo...) -> F {
        let f = F()
        f.serve(terminals.isEmpty ? [ProgramSplitTests.pane("theirs")] : terminals)
        return f
    }

    private func split(_ f: F, _ id: String = "theirs") async throws -> TabRuntime {
        try await f.ask(["ids": F.ids(id), "placement": .string("right")])
        return try #require(f.opened.first { $0.remote?.terminalID == id })
    }

    /// Whether Batty says that it closed the Tab of `id`.
    private func close(_ f: F, _ id: String = "theirs") throws -> Bool {
        try f.send(ChannelRequest.validate(try ChannelRequest(verb: ChannelVerb.paneClose.rawValue, args: ["ids": F.ids(id)]).encoded()))
        let answer = try #require(f.answers.last)
        #expect(answer.status == .ok)
        return try #require(answer.result(as: ChannelPaneClosed.self)).closed
    }

    private func tabs(_ f: F) -> [UUID] { f.store.windows.flatMap(\.sessions).flatMap { $0.tree.allPanes }.flatMap(\.tabs).map(\.id) }

    /// A Tab that wasn't opened by the asking terminal's request.
    private func add(_ f: F, server: RemoteServerRef = F.server, openedFor: String?) throws -> TabRuntime {
        var spec = RemoteTabSpec(server: server, request: .attach(terminalID: "theirs", role: .controller), channel: FakeRemoteChannel(), clock: f.clock)
        spec.openedFor = openedFor
        return try #require(f.pane.addRemoteTab(spec, select: false))
    }

    @Test func itClosesThePaneItsTerminalOpened() async throws {
        let f = fixture()
        let before = tabs(f)
        _ = try await split(f)
        #expect(f.session.tree.allPanes.count == 2)
        #expect(try close(f))
        #expect(f.session.tree.allPanes.map(\.id) == [f.pane.id] && tabs(f) == before)

        try await f.askForTab()
        #expect(tabs(f).count == before.count + 1)
        #expect(try close(f))
        #expect(tabs(f) == before)
        #expect(try !close(f), "it is gone already")
        #expect(tabs(f) == before)
    }

    @Test func aTabTheUserAddedStays() async throws {
        let f = fixture()
        let opened = try await split(f)
        let pane = try #require(f.session.tree.allPanes.first { $0.id != f.pane.id })
        let added = TabRuntime(hostBridgeFactory: .disabled)
        pane.tabs.append(added)
        #expect(try close(f))
        #expect(pane.tabs.map(\.id) == [added.id] && !tabs(f).contains(opened.id))
        #expect(f.session.tree.allPanes.count == 2)
    }

    @Test func anotherTerminalsPaneIsNotClosed() async throws {
        let f = fixture()
        let other = try add(f, openedFor: "another")
        #expect(try !close(f))
        #expect(tabs(f).contains(other.id))
    }

    @Test func aTabTheUserOpenedIsNotClosed() async throws {
        let f = fixture()
        let own = try add(f, openedFor: nil)
        #expect(try !close(f))
        #expect(try !close(f, "asking"))
        #expect(tabs(f).contains(own.id) && tabs(f).contains(f.tab.id))

        // Also when the program asked to show it and the user allowed that.
        let g = fixture(F.terminal(parent: "asking"))
        let allowed = try await split(g, allowing: true)
        #expect(try !close(g))
        #expect(tabs(g).contains(allowed.id))
    }

    /// A split that came with a question, for example because of a sign-in, is still a split.
    @Test func aSplitTheUserAllowedIsClosed() async throws {
        let f = fixture(ProgramSplitTests.pane("theirs") { $0.lastControlledAt = F.created })
        let opened = try await split(f, allowing: true)
        #expect(try close(f))
        #expect(!tabs(f).contains(opened.id))
    }

    private func split(_ f: F, allowing: Bool) async throws -> TabRuntime {
        try await f.ask(["placement": .string("right")])
        try await f.allow()
        return try #require(f.opened.first)
    }

    @Test func aMovedTabIsFound() async throws {
        let f = fixture()
        let opened = try await split(f)
        let pane = try #require(f.session.tree.allPanes.first { $0.id != f.pane.id })
        pane.tabs.append(TabRuntime(hostBridgeFactory: .disabled))
        pane.tabs.removeAll { $0.id == opened.id }
        let there = f.front.tree.allPanes[0]
        there.tabs.append(opened)
        #expect(try close(f))
        #expect(there.tabs.count == 1 && !tabs(f).contains(opened.id))
        #expect(f.store.windows[0].selectedSessionID == f.front.id)
    }

    @Test func anotherServersTerminalWithTheSameIDIsNotClosed() throws {
        let f = fixture()
        let other = try add(f, server: F.otherServer, openedFor: "asking")
        #expect(try !close(f))
        #expect(tabs(f).contains(other.id))
    }

    @Test func aTabThatNowShowsAnotherTerminalIsNotClosed() async throws {
        let f = fixture()
        let opened = try await split(f)
        opened.remote?.apply(RemoteTerminalSnapshot(terminalID: "newer", connection: .live(.controller)))
        #expect(try !close(f))
        #expect(tabs(f).contains(opened.id))
    }

    /// The Pane that this terminal opened has opened one itself.
    @Test func whatItsOwnPaneOpenedIsNotClosed() async throws {
        let f = fixture()
        _ = try await split(f)
        var spec = RemoteTabSpec(server: F.server, request: .attach(terminalID: "grandchild", role: .controller), channel: FakeRemoteChannel(), clock: f.clock)
        spec.openedFor = "theirs"
        let grandchild = try #require(f.pane.addRemoteTab(spec, select: false))
        #expect(try !close(f, "grandchild"))
        #expect(try close(f))
        #expect(tabs(f).contains(grandchild.id))
    }

    @Test func neverRefusesIt() async throws {
        let f = fixture()
        let opened = try await split(f)
        try f.send(ChannelRequest.validate(try ChannelRequest(verb: "pane.close", args: ["ids": F.ids("theirs")]).encoded()), policy: .never)
        #expect(f.statuses.last == .off)
        #expect(tabs(f).contains(opened.id))
    }

    /// Reconnect Last Remote Terminal has nothing to offer for a terminal that ended.
    @Test func itIsNotOfferedAgain() async throws {
        let f = fixture()
        let live = RemoteTerminalSnapshot(terminalID: "theirs", connection: .live(.controller))
        try await split(f).remote?.apply(live)
        #expect(try close(f))
        #expect(f.store.lastClosedRemoteTab == nil && f.store.remoteTabsClosingUnrecorded.isEmpty)
        // The same Tab, closed on this Mac.
        let again = try await split(f)
        again.remote?.apply(live)
        f.store.closeTab(id: again.id)
        #expect(f.store.lastClosedRemoteTab?.terminalID == "theirs")
    }

    @Test func nothingIsAsked() async throws {
        let f = fixture()
        let opened = try await split(f)
        opened.remote?.apply(RemoteTerminalSnapshot(terminalID: "theirs", connection: .live(.controller)))
        let bells = f.store.bellFeed.entries.count, lookups = f.lookups
        #expect(try close(f))
        #expect(f.question == nil && f.store.windows[0].pendingCloseRequest == nil)
        #expect(f.store.bellFeed.entries.count == bells && f.lookups == lookups)
    }
}
