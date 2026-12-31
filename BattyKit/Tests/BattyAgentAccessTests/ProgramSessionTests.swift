// ProgramSessionTests.swift

import AppKit
@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `new` in a remote terminal: `session.new` makes a Session with the terminal that the asking one
/// just started on its server, and with nothing of this Mac.
@MainActor
struct ProgramSessionTests {
    private typealias F = ProgramShowFixture

    private func fixture(_ terminals: TerminalInfo...) -> F {
        let f = F()
        f.serve(terminals.isEmpty ? [ProgramSplitTests.pane("theirs", kind: "shell")] : terminals)
        return f
    }

    private func ask(_ f: F, _ id: String = "theirs") async throws {
        try f.send(F.request(for: .sessionNew, ["ids": F.ids(id)]))
        await f.lookedUp()
    }

    private func new(_ f: F) -> SessionRuntime? { f.store.windows.flatMap(\.sessions).first { $0 !== f.front && $0 !== f.session } }

    @Test func itOpensASessionWithThatTerminal() async throws {
        let f = fixture()
        let bells = f.store.bellFeed.entries.count
        try await ask(f)
        let session = try #require(new(f))
        let tab = try #require(session.tree.allPanes.first?.tabs.first)
        #expect(session.tree.allPanes.count == 1 && session.tree.allPanes[0].tabs.count == 1)
        #expect(tab.openedFor == "asking" && tab.remote?.onProgramRequest != nil)
        #expect(tab.remoteBridge?.persistedRecord?.terminalID == "theirs" && tab.remoteBridge?.persistedRecord?.role == .controller)
        #expect(f.statuses == [.ok] && f.tab.remote?.notice == nil && f.store.bellFeed.entries.count == bells)
        let shown = try f.shown()
        #expect(shown.sessionID == session.id && shown.tabID == tab.id && shown.paneID == session.tree.allPanes[0].id)
        #expect(shown.role == "controller" && shown.focused == false)
        #expect(f.opened.isEmpty, "the asking Session is as it was")
    }

    @Test func itOpensInTheAskingWindow() async throws {
        let f = fixture()
        let (first, second) = (f.store.windows[0], f.store.openWindowRuntime(for: WindowID()))
        f.pane.tabs.removeAll { $0.id == f.tab.id }
        try #require(second.sessions.first).tree.allPanes[0].tabs.append(f.tab)
        try await ask(f)
        let made = try #require(try f.shown().sessionID)
        #expect(second.sessions.count == 2 && second.sessions.last?.id == made)
        #expect(first.sessions.map(\.id) == [f.front.id, f.session.id])
    }

    /// "elsewhere": in another app, and the keys come back to that server.
    @Test(arguments: ["typing", "elsewhere", "text", "local"])
    func itIsSelectedOnlyWhileTheFocusIsOnThatServer(user: String) async throws {
        let k = ProgramKeyboardFixture()
        defer { k.close() }
        k.f.serve([ProgramSplitTests.pane("theirs", kind: "shell")])
        switch user {
        case "elsewhere": k.isActive = false
        case "text": k.holder = .text
        case "local": k.f.pane.activeTabID = k.f.before.id
        default: break
        }
        try await ask(k.f)
        let session = try #require(new(k.f))
        #expect(try k.f.shown().focused == (["typing", "elsewhere"].contains(user)))
        #expect(k.window.selectedSessionID == (["typing", "elsewhere"].contains(user) ? session.id : k.f.session.id))
        #expect(k.activated == 0)
    }

    @Test func battyNeverComesForward() async throws {
        let k = ProgramKeyboardFixture()
        defer { k.close() }
        k.f.serve([ProgramSplitTests.pane("theirs", kind: "shell"), ProgramSplitTests.pane("second", kind: "shell")])
        try await ask(k.f)
        k.isActive = false
        try await ask(k.f, "second")
        #expect(k.f.statuses == [.ok, .ok] && k.activated == 0)
    }

