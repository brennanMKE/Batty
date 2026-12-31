// BattyCommandsObservationTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Observation
import SwiftUI
import Testing

@MainActor
struct BattyCommandsObservationTests {
    private static func bell() -> BellFeedEntry {
        BellFeedEntry(timestamp: Date(), windowID: UUID(), sessionID: UUID(), paneID: UUID(), tabID: UUID(), surfaceID: UUID(), message: nil, seen: false)
    }

    @Test func bodyReadsOnlyTheSnapshot() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let commands = BattyCommands(model: f.model, store: f.store)
        let flag = MenuChangeFlag()
        withObservationTracking { _ = commands.body } onChange: { flag.fired = true }

        f.remote.firstPane.tabs[0].receiveTitleChange("one")
        f.store.bellFeed.record(Self.bell())
        f.window.addSession()
        f.store.remoteServerDirectory.noteCreateRefused(pin: "aa11")
        f.shortcuts.resetAllToDefaults()
        #expect(!flag.fired)

        f.turns.runOne()
        #expect(flag.fired, "a new snapshot updates the menu bar")
    }

    /// An agent sets a title several times a second (#1205). `body` holds every
    /// menu, the Theme items included.
    @Test func aTitleDoesNotRunTheBody() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let commands = BattyCommands(model: f.model, store: f.store)
        let flag = MenuChangeFlag()
        withObservationTracking { _ = commands.body } onChange: { flag.fired = true }

        f.remote.firstPane.tabs[0].receiveTitleChange("working")
        f.turns.runOne()
        #expect(f.model.tabRows.first?.title == "working")
        #expect(!flag.fired)

        f.store.renameSession(id: f.window.sessions[0].id, to: "Mine")
        f.turns.runOne()
        #expect(f.model.sessionRows.first?.title == "Mine")
        #expect(!flag.fired)

        f.store.bellFeed.record(Self.bell())
        f.turns.runOne()
        #expect(flag.fired, "a bell enables items, so it runs the body")
    }

    @Test func aTabItemFollowsItsTitle() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let item = TabMenuItem(model: f.model, index: 0, modifiers: .command, select: { _ in })
        let flag = MenuChangeFlag()
        withObservationTracking { _ = item.body } onChange: { flag.fired = true }
        f.remote.firstPane.tabs[0].receiveTitleChange("working")
        #expect(!flag.fired)
        f.turns.runOne()
        #expect(flag.fired)
    }

    @Test func aSessionItemFollowsItsTitle() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let item = SessionMenuItem(model: f.model, index: 0, modifiers: .command, select: { _ in })
        let flag = MenuChangeFlag()
        withObservationTracking { _ = item.body } onChange: { flag.fired = true }
        f.store.renameSession(id: f.window.sessions[0].id, to: "Mine")
        #expect(!flag.fired)
        f.turns.runOne()
        #expect(flag.fired)
    }

    /// File opened over a remote Tab, then the focus moved to another one.
    @Test func endChosenInAnOpenMenuDoesNothingToAnotherTab() async throws {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let commands = BattyCommands(model: f.model, store: f.store)
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 0, controller: "This Mac")))
        let local = f.remote.firstPane.tabs[0]
        f.menus.begin(f.menus.main)
        let shown = f.model.snapshot.focusedTabID
        #expect(shown == local.id)
        let tab = try await RemoteFinishing.openLive(f.remote, channel: channel, role: .controller)
        #expect(f.remote.firstPane.activeTabID == tab.id)
        f.turns.runOne()
        #expect(f.model.snapshot.focusedTabID == shown, "the open menu still shows the first Tab")

        #expect(commands.endRemoteTerminal(shownFor: shown, in: f.window, event: nil) == nil)
        f.menus.end(f.menus.main)
        let returnKey = MenuTrackingFixture.keyDown(at: 99)
        #expect(commands.endRemoteTerminal(shownFor: shown, in: f.window, event: returnKey) == nil)
        #expect(!channel.calls.buffered.contains(where: RemoteFinishing.isTerminate))
    }

    @Test func endShortcutRightAfterATabChangeActsOnTheCurrentTab() async throws {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let commands = BattyCommands(model: f.model, store: f.store)
        let channel = FakeRemoteChannel()
        channel.reply(RemoteFinishing.listing(RemoteFinishing.info(observers: 0, controller: "This Mac")))
        let shown = f.model.snapshot.focusedTabID
        let tab = try await RemoteFinishing.openLive(f.remote, channel: channel, role: .controller)
        #expect(f.model.snapshot.focusedTabID == shown, "the snapshot is a turn behind")
        #expect(shown != tab.id)

        let key = MenuTrackingFixture.keyDown(at: 101)
        let task = try #require(commands.endRemoteTerminal(shownFor: shown, in: f.window, event: key))
        await task.value
        let call = await channel.calls.next(where: RemoteFinishing.isTerminate)
        #expect(call == .terminate(RemoteFinishing.server.target, id: "t1"))
    }

    @Test func closeChosenInAnOpenMenuNeedsTheSameTab() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let commands = BattyCommands(model: f.model, store: f.store)
        let pane = f.remote.firstPane
        for tab in pane.tabs { tab.needsConfirmCloseOverride = false }
        let shown = f.model.snapshot.focusedTabID
        let added = pane.addTab()
        added.needsConfirmCloseOverride = false
        commands.closeFocusedTab(shownFor: shown, in: f.window, event: nil)
        #expect(pane.tabs.count == 2)
        commands.closeFocusedTab(shownFor: shown, in: f.window, event: MenuTrackingFixture.keyDown(at: 101))
        #expect(pane.tabs.map(\.id) == [shown].compactMap(\.self), "⌘W closed the current Tab")
    }

    @Test func sessionItemsNeedTheSameSession() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let commands = BattyCommands(model: f.model, store: f.store)
        let shown = f.model.snapshot.selectedSessionID
        #expect(commands.sessionIsCurrent(shown, in: f.window, event: nil))
        f.window.addSession()
        #expect(!commands.sessionIsCurrent(shown, in: f.window, event: nil))
        #expect(commands.sessionIsCurrent(shown, in: f.window, event: MenuTrackingFixture.keyDown(at: 101)))
    }

    @Test func sessionRowSelectsItsSessionAfterTheOrderChanged() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let first = f.window.sessions[0]
        f.window.addSession()
        let before = f.window.sessions.map(\.id)
        f.window.moveSessions(fromOffsets: IndexSet(integer: 0), toOffset: 2)
        #expect(f.window.sessions.map(\.id) == before.reversed())
        #expect(f.window.selectedSessionID != first.id)
        BattyCommands.selectSession(first.id, in: f.window)
        #expect(f.window.selectedSessionID == first.id)
    }

    @Test func rowForAClosedSessionDoesNothing() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        f.window.addSession()
        let selected = f.window.selectedSessionID
        BattyCommands.selectSession(UUID(), in: f.window)
        BattyCommands.selectSession(nil, in: f.window)
        BattyCommands.selectSession(selected, in: nil)
        #expect(f.window.selectedSessionID == selected)
    }

    @Test func tabRowSelectsItsTabAfterTheOrderChanged() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let pane = f.remote.firstPane
        let first = pane.tabs[0]
        pane.addTab()
        pane.tabs.swapAt(0, 1)
        #expect(pane.activeTabID != first.id)
        BattyCommands.selectTab(first.id, in: f.window)
        #expect(pane.activeTabID == first.id)
    }

    @Test func rowForAClosedTabDoesNothing() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let pane = f.remote.firstPane
        pane.addTab()
        let active = pane.activeTabID
        BattyCommands.selectTab(UUID(), in: f.window)
        BattyCommands.selectTab(nil, in: f.window)
        #expect(pane.activeTabID == active)
    }
}
