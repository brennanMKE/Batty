// ProgramTabTests.swift

import AppKit
@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `tab new` in a remote terminal: `tab.new` opens the new terminal in a Tab of the asking Pane, by
/// the rules of `ProgramSplitTests`.
@MainActor
struct ProgramTabTests {
    private typealias F = ProgramShowFixture

    private func fixture(_ terminals: TerminalInfo...) -> F {
        let f = F()
        f.serve(terminals)
        return f
    }

    private static func pane(_ id: String = "theirs", kind: String? = "command", _ change: (inout TerminalInfo) -> Void = { _ in }) -> TerminalInfo {
        ProgramSplitTests.pane(id, kind: kind, change)
    }

    @Test func aNewTabOpensAtOnce() async throws {
        let f = fixture(Self.pane())
        let bells = f.store.bellFeed.entries.count
        try await f.askForTab()
        #expect(f.tab.remote?.notice == nil)
        #expect(f.statuses == [.ok])
        let opened = try #require(f.opened.first)
        #expect(f.opened.count == 1 && f.session.tree.allPanes.count == 1)
        let shown = try f.shown()
        #expect(shown == .init(terminalID: "theirs", tabID: opened.id, paneID: f.pane.id, role: "controller", isNew: true))
        let record = try #require(opened.remoteBridge?.persistedRecord)
        #expect(record.terminalID == "theirs" && record.role == .controller && record.agreedToControl)
        #expect(opened.remote?.onProgramRequest != nil)
        #expect(f.store.bellFeed.entries.count == bells)
        #expect(f.lookups == 1)
    }

    @Test func itIsTheLastTabAndSelected() async throws {
        let f = fixture(Self.pane())
        f.pane.activeTabID = f.tab.id
        try await f.askForTab()
        #expect(f.pane.tabs.map { $0.remote?.terminalID } == [nil, "asking", nil, "theirs"])
        #expect(f.pane.activeTabID == f.opened.first?.id)
    }

    @Test func inTheBackgroundTheSelectedTabStays() async throws {
        let f = fixture(Self.pane())
        f.pane.activeTabID = f.before.id
        try await f.askForTab(background: true)
        #expect(f.pane.tabs.last?.remote?.terminalID == "theirs")
        #expect(f.pane.activeTabID == f.before.id)
    }

    /// With the app's own terminal views and a real surface, in a window that was never on screen: the
    /// Tab gets a size in the action, its surface reports it, and the attach that lets the command
    /// start goes out. Nobody selects the Tab, and in one case its Session isn't in front either.
    @Test(arguments: [false, true])
    func aBackgroundTabThatNobodySeesConnects(isSessionInFront: Bool) async throws {
        let f = fixture(Self.pane())
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = TerminalHostStore.shared.hostView(forWindowID: f.store.windows[0].id)
        if isSessionInFront { f.store.windows[0].setSelectedSession(id: f.session.id) }
        let channel = FakeRemoteChannel()
        channel.offer([ServerCapability.streamIfUncontrolled])
        // The key that the scripted gateway says is this Mac's.
        let listed = Self.pane { $0.creator = .device(name: "This Mac", keyHash: "abc") }
        let info = ServerInfo(name: "cameron", serverVersion: "1", keyHash: F.server.pin, capabilities: [ServerCapability.streamIfUncontrolled])
        channel.reply { @Sendable call in
            switch call {
            case .terminals: .success(.terminals([listed]))
            case .info: .success(.info(info))
            default: .success(.done)
            }
        }
        f.store.remoteTabSpecFactory = { [clock = f.clock] server, request in
            RemoteTabSpec(server: server, request: request, channel: channel, clock: clock)
        }
        f.pane.activeTabID = f.tab.id
        try await f.askForTab(background: true)
        let opened = try #require(f.opened.first)
        defer {
            TerminalHostStore.shared.releaseTerminalView(forTabID: opened.id)
            window.contentView = nil
            window.close()
        }
        #expect(!window.isVisible && !TerminalHostStore.shared.isTabShown(opened.id))
        #expect(opened.terminalDelegate.hasAttachedSurface)
        let open = try #require(await channel.opens.next())
        #expect(open.terminalID == "theirs" && open.role == .controller && open.ifUncontrolled)
        let size = try #require(opened.remoteBridge?.lastViewport)
        #expect(size.columns > 40 && size.rows > 10)
        #expect(f.pane.activeTabID == f.tab.id)
    }

