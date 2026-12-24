// MenuBarSnapshotTests.swift

@testable import BattyKit
import Foundation
import Testing

@MainActor
struct MenuBarSnapshotTests {
    private func snapshot(_ f: RemoteCreateFixture) -> MenuBarSnapshot {
        content(f).snapshot
    }

    private func content(_ f: RemoteCreateFixture) -> MenuBarContent {
        MenuBarContent.make(store: f.store, shortcuts: ShortcutsStore(userDefaults: f.defaults), isDark: true)
    }

    @Test func noWindowGivesDisabledItems() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        f.store.terminateHandler = {}
        f.store.removeWindow(id: f.window.id)
        let made = snapshot(f)
        #expect(!made.hasWindow)
        #expect(!made.hasSession)
        #expect(!made.hasTerminalPane)
        #expect(!made.newItemEnabled)
        #expect(!made.canFocusAdjacentPane)
        #expect(content(f).sessionRows.isEmpty)
        #expect(content(f).tabRows.isEmpty)
        #expect(!made.saveSession.isEnabled)
        #expect(made.closeEnabled, "Close still closes the Project Editor")
    }

    @Test func sessionAndTabRowsCarryIDs() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        f.window.addSession()
        f.window.selectSession(at: 0)
        f.firstPane.addTab()
        let made = snapshot(f)
        let rows = content(f)
        #expect(rows.sessionRows.map(\.id) == f.window.sessions.map(\.id))
        #expect(rows.sessionRows.map(\.title) == f.window.sessions.map(\.title))
        #expect(rows.tabRows.map(\.id) == f.firstPane.tabs.map(\.id))
        #expect(made.hasSeveralTabs)
        #expect(made.focusedTabID == f.firstPane.activeTabID)
        #expect(made.selectedSessionID == f.window.selectedSessionID)
    }

    @Test func rowsStopAtNine() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        for _ in 0..<10 { f.window.addSession() }
        #expect(content(f).sessionRows.count == 9)
    }

    @Test func remoteItemsFollowGateServersAndDenied() throws {
        let closed = RemoteCreateFixture(optIn: false)
        defer { closed.tearDown() }
        #expect(snapshot(closed).remote == nil)
        let unpaired = RemoteCreateFixture(servers: [])
        defer { unpaired.tearDown() }
        #expect(snapshot(unpaired).remote == nil)

        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        let both = try #require(snapshot(f).remote)
        #expect(Set(both.servers.map(\.pin)) == ["aa11", "bb22"])
        f.store.remoteServerDirectory.noteCreateRefused(pin: "aa11")
        let one = try #require(snapshot(f).remote)
        #expect(one.servers.map(\.pin) == ["bb22"])
        f.store.remoteServerDirectory.noteCreateRefused(pin: "bb22")
        let none = try #require(snapshot(f).remote, "the remote items stay, disabled")
        #expect(none.servers.isEmpty)
    }

    @Test func keyedServerMatchesTheCreateRule() throws {
        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        f.store.remoteCalls = FakeTargetedGatewayCalls()
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: f.defaults)
        #expect(snapshot(f).remote?.keyedPin == "bb22")
        #expect(snapshot(f).remote?.servers.first?.pin == "bb22")
        #expect(snapshot(f).remote?.defaultPin == "bb22")
        _ = try #require(f.tab(f.store.createRemoteTerminal(on: RemoteServerRef(pin: "aa11", name: "gordon"), in: f.window)))
        #expect(snapshot(f).remote?.keyedPin == "aa11", "the focused remote Tab's server wins")
        _ = f.store.createRemoteTerminal(in: f.window)
        #expect(f.requests.last?.0.pin == "aa11", "the create picks the same server")
    }
}
