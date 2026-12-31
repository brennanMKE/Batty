// DisconnectTabTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import SwiftUI
import Testing

/// Disconnect only closes a remote Tab. It never ends a terminal, asks the
/// server nothing about one that runs and closes no local Tab (#1331).
@MainActor
struct DisconnectTabTests {
    private static let optionCommandW = ShortcutBinding(key: "w", modifiers: SwiftUI.EventModifiers([.command, .option]).rawValue)

    private func action(_ f: RemoteCreateFixture) -> ShortcutAction? {
        BattyShortcuts.action(for: Self.optionCommandW, in: ShortcutsStore(userDefaults: f.defaults), isOpen: f.store.isShortcutGateOpen)
    }

    @Test(arguments: [TerminalRole.controller, .observer])
    func theKeyClosesTheTabAndAsksTheServerNothing(role: TerminalRole) async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 1, controller: "This Mac")))
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: role)
        tab.needsConfirmCloseOverride = true
        // An observer asks once who has control, on a thread of its own.
        if role == .observer { #expect(await channel.calls.next().map(RemoteFinishing.isList) == true) }
        let asked = channel.calls.buffered.count

        BattyShortcuts.perform(try #require(action(f)), in: f.window, appStore: f.store)
        #expect(!f.firstPane.tabs.contains { $0.id == tab.id })
        #expect(f.window.pendingCloseRequest == nil && f.window.pendingRemoteEnd == nil)
        #expect(f.store.remoteEndsInFlight.isEmpty)
        #expect(channel.calls.buffered.count == asked)
        #expect(tab.remoteBridge?.serverEnd == nil, "none is sent later either")
        #expect(f.store.lastClosedRemoteTab?.terminalID == "t1", "Reconnect Last brings it back")
    }

    @Test func itBeepsOnALocalTab() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        f.store.terminateHandler = {}
        f.firstPane.addTab()
        let tabs = f.firstPane.tabs.map(\.id)
        let local = try #require(f.firstPane.activeTab)
        let action = try #require(action(f), "consumed, so the key never reaches File › Close All")
        #expect(action == .disconnectRemoteTab)
        BattyShortcuts.perform(action, in: f.window, appStore: f.store)
        #expect(!f.store.disconnectRemoteTab(in: f.window), "false, so the caller beeps")
        #expect(!f.store.disconnectTab(id: local.id))
        #expect(!f.window.disconnectTab(id: local.id))
        #expect(f.firstPane.tabs.map(\.id) == tabs)
        #expect(f.window.pendingCloseRequest == nil)
    }

    @Test func itFallsThroughWithTheGateClosed() {
        let f = RemoteCreateFixture(optIn: false)
        defer { f.tearDown() }
        #expect(action(f) == nil)
    }

    @Test func itClosesATabWhoseTerminalHasEnded() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let tab = try await RemoteFinishing.openLive(f, channel: FakeRemoteChannel(), role: .controller)
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .ended(exitCode: 0)))
        #expect(f.store.disconnectRemoteTab(in: f.window))
        #expect(!f.firstPane.tabs.contains { $0.id == tab.id })
    }

    /// A Tab in another Window than the one in front.
    @Test func itFindsTheTabInAnyWindow() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let other = f.store.openWindowRuntime(for: WindowID())
        let pane = try #require(other.selectedSession?.focusedTerminalPane)
        let spec = RemoteTabSpec(server: RemoteFinishing.server, request: .attach(terminalID: "t1", role: .observer), channel: FakeRemoteChannel(), clock: TestClock())
        let tab = try #require(f.store.openRemoteTerminal(spec, inPaneID: pane.id))
        #expect(f.store.disconnectTab(id: tab.id))
        #expect(!pane.tabs.contains { $0.id == tab.id })
    }

    @Test func theListsDisconnectOnlyDisconnects() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        f.store.remoteCalls = FakeTargetedGatewayCalls()
        f.store.remoteTerminalRegistry = f.store.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: nil)
        let channel = FakeRemoteChannel()
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        let local = f.firstPane.tabs[0]
        let model = RemoteTerminalListModel.live(store: f.store, window: f.window)
        func disconnect(_ tabID: UUID) async {
            let row = RemoteTerminalListModel.row(
                RemoteFinishing.info(observers: 0, controller: "This Mac"), server: RemoteFinishing.server,
                access: RemoteServerAccess(server: nil, device: nil, clientName: "batty"),
                open: [OpenRemoteTab(pin: RemoteFinishing.server.pin, terminalID: "t1", tabID: tabID, isController: true)], now: Date(timeIntervalSince1970: 0))
            await model.perform(.disconnect, row: row, server: RemoteFinishing.server)
        }
        await disconnect(local.id)
        try #require(f.firstPane.tabs.contains { $0.id == local.id }, "not the close of any Tab, which may end one")
        await disconnect(tab.id)
        #expect(f.firstPane.tabs.map(\.id) == [local.id])
        #expect(!channel.calls.buffered.contains(where: RemoteFinishing.isTerminate))
        #expect(tab.remoteBridge?.serverEnd == nil)
    }

    @Test func thePalettesDisconnectOnlyDisconnects() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let channel = FakeRemoteChannel()
        let tab = try await RemoteFinishing.openLive(f, channel: channel, role: .controller)
        tab.needsConfirmCloseOverride = true
        var view = CommandPaletteView(isPresented: .constant(true), store: f.store)
        view.remoteMenuState = { f.store.remoteMenuState() }
        let command = try #require(view.allCommands.first { $0.id == "remote.disconnect" })
        let key = ShortcutsStore.shared.binding(for: .disconnectRemoteTab)
        #expect(command.keyHint == (key.isUnbound ? nil : key.displayString))
        command.action()
        #expect(f.firstPane.tabs.count == 1 && !f.firstPane.tabs.contains { $0.id == tab.id })
        #expect(!channel.calls.buffered.contains(where: RemoteFinishing.isTerminate))
        #expect(tab.remoteBridge?.serverEnd == nil)

        f.store.terminateHandler = {}
        view.dispatch(.disconnectRemoteTab)
        #expect(f.firstPane.tabs.count == 1, "the Tab in front is local now")
    }

    /// End comes before Disconnect in the catalog, so it runs on a key that both have.
    @Test func thePaletteShowsNoKeyForDisconnectWhileAnotherActionRunsOnIt() async throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        _ = try await RemoteFinishing.openLive(f, channel: FakeRemoteChannel(), role: .controller)
        let shortcuts = ShortcutsStore(userDefaults: f.defaults)
        func hint(_ id: String) throws -> String? {
            var view = CommandPaletteView(isPresented: .constant(true), store: f.store)
            view.remoteMenuState = { f.store.remoteMenuState() }
            view.shortcuts = shortcuts
            return try #require(view.allCommands.first { $0.id == id }).keyHint
        }
        let shown = Self.optionCommandW.displayString
        #expect(try hint("remote.disconnect") == shown)
        #expect(try hint("remote.end") == nil)

        shortcuts.setBinding(Self.optionCommandW, for: .endRemoteTerminal)
        #expect(action(f) == .endRemoteTerminal)
        #expect(try hint("remote.end") == shown)
        #expect(try hint("remote.disconnect") == nil, "the key ends the terminal")

        shortcuts.setBinding(.unbound, for: .endRemoteTerminal)
        shortcuts.setBinding(Self.optionCommandW, for: .switchSession)
        #expect(action(f) == .disconnectRemoteTab)
        #expect(try hint("remote.disconnect") == shown, "Disconnect comes before Switch Session")
    }

    /// The close of any Tab may ask or end something, so what is titled
    /// Disconnect in these two never goes through it.
    @Test(arguments: ["Views/CommandPaletteView.swift", "Views/RemoteTerminals/RemoteTerminalListModel.swift"])
    func theListAndThePaletteDontCallTheCloseOfAnyTab(path: String) throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/BattyKit", directoryHint: .isDirectory)
        let text = try String(contentsOf: sources.appending(path: path), encoding: .utf8)
        #expect(text.contains("store.disconnectTab(id: tabID)"))
        #expect(!text.contains("requestCloseTab("))
    }

    /// Tab opened over a remote Tab, then the focus moved to another one.
    @Test func disconnectChosenInAnOpenMenuNeedsTheSameTab() async throws {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let commands = BattyCommands(model: f.model, store: f.store)
        let shown = f.model.snapshot.focusedTabID
        let tab = try await RemoteFinishing.openLive(f.remote, channel: FakeRemoteChannel(), role: .controller)
        #expect(shown != tab.id)
        #expect(!commands.disconnectTab(shownFor: shown, in: f.window, event: nil))
        #expect(f.remote.firstPane.tabs.contains { $0.id == tab.id })
        #expect(commands.disconnectTab(shownFor: shown, in: f.window, event: MenuTrackingFixture.keyDown(at: 101)), "a key acts on the current Tab")
        #expect(!f.remote.firstPane.tabs.contains { $0.id == tab.id })
    }
}
