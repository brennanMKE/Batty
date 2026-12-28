// RemoteTerminalsPopoverViewTests.swift

import AppKit
@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import SwiftUI
import Testing

/// What the Remote Terminals popover, its rows and its toolbar item draw. Nothing is presented:
/// that the popover opens is a step of UI tests. Texts are told apart by their number of characters.
@MainActor
struct RemoteTerminalsPopoverViewTests {
    private typealias R = RemoteRelaunch
    private static let empty = "No remote terminals from this Mac are running."

    private func show(_ view: some View, defaults: UserDefaults, _ read: (HeaderSnapshot) async throws -> Void) async rethrows {
        let snapshot = HeaderSnapshot(view.defaultAppStorage(defaults), size: CGSize(width: 420, height: 900))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        try await read(snapshot)
    }

    private func popover(_ f: RemoteCreateFixture) -> RemoteTerminalsPopover {
        RemoteTerminalsPopover(store: f.store, windowRuntime: f.window, onDismiss: {})
    }

    /// Every group, listed by the server in another order.
    @Test func theGroupsReadInTheirOrder() async throws {
        let named = [RemoteNamedAgentTests.agent("busy", name: "Reviewer of patches")]
        var asking = R.own("asking", inputAt: 40, controller: "Joe's Mac")
        asking.attention = TerminalAttention(level: .question)
        let ending = R.own("ending", inputAt: 30, controller: "Joe's Mac")
        let others = [R.own("held", inputAt: 20, controller: "Joe's Mac"), R.own("away", inputAt: 50)]
        let (f, calls) = await R.fixture(listing: [ending] + others + named + [asking])
        defer { f.tearDown() }
        var ended = ending
        ended.state = .exited(code: 0)
        calls.answer("terminals", pin: "aa11", with: .success(.terminals([ended] + others + named + [asking])))
        await f.store.remoteTerminalRegistry.refresh(pins: ["aa11"])
        try await show(popover(f), defaults: f.defaults) { snapshot in
            // The server's name is at the left edge too, the rows aren't.
            let titles = ["gordon", "Needs You", "Agents", "Disconnected", "Running", "Ended"]
            @MainActor func headers() -> [HeaderSnapshot.TextItem] {
                snapshot.texts.filter { $0.frame.minX < 16 && titles.map(\.count).contains($0.characters) }.sorted { $0.frame.minY < $1.frame.minY }
            }
            await snapshot.wait { headers().count == titles.count }
            #expect(headers().map(\.characters) == titles.map(\.count), "\(snapshot.texts)")
            #expect(snapshot.text(Self.empty) == nil)
        }
    }

    @Test func withoutTerminalsItSaysSoAndHasNoRows() async throws {
        let (none, _) = await R.fixture(listing: [])
        defer { none.tearDown() }
        try await show(popover(none), defaults: none.defaults) { snapshot in
            await snapshot.wait { snapshot.text(Self.empty) != nil }
            #expect(snapshot.text("Reconnect") == nil, "\(snapshot.texts)")
            #expect(snapshot.text("Disconnected") == nil, "\(snapshot.texts)")
        }
        let (one, _) = await R.fixture(listing: [R.own("away", inputAt: 50)])
        defer { one.tearDown() }
        try await show(popover(one), defaults: one.defaults) { snapshot in
            await snapshot.wait { snapshot.text("Reconnect") != nil }
            #expect(snapshot.text(Self.empty) == nil, "\(snapshot.texts)")
        }
    }

