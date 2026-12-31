// RemoteTerminalsPopoverViewTests.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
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
    private static let empty = "No remote terminals."

    private func show(_ view: some View, defaults: UserDefaults, _ read: (HeaderSnapshot) async throws -> Void) async rethrows {
        let snapshot = HeaderSnapshot(view.defaultAppStorage(defaults), size: CGSize(width: 420, height: 900))
        defer { snapshot.probe.tearDown() }
        await snapshot.probe.settleConverged()
        try await read(snapshot)
    }

    private func popover(_ f: RemoteCreateFixture) -> RemoteTerminalsPopover {
        RemoteTerminalsPopover(store: f.store, windowRuntime: f.window, onDismiss: {})
    }

    /// The titles are at the left edge, right of the chevron; the rows aren't.
    private func headers(_ snapshot: HeaderSnapshot) -> [HeaderSnapshot.TextItem] {
        let titles = ["Connected".count, "Disconnected".count]
        return snapshot.texts.filter { $0.frame.minX > 30 && $0.frame.minX < 38 && titles.contains($0.characters) }.sorted { $0.frame.minY < $1.frame.minY }
    }

    private static let name = "A terminal whose name is long"

    /// Eleven without a Tab and one with one. One of the eleven asks, and one is an agent.
    private func twelve() async throws -> RemoteCreateFixture {
        var list = (0..<11).map { R.own("t\($0)", inputAt: 50) }
        list[0].attention = TerminalAttention(level: .question)
        list[1] = RemoteNamedAgentFixtures.agent("t1", name: "Reviewer of patches")
        list[2].title = Self.name
        let (f, _) = await R.fixture(listing: list + [R.own("shown", inputAt: 90)])
        let server = try #require(f.store.remoteTerminalRegistry.serverRef(pin: "aa11"))
        let pane = try #require(f.window.selectedSession?.focusedTerminalPane)
        let spec = RemoteTabSpec(server: server, request: .attach(terminalID: "shown", role: .observer), channel: FakeRemoteChannel(), clock: TestClock())
        _ = try #require(f.store.openRemoteTerminal(spec, inPaneID: pane.id))
        return f
    }

    @Test func theTwoSectionsHaveTitlesAndCounts() async throws {
        let f = try await twelve()
        defer { f.tearDown() }
        await show(popover(f), defaults: f.defaults) { snapshot in
            await snapshot.wait { headers(snapshot).count == 2 }
            #expect(headers(snapshot).map(\.characters) == ["Connected".count, "Disconnected".count], "\(snapshot.texts)")
            let counts = headers(snapshot).map { title in
                snapshot.texts.first { $0.frame.minX > title.frame.maxX && abs($0.frame.midY - title.frame.midY) < 2 }?.characters
            }
            #expect(counts == ["1".count, "11".count])
            #expect(snapshot.text(Self.empty) == nil)
            #expect(snapshot.text("2 waiting for you") == nil, "only a collapsed one says it")
        }
    }

    /// The same `UserDefaults`, as after a relaunch.
    @Test func collapsedStaysForTheNextPopover() async throws {
        let f = try await twelve()
        defer { f.tearDown() }
        #expect(f.defaults.object(forKey: SettingsPreference.remoteTerminalsConnectedCollapsedKey) == nil)
        await show(popover(f), defaults: f.defaults) { snapshot in
            await snapshot.wait { snapshot.text(Self.name) != nil }
        }
        f.defaults.set(true, forKey: SettingsPreference.remoteTerminalsDisconnectedCollapsedKey)
        await show(popover(f), defaults: f.defaults) { snapshot in
            await snapshot.wait { headers(snapshot).count == 2 && snapshot.text(Self.name) == nil }
            #expect(snapshot.text("Show Tab") != nil, "the other section stays open")
        }
    }

    @Test func aCollapsedHeaderSaysThatOneWaits() async throws {
        let f = try await twelve()
        defer { f.tearDown() }
        f.defaults.set(true, forKey: SettingsPreference.remoteTerminalsDisconnectedCollapsedKey)
        await show(popover(f), defaults: f.defaults) { snapshot in
            await snapshot.wait { snapshot.text("1 waiting for you") != nil }
        }
        func header(_ count: Int, waiting: Int, isCollapsed: Bool = true) -> RemoteTerminalSectionHeader {
            RemoteTerminalSectionHeader(section: .disconnected, count: count, waiting: waiting, isCollapsed: isCollapsed, isSelected: false, toggle: {})
        }
        #expect(header(12, waiting: 2).accessibilityValue == "collapsed, 2 waiting for you")
        #expect(header(12, waiting: 0).accessibilityValue == "collapsed")
        #expect(header(12, waiting: 2, isCollapsed: false).accessibilityValue == "expanded")
        #expect(RemoteTerminalListStrings.sectionAccessibilityLabel(title: "Disconnected", count: 12) == "Disconnected, 12 terminals")
        #expect(RemoteTerminalListStrings.sectionAccessibilityLabel(title: "Disconnected", count: 1) == "Disconnected, 1 terminal")
    }

    /// Each row has a "…" button.
    @Test func aLongListBuildsOnlyWhatShows() async throws {
        let (f, _) = await R.fixture(listing: (0..<300).map { R.own("t\($0)", inputAt: 50) })
        defer { f.tearDown() }
        await show(popover(f), defaults: f.defaults) { snapshot in
            @MainActor func rows() -> Int { snapshot.controls.count { $0.control is NSPopUpButton } }
            await snapshot.wait { rows() > 5 }
            await snapshot.probe.settleConverged()
            #expect(rows() < 40, "\(rows())")
        }
    }

    /// Longer and shorter again, which changes the stack that holds the rows.
    @Test func aLongListSettles() async throws {
        let (f, calls) = await R.fixture(listing: (0..<300).map { R.own("t\($0)", inputAt: 50) })
        defer { f.tearDown() }
        await show(popover(f), defaults: f.defaults) { snapshot in
            for count in [16, 17, 300] {
                calls.answer("terminals", pin: "aa11", with: .success(.terminals((0..<count).map { R.own("t\($0)", inputAt: 50) })))
                await f.store.remoteTerminalRegistry.refresh(pins: ["aa11"])
                await snapshot.probe.settleConverged()
            }
        }
    }

    @Test func withoutTerminalsItSaysSoAndHasNoRows() async throws {
        let (none, _) = await R.fixture(listing: [])
        defer { none.tearDown() }
        await show(popover(none), defaults: none.defaults) { snapshot in
            await snapshot.wait { snapshot.text(Self.empty) != nil }
            #expect(snapshot.text("Reconnect") == nil, "\(snapshot.texts)")
            #expect(snapshot.text("Disconnected") == nil, "\(snapshot.texts)")
        }
        let (one, _) = await R.fixture(listing: [R.own("away", inputAt: 50)])
        defer { one.tearDown() }
        await show(popover(one), defaults: one.defaults) { snapshot in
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
                R.own("t1", controller: controller), server: RemoteTerminalListModelFixtures.gordon,
                access: RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: R.me, permissions: ["controlOwn"]), clientName: "batty"),
                open: [], disconnected: controller == nil, now: RemoteTerminalListModelFixtures.now)
            var ran: [RemoteTerminalListModel.Action] = []
            let view = RemoteTerminalRow(row: row, isSelected: false, run: { ran.append($0) })
            let menu = NSHostingMenu(rootView: view.moreItems)
            menu.update()
            #expect(menu.titles == others)
            for title in others { try menu.choose(title) }
            #expect(ran == Array(row.actions.dropFirst()) && ran.map(row.title(for:)) == others && !ran.contains(first))
            let testDefaults = TestDefaults()
            defer { testDefaults.tearDown() }
            await show(view, defaults: testDefaults.defaults) { snapshot in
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