    @Test func theFocusedPaneAndTheSessionInFrontStay() async throws {
        let f = fixture(Self.pane("beside"), Self.pane())
        try await f.ask(["ids": F.ids("beside"), "placement": .string("right")])
        let asking = f.pane, beside = try #require(f.session.tree.allPanes.last)
        #expect(beside.id != asking.id)
        f.session.tree.focusedPaneID = beside.id
        try await f.askForTab()
        #expect(asking.tabs.last?.remote?.terminalID == "theirs")
        #expect(f.session.tree.focusedPaneID == beside.id)
        #expect(f.store.windows[0].selectedSessionID == f.front.id)
    }

    @Test(arguments: ProgramSplitTests.Lack.allCases.filter { ![.observeOnly, .asTab].contains($0) })
    func withoutAnyOneOfTheConditionsItOpensWithoutTheFocus(lack: ProgramSplitTests.Lack) async throws {
        let f = fixture(Self.pane { info in
            switch lack {
            case .anotherParent: info.parent = "another"
            case .noParent: info.parent = nil
            case .noLabel: info.labels = [:]
            case .controlled: info.controller = "This Mac"
            case .controlledByName: info.controlledBy = .device(name: "This Mac", keyHash: F.myKey)
            case .controlledBefore: info.lastControlledAt = F.created
            case .controlledBeforeByName: info.lastControlledBy = .device(name: "This Mac", keyHash: F.myKey)
            case .agents: info.labels.merge(["batty.name": "review", "batty.agent": "claude"]) { $1 }
            // The verb has no words for these.
            case .observeOnly, .asTab: break
            }
        })
        f.pane.activeTabID = f.before.id
        try await f.askForTab()
        #expect(f.tab.remote?.notice == nil && f.statuses == [.ok])
        #expect(f.pane.activeTabID == f.before.id)
        #expect(f.pane.tabs.map { $0.remote?.terminalID } == [nil, "asking", "theirs", nil])
        #expect(f.opened.first?.remoteBridge?.persistedRecord?.role == (lack.isOnlyWatched ? .observer : .controller))
    }

    @Test func aTabThatNeedsASignInOpensToWatch() async throws {
        let f = fixture(Self.pane())
        f.requireSignIn()
        f.pane.activeTabID = f.tab.id
        try await f.askForTab()
        #expect(f.tab.remote?.notice == nil && f.store.remoteSignInTask == nil)
        #expect(try f.shown().role == "observer")
        #expect(f.pane.activeTabID == f.opened.first?.id)
    }

    @Test func neverRefusesIt() async throws {
        let f = fixture(Self.pane())
        try f.send(F.tabRequest(), policy: .never)
        #expect(f.statuses == [.off])
        #expect(f.lookups == 0)
        f.expectNothingOpened()
    }

    @Test func splitsAndTabsShareTheLimit() async throws {
        let limit = AppStateStore.programSplitLimit
        let f = F()
        f.serve((0...limit).map { Self.pane("p\($0)") })
        for index in 0..<limit {
            if index.isMultiple(of: 2) { try await f.askForTab("p\(index)") }
            else { try await f.ask(["ids": F.ids("p\(index)"), "placement": .string("right")]) }
        }
        #expect(f.statuses == Array(repeating: .ok, count: limit))
        try await f.askForTab("p\(limit)")
        #expect(f.answers.last?.status == .failed)
        #expect(f.answers.last?.message == "too many new Panes and Tabs from this server; try again in 60 s")
        #expect(f.opened.count == limit && f.tab.remote?.notice == nil)

        let g = fixture(Self.pane())
        for index in 0..<RemoteRequestOffers.splitLimit {
            if index.isMultiple(of: 2) { try g.send(F.tabRequest()) } else { try g.send(["placement": .string("right")]) }
        }
        try g.send(F.tabRequest())
        #expect(g.statuses == [.busy])
        g.offers.withdraw()
        await g.lookedUp()
        g.expectNothingOpened()
    }

    /// What a program means by it can't be told from the request, so nothing is selected.
    @Test func terminalShowInATabSelectsNothing() async throws {
        for args in [[:], ["placement": .string("tab")]] as [[String: ChannelJSON]] {
            let f = fixture(Self.pane())
            f.pane.activeTabID = f.before.id
            try await f.ask(args)
            #expect(f.tab.remote?.notice == nil && f.statuses == [.ok])
            #expect(f.opened.count == 1 && f.pane.activeTabID == f.before.id)
        }
    }

    @Test func aCommandsTabStaysAfterItsEnd() async throws {
        let f = fixture(Self.pane(), Self.pane("shell", kind: "shell"))
        try await f.askForTab()
        try await f.askForTab("shell")
        let holds = f.pane.tabs.suffix(2).map { $0.holdsAfterExit && $0.terminal.renderedConfig.contains("wait-after-command = true") }
        #expect(holds == [true, false])
    }
}