    /// One that another Mac controls, and one that nobody does. Each item does what it says.
    @Test func aRowsButtonIsItsFirstActionAndItsMenuHasTheOthers() async throws {
        for (controller, first, others) in [
            ("Joe's Mac", RemoteTerminalListModel.Action.observe, ["Open in Split", "End Remote Terminal\u{2026}"]),
            (nil, .control, ["Observe", "Open in Split", "End Remote Terminal\u{2026}"]),
        ] as [(String?, RemoteTerminalListModel.Action, [String])] {
            let row = RemoteTerminalListModel.row(
                R.own("t1", controller: controller), server: RemoteTerminalListModelTests.gordon,
                access: RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: R.me, permissions: ["controlOwn"]), clientName: "batty"),
                open: [], group: controller == nil ? .disconnected : .running, disconnected: controller == nil, now: RemoteTerminalListModelTests.now)
            var ran: [RemoteTerminalListModel.Action] = []
            let view = RemoteTerminalRow(row: row, isSelected: false, run: { ran.append($0) })
            let menu = NSHostingMenu(rootView: view.moreItems)
            menu.update()
            #expect(menu.titles == others)
            for title in others { try menu.choose(title) }
            #expect(ran == Array(row.actions.dropFirst()) && ran.map(row.title(for:)) == others && !ran.contains(first))
            let testDefaults = TestDefaults()
            defer { testDefaults.tearDown() }
            try await show(view, defaults: testDefaults.defaults) { snapshot in
                // Observe or Reconnect, left of the "…".
                let right = snapshot.texts.filter { $0.frame.minX > 200 }
                #expect(right.map(\.characters) == [row.title(for: first).count], "\(snapshot.texts)")
            }
        }
    }

    // MARK: - With the gate closed

    private static let closedBy: [(optIn: Bool, flag: Bool, servers: [GatewayPairedServer])] = [
        (false, true, [RemoteCreateFixture.gordon]), (true, false, [RemoteCreateFixture.gordon]), (true, true, []),
    ]

    @Test func theToolbarItemIsThereOnlyWithTheGateOpen() async throws {
        func texts(_ f: RemoteCreateFixture) async -> Int {
            f.defaults.set(true, forKey: SettingsPreference.alwaysShowRemoteTerminalsKey)
            f.store.remoteTerminalRegistry = f.store.makeRemoteTerminalRegistry(clock: TestClock(), wakeCenter: nil)
            var count = 0
            await show(RemoteTerminalsToolbarItem(store: f.store, windowRuntime: f.window, isShown: .constant(false)), defaults: f.defaults) { snapshot in
                count = snapshot.frames(of: "Remote Terminals").count
            }
            return count
        }
        for one in Self.closedBy {
            let f = RemoteCreateFixture(flags: FeatureFlags(sharedProjectImages: false, remoteTerminals: one.flag), optIn: one.optIn, servers: one.servers)
            defer { f.tearDown() }
            #expect(await texts(f) == 0, "\(one)")
        }
        let open = RemoteCreateFixture()
        defer { open.tearDown() }
        #expect(await texts(open) == 1)
    }

    /// Window › Show Remote Terminals, from a snapshot of the real store.
    @Test func theWindowMenuOffersTheListOnlyWithTheGateOpen() {
        func titles(_ f: RemoteCreateFixture) -> [String] {
            let menus = MenuTrackingFixture(), shortcuts = ShortcutsStore(userDefaults: f.defaults)
            let model = MenuBarModel(
                make: { MenuBarContent.make(store: f.store, shortcuts: shortcuts, isDark: true) },
                tracking: menus.tracking, center: menus.center, schedule: { _ in }, observeAppearance: { _ in nil })
            model.start()
            let menu = NSHostingMenu(rootView: BattyCommands(model: model, store: f.store).showRemoteTerminalsMenuItem)
            menu.update()
            return menu.titles
        }
        for one in Self.closedBy {
            let f = RemoteCreateFixture(flags: FeatureFlags(sharedProjectImages: false, remoteTerminals: one.flag), optIn: one.optIn, servers: one.servers)
            defer { f.tearDown() }
            #expect(titles(f).isEmpty, "\(one)")
        }
        let open = RemoteCreateFixture()
        defer { open.tearDown() }
        #expect(titles(open) == ["Show Remote Terminals"])
    }

    /// A right-click on the header of a real view Pane, which has no menu at all with the gate closed.
    @Test func aViewPanesHeaderOffersReadFromOnlyWithTheGateOpen() async throws {
        func titles(optIn: Bool, views: Bool) async throws -> [String]? {
            let f = RemoteCreateFixture(flags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: views), optIn: optIn)
            defer { f.tearDown() }
            let pane = PaneRuntime(kind: .systemMetrics, contentFactory: { _ in nil })
            var found: [String]?
            let view = PaneView(pane: pane, tree: f.tree, arrangement: f.tree.arrangement).environment(\.appStateStore, f.store).environment(\.windowID, WindowID())
            try await show(view, defaults: f.defaults) { snapshot in
                let point = snapshot.probe.root.convert(CGPoint(x: 200, y: PaneView.nonTerminalHeaderHeight / 2), to: nil)
                found = snapshot.probe.root.menu(for: try rightClick(at: point, in: snapshot.probe.window))?.titles
            }
            return found
        }
        #expect(try await titles(optIn: true, views: true) == ["Read from"])
        #expect(try await titles(optIn: false, views: true) == nil)
        #expect(try await titles(optIn: true, views: false) == nil)
    }
}
