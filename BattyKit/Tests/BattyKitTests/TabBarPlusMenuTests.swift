// TabBarPlusMenuTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import Testing

/// The Tab bar +'s context menu exists only while the remote gate is open.
@MainActor
struct TabBarPlusMenuTests {
    @Test(arguments: [(false, true, true), (true, false, true), (true, true, false)])
    func noItemsWhileGateClosed(flag: Bool, optIn: Bool, paired: Bool) {
        let f = RemoteCreateFixture(flag: flag, servers: paired ? [RemoteCreateFixture.gordon] : [])
        defer { f.tearDown() }
        #expect(PaneView.plusMenuItems(appStore: f.store, paneID: f.firstPane.id, optIn: optIn).isEmpty)
    }

    @Test func noItemsWithoutAStore() {
        #expect(PaneView.plusMenuItems(appStore: nil, paneID: UUID(), optIn: true).isEmpty)
    }

    @Test func twoItemsWhileGateOpen() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let items = PaneView.plusMenuItems(appStore: f.store, paneID: f.firstPane.id, optIn: true)
        #expect(items.map(\.title) == ["New Tab", "New Remote Terminal"])
        #expect(items.map(\.accessibilityIdentifier) == ["tab-bar-plus.newTab", "tab-bar-plus.createRemoteTerminal"])
        #expect(items.map(\.isEnabled) == [true, true])
    }

    @Test func remoteItemDisabledWhenAllDenied() {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        f.store.remoteServerDirectory.noteCreateRefused(pin: "aa11")
        let items = PaneView.plusMenuItems(appStore: f.store, paneID: f.firstPane.id, optIn: true)
        #expect(items.first { $0.id == "newTab" }?.isEnabled == true)
        #expect(items.first { $0.id == "createRemoteTerminal" }?.isEnabled == false)
    }

    @Test func plusMenuCreateUsesTheDefaultServer() throws {
        let f = RemoteCreateFixture(servers: [RemoteCreateFixture.gordon, RemoteCreateFixture.joe])
        defer { f.tearDown() }
        f.defaults.set("aa11", forKey: NewRemoteTerminalModel.lastServerPinKey)
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: f.defaults)
        let items = PaneView.plusMenuItems(appStore: f.store, paneID: f.firstPane.id, optIn: true)
        try #require(items.first { $0.id == "createRemoteTerminal" }).action()
        #expect(f.firstPane.activeTab?.remote?.server.pin == "bb22")
    }

    @Test func newTabItemAddsALocalTab() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let items = PaneView.plusMenuItems(appStore: f.store, paneID: f.firstPane.id, optIn: true)
        try #require(items.first { $0.id == "newTab" }).action()
        #expect(f.firstPane.tabs.count == 2)
        #expect(f.firstPane.activeTab?.isRemote == false)
        #expect(f.requests.isEmpty)
        #expect(f.window.remoteSheet == nil)
    }

    @Test func remoteItemCreatesInThePlusPaneNotTheFocusedPane() throws {
        let f = RemoteCreateFixture()
        defer { f.tearDown() }
        let first = f.firstPane
        let second = f.tree.splitFocusedPane(direction: .horizontal)
        #expect(f.tree.focusedPaneID == second.id, "precondition: the first Pane is not focused")
        let items = PaneView.plusMenuItems(appStore: f.store, paneID: first.id, optIn: true)
        try #require(items.first { $0.id == "createRemoteTerminal" }).action()
        #expect(first.tabs.count == 2)
        #expect(first.activeTab?.isRemote == true)
        #expect(!second.tabs.contains { $0.isRemote })
        #expect(f.requests.count == 1)
    }
}