    @Test func aSeventhFocusOpensItUnselected() async throws {
        let k = ProgramKeyboardFixture()
        defer { k.close() }
        let ids = (1...7).map { "new\($0)" }
        k.f.serve(ids.map { ProgramSplitTests.pane($0, kind: "shell") })
        for (index, id) in ids.enumerated() {
            k.window.selectedSessionID = k.f.session.id
            try await ask(k.f, id)
            #expect(try k.f.shown(index).focused == (index < 6))
        }
        #expect(k.window.selectedSessionID == k.f.session.id && k.window.sessions.count == 9)
    }

    @Test func aTerminalOfAnotherParentIsRefused() async throws {
        for terminal in [F.terminal(), F.terminal(parent: "asking"), ProgramSplitTests.pane("theirs") { $0.parent = "another" }] {
            let f = fixture(terminal)
            try await ask(f)
            #expect(f.statuses == [.failed] && new(f) == nil)
            #expect(f.answers[0].message == "that terminal isn't a new one that this terminal started")
        }
        // Also one that this Session shows already.
        let f = fixture()
        try await f.askForTab()
        try await ask(f)
        #expect(f.statuses == [.ok, .failed] && new(f) == nil)
    }

    @Test func aControlledTerminalIsRefused() async throws {
        let changes: [(inout TerminalInfo) -> Void] = [
            { $0.controller = "This Mac" }, { $0.controlledBy = .device(name: "This Mac", keyHash: F.myKey) }, { $0.lastControlledAt = F.created },
        ]
        for change in changes {
            let f = fixture(ProgramSplitTests.pane("theirs", change))
            try await ask(f)
            #expect(f.statuses == [.failed] && new(f) == nil)
        }
    }

    @Test func noLocalShellStarts() async throws {
        let f = fixture()
        try await ask(f)
        let tabs = try #require(new(f)).tree.allPanes.flatMap(\.tabs)
        #expect(tabs.count == 1 && tabs.allSatisfy { $0.remote?.server.pin == F.server.pin && $0.localFolder == nil })
    }

    /// A folder with a name, color and symbol on this Mac says nothing about the server's of the same path.
    @Test func noFolderOfThisMacIsLookedUp() async throws {
        let f = fixture()
        let (cache, window) = (f.store.windows[0].nameCache, f.store.windows[0])
        cache.record(path: "/srv/website", name: "Secret client")
        cache.recordColor(path: "/srv/website", colorIndex: SessionColor.pink.rawValue)
        cache.recordSymbol(path: "/srv/website", symbolName: "lock")
        try await ask(f)
        let session = try #require(new(f))
        #expect(session.title == "Session \(window.sessions.count)" && !session.titleOverride)
        #expect(session.colorIndex != SessionColor.pink.rawValue && session.sessionSymbolName == nil && session.titleFolder == nil)
    }

    @Test func itCountsAsANewPane() async throws {
        let ids = (1...11).map { "new\($0)" }
        let f = fixture()
        f.serve(ids.map { ProgramSplitTests.pane($0, kind: "shell") })
        for id in ids { try await ask(f, id) }
        #expect(f.statuses == Array(repeating: .ok, count: 10) + [.failed])
        #expect(f.answers.last?.message?.contains("too many new Panes and Tabs") == true)
        #expect(f.store.windows[0].sessions.count == 12)
    }

    @Test func theAskingTerminalCanCloseIt() async throws {
        let f = fixture()
        try await ask(f)
        try f.send(ChannelRequest.validate(ChannelRequest(verb: "pane.close", args: ["ids": F.ids("theirs")]).encoded()))
        #expect(f.answers.last?.result(as: ChannelPaneClosed.self)?.closed == true)
        #expect(new(f) == nil && f.store.windows[0].sessions.map(\.id) == [f.front.id, f.session.id])
    }

    @Test func neverRefusesIt() async throws {
        let f = fixture()
        try f.send(F.request(for: .sessionNew, [:]), policy: .never)
        #expect(f.statuses == [.off] && f.lookups == 0 && new(f) == nil)
    }
}
