// HostLayoutHeldRemoteTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// Remote records the closed remote terminals gate kept from being built stay
/// in the layout file, merged with what the user did meanwhile.
@MainActor
struct HostLayoutHeldRemoteTests {
    typealias Snapshot = HostLayoutSnapshot
    static let pin = "aa11bb22cc33dd44"

    private let testDefaults = TestDefaults()

    private static func local(_ id: UUID = UUID(), title: String? = nil) -> Snapshot.Tab {
        Snapshot.Tab(id: id, titleOverride: title)
    }

    private static func remote(_ id: UUID = UUID(), terminal: String = "t1") -> Snapshot.Tab {
        Snapshot.Tab(id: id, remote: Snapshot.RemoteTab(serverPin: pin, terminalID: terminal, role: "controller"))
    }

    private static func pane(_ id: UUID, _ tabs: [Snapshot.Tab], active: UUID? = nil) -> Snapshot.Pane {
        Snapshot.Pane(id: id, isHidden: false, activeTabID: active ?? tabs.first?.id, tabs: tabs)
    }

    private static func pane(_ tabs: [Snapshot.Tab]) -> Snapshot.Pane {
        pane(UUID(), tabs)
    }

    private static func session(_ id: UUID, _ layout: Snapshot.Node) -> Snapshot.Session {
        Snapshot.Session(id: id, title: "S", titleOverride: false, colorIndex: 0, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: layout)
    }

    private static func session(_ layout: Snapshot.Node) -> Snapshot.Session {
        session(UUID(), layout)
    }

    private static func window(_ id: UUID, _ sessions: [Snapshot.Session]) -> Snapshot.Window {
        Snapshot.Window(id: id, sessions: sessions)
    }

    private static func window(_ sessions: [Snapshot.Session]) -> Snapshot.Window {
        window(UUID(), sessions)
    }

    private static func tabsHeld(_ windows: [Snapshot.Window]) -> Snapshot.HeldRemote {
        Snapshot.HeldRemote(windows: windows, tabs: true, views: false)
    }

    private func onlyLayout(_ windows: [Snapshot.Window], session id: UUID) -> Snapshot.Node? {
        windows.flatMap(\.sessions).first { $0.id == id }?.layout
    }

    // MARK: - mergingHeld

    @Test func heldRemoteTabGoesBackIntoItsPaneAtItsIndex() throws {
        let paneID = UUID(), sessionID = UUID()
        let l1 = Self.local(), l2 = Self.local(), l3 = Self.local(), r1 = Self.remote()
        let held = [Self.window([Self.session(sessionID, .pane(Self.pane(paneID, [l1, r1, l2], active: r1.id)))])]
        let fresh = [Self.window([Self.session(sessionID, .pane(Self.pane(paneID, [l1, l2, l3], active: l2.id)))])]
        let merged = Snapshot.mergingHeld(fresh, held: Self.tabsHeld(held))
        guard case .pane(let pane)? = onlyLayout(merged, session: sessionID) else {
            Issue.record("expected one Pane")
            return
        }
        #expect(pane.tabs.map(\.id) == [l1.id, r1.id, l2.id, l3.id])
        #expect(pane.activeTabID == l2.id)
        // Clamped: a held index past the end goes last.
        let short = [Self.window([Self.session(sessionID, .pane(Self.pane(paneID, [l1])))])]
        let heldLate = [Self.window([Self.session(sessionID, .pane(Self.pane(paneID, [l1, l2, l3, r1])))])]
        guard case .pane(let clamped)? = onlyLayout(Snapshot.mergingHeld(short, held: Self.tabsHeld(heldLate)), session: sessionID) else {
            Issue.record("expected one Pane")
            return
        }
        #expect(clamped.tabs.map(\.id) == [l1.id, r1.id])
    }

    @Test func aHeldRemoteTabKeepsTheAgentsMark() throws {
        defer { testDefaults.tearDown() }
        var agents = Self.remote(terminal: "agents")
        agents.openedByAgent = true
        let users = Self.remote(terminal: "users"), local = Self.local()
        let paneID = UUID(), sessionID = UUID(), windowID = UUID()
        func windows(_ tabs: [Snapshot.Tab]) -> [Snapshot.Window] {
            [Self.window(windowID, [Self.session(sessionID, .pane(Self.pane(paneID, tabs)))])]
        }
        let closed = makeStore(Snapshot(windows: windows([local]), windowsWithRemote: windows([local, agents, users])), remoteOn: false)
        #expect(closed.remoteTabs().isEmpty)
        let file = tempFile()
        defer { file.remove() }
        #expect(HostSessionPersistence(file: file, gate: { true }).persist(store: closed))
        let written = try #require(HostSessionPersistence.launchSnapshot(file: file, gateOn: true))
        let open = makeStore(written, remoteOn: true)
        #expect(open.windows.flatMap(\.sessions).flatMap { $0.tree.allPanes }.flatMap(\.tabs).map(\.openedByAgent) == [false, true, false])
    }

    @Test func heldRemoteOnlyPaneGoesBackBesideItsSibling() {
        let sessionID = UUID(), splitID = UUID()
        let remotePane = Self.pane([Self.remote()])
        let localPane = Self.pane([Self.local()])
        let held = [Self.window([Self.session(sessionID, .split(id: splitID, direction: .vertical, ratio: 0.3, first: .pane(remotePane), second: .pane(localPane)))])]
        var renamed = localPane
        renamed.tabs[0].titleOverride = "renamed"
        let fresh = [Self.window([Self.session(sessionID, .pane(renamed))])]
        let merged = Snapshot.mergingHeld(fresh, held: Self.tabsHeld(held))
        #expect(onlyLayout(merged, session: sessionID) == .split(id: splitID, direction: .vertical, ratio: 0.3, first: .pane(remotePane), second: .pane(renamed)))
    }

    @Test func heldRemoteOnlyPaneWhoseSiblingIsGoneSplitsTheSessionRoot() {
        let sessionID = UUID(), splitID = UUID()
        let remotePane = Self.pane([Self.remote()])
        let held = [Self.window([Self.session(sessionID, .split(id: splitID, direction: .horizontal, ratio: 0.3, first: .pane(Self.pane([Self.local()])), second: .pane(remotePane)))])]
        let other = Self.pane([Self.local()])
        let fresh = [Self.window([Self.session(sessionID, .pane(other))])]
        let merged = Snapshot.mergingHeld(fresh, held: Self.tabsHeld(held))
        #expect(onlyLayout(merged, session: sessionID) == .split(id: splitID, direction: .horizontal, ratio: 0.5, first: .pane(other), second: .pane(remotePane)))
    }

    @Test func heldRemoteOnlySessionGoesBackIntoItsWindow() throws {
        let windowID = UUID()
        let localSession = Self.session(.pane(Self.pane([Self.local()])))
        let remoteSession = Self.session(.pane(Self.pane([Self.remote()])))
        let held = [Self.window(windowID, [localSession, remoteSession])]

        let own = Snapshot.mergingHeld([Self.window(windowID, [localSession])], held: Self.tabsHeld(held))
        #expect(own.map(\.id) == [windowID])
        #expect(own[0].sessions.map(\.id) == [localSession.id, remoteSession.id])

        let otherWindow = UUID()
        let first = Snapshot.mergingHeld([Self.window(otherWindow, [localSession]), Self.window([])], held: Self.tabsHeld(held))
        #expect(first[0].sessions.map(\.id) == [localSession.id, remoteSession.id])
        #expect(first[1].sessions.isEmpty)

        let none = Snapshot.mergingHeld([], held: Self.tabsHeld(held))
        #expect(none.map(\.id) == [windowID])
        #expect(none[0].sessions.map(\.id) == [remoteSession.id])
        #expect(none[0].selectedSessionID == remoteSession.id)
    }

    @Test func heldSessionKeepsItsChosenSymbol() {
        let windowID = UUID()
        let localSession = Self.session(.pane(Self.pane([Self.local()])))
        var remoteSession = Self.session(.pane(Self.pane([Self.remote()])))
        remoteSession.chosenSymbolName = "leaf.fill"
        let held = [Self.window(windowID, [localSession, remoteSession])]
        let merged = Snapshot.mergingHeld([Self.window(windowID, [localSession])], held: Self.tabsHeld(held))
        #expect(merged[0].sessions.map(\.chosenSymbolName) == [nil, "leaf.fill"])
    }

    @Test func heldRemoteTabOfAPaneTheUserClosedIsDropped() {
        let sessionID = UUID()
        let mixed = Self.pane([Self.local(), Self.remote()])
        let kept = Self.pane([Self.local()])
        let held = [Self.window([Self.session(sessionID, .split(id: UUID(), direction: .horizontal, ratio: 0.5, first: .pane(mixed), second: .pane(kept)))])]
        let fresh = [Self.window([Self.session(sessionID, .pane(kept))])]
        #expect(Snapshot.mergingHeld(fresh, held: Self.tabsHeld(held)) == fresh)

        // The whole Session was closed.
        let elsewhere = [Self.window([Self.session(.pane(Self.pane([Self.local()])))])]
        #expect(Snapshot.mergingHeld(elsewhere, held: Self.tabsHeld(held)) == elsewhere)
    }

    @Test func heldRecordIsNotDuplicatedWhenTheSameTerminalIsOpenAgain() {
        let sessionID = UUID(), paneID = UUID()
        let local = Self.local()
        let held = [Self.window([Self.session(sessionID, .pane(Self.pane(paneID, [local, Self.remote(terminal: "t1")])))])]
        let reopened = Self.remote(terminal: "t1")
        let fresh = [Self.window([Self.session(sessionID, .pane(Self.pane(paneID, [local, reopened])))])]
        #expect(Snapshot.mergingHeld(fresh, held: Self.tabsHeld(held)) == fresh)

        let remoteSession = Self.session(.pane(Self.pane([Self.remote(terminal: "t1")])))
        let heldSession = [Self.window([remoteSession])]
        #expect(Snapshot.mergingHeld(fresh, held: Self.tabsHeld(heldSession)) == fresh)
    }

    @Test func closingEveryLocalSessionKeepsTheFileWhileARemoteOnlySessionIsHeld() {
        let remoteSession = Self.session(.pane(Self.pane([Self.remote()])))
        let held = [Self.window([Self.session(.pane(Self.pane([Self.local()]))), remoteSession])]
        let snapshot = Snapshot.capture(windows: [], frame: { _ in nil }, held: Self.tabsHeld(held))
        #expect(!snapshot.isEmpty)
        #expect(snapshot.windows.isEmpty)
        #expect(snapshot.windowsWithRemote?.flatMap(\.sessions).map(\.id) == [remoteSession.id])
        #expect(Snapshot.capture(windows: [], frame: { _ in nil }).isEmpty)
    }

    // MARK: - Panes that only fill a place (#1223)

    private static func placeholder(_ id: UUID = UUID()) -> Snapshot.Pane {
        Snapshot.Pane(id: id, isHidden: false, activeTabID: nil, tabs: [], kind: "unavailable", storedPane: #"{"kind":"future-view"}"#)
    }

    /// Nothing of the Session was shown, so nothing of it was closed.
    @Test func aHeldSessionWithAnUnknownPaneKeepsItsRemoteTabs() throws {
        defer { testDefaults.tearDown() }
        let windowID = UUID()
        let localSession = Self.session(.pane(Self.pane([Self.local()])))
        let remotePane = Self.pane([Self.remote()])
        let remoteSession = Self.session(.split(id: UUID(), direction: .vertical, ratio: 0.3, first: .pane(Self.placeholder()), second: .pane(remotePane)))
        var remoteAlone = remoteSession
        remoteAlone.layout = .pane(remotePane)
        let store = makeStore(Snapshot(
            windows: [Self.window(windowID, [localSession])],
            windowsWithRemote: [Self.window(windowID, [localSession, remoteAlone])],
            windowsWithAllPanes: [Self.window(windowID, [localSession, remoteSession])]
        ), remoteOn: false)
        #expect(store.windows.flatMap(\.sessions).map(\.id) == [localSession.id], "a placeholder alone isn't restored")
        let file = tempFile()
        defer { file.remove() }
        #expect(HostSessionPersistence(file: file, gate: { true }).persist(store: store))
        let written = try #require(file.read())
        #expect(onlyLayout(written.restorable, session: remoteSession.id) == remoteSession.layout)
        // What an older Batty reads is as it was: with the placeholder in it,
        // that Batty would drop the remote Tab.
        #expect(onlyLayout(written.windowsWithRemote ?? [], session: remoteSession.id) == .pane(remotePane))

        let open = makeStore(written, remoteOn: true)
        #expect(open.remoteTabs().map(\.id) == remotePane.tabs.map(\.id))
        #expect(open.session(id: remoteSession.id)?.tree.allPanes.map(\.kind) == [.unavailable, .terminal])
    }

    /// A kind written by a newer Batty, which this one can't even name.
    @Test(arguments: ["future-view", "unreadable"])
    func aHeldSessionWithAPaneOfANewerBattyKeepsItsRemoteTabs(kind: String) {
        let remotePane = Self.pane([Self.remote()])
        let newer = Snapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [], kind: kind)
        let session = Self.session(.split(id: UUID(), direction: .vertical, ratio: 0.3, first: .pane(newer), second: .pane(remotePane)))
        let held = Self.tabsHeld([Self.window([session])])
        #expect(onlyLayout(Snapshot.mergingHeld([], held: held), session: session.id) == session.layout)
        #expect(onlyLayout(Snapshot.mergingHeld([], held: held.standingAlone), session: session.id) == .pane(remotePane))
    }

    /// It was on screen, so its absence is the user's doing.
    @Test func aClosedPlaceholderIsNotPutBackWithHeldTabs() {
        let sessionID = UUID(), splitID = UUID()
        let localPane = Self.pane([Self.local()]), remotePane = Self.pane([Self.remote()]), placeholder = Self.placeholder()
        let inner = Snapshot.Node.split(id: UUID(), direction: .vertical, ratio: 0.4, first: .pane(remotePane), second: .pane(placeholder))
        let held = [Self.window([Self.session(sessionID, .split(id: splitID, direction: .horizontal, ratio: 0.7, first: .pane(localPane), second: inner))])]
        let closed = Snapshot.mergingHeld([Self.window([Self.session(sessionID, .pane(localPane))])], held: Self.tabsHeld(held))
        // The Tab goes back where it was, as in the copy without placeholders.
        #expect(onlyLayout(closed, session: sessionID) == .split(id: splitID, direction: .horizontal, ratio: 0.7, first: .pane(localPane), second: .pane(remotePane)))
        // Still open: the Tab goes back beside it, in its place.
        let open = Snapshot.Node.split(id: splitID, direction: .horizontal, ratio: 0.7, first: .pane(localPane), second: .pane(placeholder))
        let merged = Snapshot.mergingHeld([Self.window([Self.session(sessionID, open)])], held: Self.tabsHeld(held))
        #expect(onlyLayout(merged, session: sessionID) == held[0].sessions[0].layout)
    }

    // MARK: - Remote view Panes

    private static func remoteView(_ id: UUID = UUID(), kind: String = "system-metrics") -> Snapshot.Pane {
        Snapshot.Pane(id: id, isHidden: false, activeTabID: nil, tabs: [], kind: Snapshot.remoteViewKind,
                      remoteView: Snapshot.RemoteView(serverPin: pin, kind: kind))
    }

    private static func viewsHeld(_ windows: [Snapshot.Window]) -> Snapshot.HeldRemote {
        Snapshot.HeldRemote(windows: windows, tabs: false, views: true)
    }

    @Test func heldRemoteViewPaneGoesBackBesideItsSibling() {
        let sessionID = UUID(), splitID = UUID()
        let view = Self.remoteView()
        let localPane = Self.pane([Self.local()])
        let held = [Self.window([Self.session(sessionID, .split(id: splitID, direction: .vertical, ratio: 0.3, first: .pane(localPane), second: .pane(view)))])]
        var renamed = localPane
        renamed.tabs[0].titleOverride = "renamed"
        let fresh = [Self.window([Self.session(sessionID, .pane(renamed))])]
        let merged = Snapshot.mergingHeld(fresh, held: Self.viewsHeld(held))
        #expect(onlyLayout(merged, session: sessionID) == .split(id: splitID, direction: .vertical, ratio: 0.3, first: .pane(renamed), second: .pane(view)))
        // Not held: a remote view the launch built follows what the user did.
        #expect(Snapshot.mergingHeld(fresh, held: Self.tabsHeld(held)) == fresh)
    }

    @Test func heldRemoteViewOnlySessionGoesBackIntoItsWindow() {
        let windowID = UUID()
        let localSession = Self.session(.pane(Self.pane([Self.local()])))
        let viewSession = Self.session(.split(id: UUID(), direction: .horizontal, ratio: 0.5,
                                              first: .pane(Self.remoteView(kind: "git-status")), second: .pane(Self.remoteView())))
        let held = [Self.window(windowID, [localSession, viewSession])]
        let merged = Snapshot.mergingHeld([Self.window(windowID, [localSession])], held: Self.viewsHeld(held))
        #expect(merged.map(\.id) == [windowID])
        #expect(merged[0].sessions.map(\.id) == [localSession.id, viewSession.id])
        #expect(merged[0].sessions[1].layout == viewSession.layout)
    }

    @Test func heldRemoteViewIsNotDuplicatedWhenItsPaneIsBack() {
        let sessionID = UUID()
        let view = Self.remoteView()
        let localPane = Self.pane([Self.local()])
        let layout: Snapshot.Node = .split(id: UUID(), direction: .horizontal, ratio: 0.5, first: .pane(localPane), second: .pane(view))
        let held = [Self.window([Self.session(sessionID, layout)])]
        // The same Pane under another split, as a merge already wrote it.
        let moved: Snapshot.Node = .split(id: UUID(), direction: .vertical, ratio: 0.4, first: .pane(view), second: .pane(localPane))
        let fresh = [Self.window([Self.session(sessionID, moved)])]
        #expect(Snapshot.mergingHeld(fresh, held: Self.viewsHeld(held)) == fresh)
        // An all-view Session whose Pane is open elsewhere.
        let viewSession = Self.session(.pane(view))
        #expect(Snapshot.mergingHeld(fresh, held: Self.viewsHeld([Self.window([viewSession])])) == fresh)
    }

    // MARK: - Through the store

    private func makeStore(_ snapshot: Snapshot, remoteOn: Bool, remoteViews: Bool = false) -> AppStateStore {
        let defaults = testDefaults.defaults
        defaults.set(remoteOn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        let flags = FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: remoteViews)
        let channel = FakeRemoteChannel()
        let store = AppStateStore(preferences: defaults, featureFlags: flags, layoutSnapshot: snapshot, remoteRestoreSpec: { server, request in
            RemoteTabSpec(server: server, request: request, channel: channel, clock: TestClock())
        })
        store.isBattyActiveProvider = { false }
        return store
    }

    private func tempFile() -> HostLayoutFile {
        HostLayoutFile(url: FileManager.default.temporaryDirectory.appendingPathComponent("HostLayoutHeldRemoteTests-\(UUID().uuidString).json"))
    }

    /// A Session of a mixed Pane (local, remote, local) beside a local Pane,
    /// and a remote-only Session.
    private struct Fixture {
        let mixedPaneID = UUID()
        let otherPaneID = UUID()
        let sessionID = UUID()
        let windowID = UUID()
        let splitID = UUID()
        let first = HostLayoutHeldRemoteTests.local()
        let remote = HostLayoutHeldRemoteTests.remote(terminal: "t1")
        let last = HostLayoutHeldRemoteTests.local()
        let other = HostLayoutHeldRemoteTests.local()
        let remoteSession = HostLayoutHeldRemoteTests.session(.pane(HostLayoutHeldRemoteTests.pane([HostLayoutHeldRemoteTests.remote(terminal: "t2")])))

        var snapshot: Snapshot {
            let mixed = HostLayoutHeldRemoteTests.pane(mixedPaneID, [first, remote, last], active: remote.id)
            let otherPane = HostLayoutHeldRemoteTests.pane(otherPaneID, [other])
            let main = HostLayoutHeldRemoteTests.session(sessionID, .split(id: splitID, direction: .horizontal, ratio: 0.5, first: .pane(mixed), second: .pane(otherPane)))
            var localMixed = mixed
            localMixed.tabs = [first, last]
            localMixed.activeTabID = first.id
            let localMain = HostLayoutHeldRemoteTests.session(sessionID, .split(id: splitID, direction: .horizontal, ratio: 0.5, first: .pane(localMixed), second: .pane(otherPane)))
            return Snapshot(
                windows: [HostLayoutHeldRemoteTests.window(windowID, [localMain])],
                windowsWithRemote: [HostLayoutHeldRemoteTests.window(windowID, [main, remoteSession])]
            )
        }
    }

    @Test func gateClosedLaunchHoldsTheSkippedRemoteRecords() {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let closed = makeStore(fixture.snapshot, remoteOn: false)
        #expect(closed.heldRemoteLayout == Self.tabsHeld(fixture.snapshot.windowsWithRemote ?? []))
        #expect(closed.remoteTabs().isEmpty)

        let open = makeStore(fixture.snapshot, remoteOn: true)
        #expect(open.heldRemoteLayout == nil)
        #expect(open.remoteTabs().count == 2)

        let nothingRemote = makeStore(Snapshot(windows: fixture.snapshot.windows), remoteOn: false)
        #expect(nothingRemote.heldRemoteLayout == nil)
    }

    @Test func persistWithTheGateClosedKeepsTheRemoteRecordsAndTheLocalChanges() throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let store = makeStore(fixture.snapshot, remoteOn: false)
        let tabs = store.windows.flatMap(\.sessions).flatMap { $0.tree.allPanes.flatMap(\.tabs) }
        let renamed = try #require(tabs.first { $0.id == fixture.other.id })
        renamed.titleOverride = "renamed"
        let file = tempFile()
        defer { file.remove() }
        let persistence = HostSessionPersistence(file: file, gate: { true })
        #expect(persistence.persist(store: store))
        let written = try #require(file.read())

        let localPanes = written.windows.flatMap(\.sessions).flatMap(\.layout.panes)
        #expect(localPanes.flatMap(\.tabs).allSatisfy { !$0.isRemote })
        #expect(localPanes.first { $0.id == fixture.otherPaneID }?.tabs.first?.titleOverride == "renamed")

        let full = try #require(written.windowsWithRemote)
        #expect(full.flatMap(\.sessions).map(\.id) == [fixture.sessionID, fixture.remoteSession.id])
        let mixed = try #require(full.flatMap(\.sessions).flatMap(\.layout.panes).first { $0.id == fixture.mixedPaneID })
        #expect(mixed.tabs.map(\.id) == [fixture.first.id, fixture.remote.id, fixture.last.id])
        #expect(full.flatMap(\.sessions).flatMap(\.layout.panes).first { $0.id == fixture.otherPaneID }?.tabs.first?.titleOverride == "renamed")
    }

    @Test func gateClosedThenOpenRoundTripRestoresTheRemoteTabs() throws {
        defer { testDefaults.tearDown() }
        let fixture = Fixture()
        let closed = makeStore(fixture.snapshot, remoteOn: false)
        let file = tempFile()
        defer { file.remove() }
        #expect(HostSessionPersistence(file: file, gate: { true }).persist(store: closed))
        let written = try #require(HostSessionPersistence.launchSnapshot(file: file, gateOn: true))

        let open = makeStore(written, remoteOn: true)
        let ids = open.remoteTabs().map(\.id)
        #expect(ids.count == 2)
        #expect(ids.contains(fixture.remote.id))
        let mixed = try #require(open.windows.flatMap(\.sessions).flatMap { $0.tree.allPanes }.first { $0.id == fixture.mixedPaneID })
        #expect(mixed.tabs.map(\.id) == [fixture.first.id, fixture.remote.id, fixture.last.id])
        #expect(open.windows.flatMap(\.sessions).map(\.id) == [fixture.sessionID, fixture.remoteSession.id])
    }
    /// A Session of a remote Tab's Pane beside a remote System Metrics
    /// Pane, beside a local Pane.
    private struct ViewFixture {
        let sessionID = UUID()
        let windowID = UUID()
        let remotePaneID = UUID()
        let localPaneID = UUID()
        let remote = HostLayoutHeldRemoteTests.remote(terminal: "t1")
        let local = HostLayoutHeldRemoteTests.local()
        let view = HostLayoutHeldRemoteTests.remoteView()

        var snapshot: Snapshot {
            let remotePane = HostLayoutHeldRemoteTests.pane(remotePaneID, [remote])
            let localPane = HostLayoutHeldRemoteTests.pane(localPaneID, [local])
            let full = HostLayoutHeldRemoteTests.session(sessionID, .split(id: UUID(), direction: .horizontal, ratio: 0.5,
                first: .split(id: UUID(), direction: .vertical, ratio: 0.5, first: .pane(remotePane), second: .pane(view)),
                second: .pane(localPane)))
            return Snapshot(
                windows: [HostLayoutHeldRemoteTests.window(windowID, [HostLayoutHeldRemoteTests.session(sessionID, .pane(localPane))])],
                windowsWithRemote: [HostLayoutHeldRemoteTests.window(windowID, [full])]
            )
        }
    }

    @Test func viewsGateClosedLaunchHoldsTheRemoteViewRecords() {
        defer { testDefaults.tearDown() }
        let fixture = ViewFixture()
        let snapshot = fixture.snapshot
        // The views flag off, Remote Terminals on: only the views are held.
        let flagOff = makeStore(snapshot, remoteOn: true, remoteViews: false)
        #expect(flagOff.heldRemoteLayout == Snapshot.HeldRemote(windows: snapshot.windowsWithRemote ?? [], tabs: false, views: true))
        #expect(flagOff.remoteTabs().count == 1)
        // Remote Terminals off: both.
        let optOut = makeStore(snapshot, remoteOn: false, remoteViews: true)
        #expect(optOut.heldRemoteLayout == Snapshot.HeldRemote(windows: snapshot.windowsWithRemote ?? [], tabs: true, views: true))
        // Both gates open: nothing held.
        let open = makeStore(snapshot, remoteOn: true, remoteViews: true)
        #expect(open.heldRemoteLayout == nil)
        #expect(open.windows.flatMap(\.sessions).flatMap(\.tree.allPanes).contains { $0.id == fixture.view.id })
    }

    @Test func remoteTabsBuiltWithTheTerminalsGateOpenAreNotPutBack() throws {
        defer { testDefaults.tearDown() }
        let fixture = ViewFixture()
        let store = makeStore(fixture.snapshot, remoteOn: true, remoteViews: false)
        // Non-default: the user closes the remote Tab the launch built.
        #expect(store.remoteTabs().map(\.id) == [fixture.remote.id])
        store.closeTab(id: fixture.remote.id)
        #expect(store.remoteTabs().isEmpty)
        let file = tempFile()
        defer { file.remove() }
        #expect(HostSessionPersistence(file: file, gate: { true }).persist(store: store))
        let written = try #require(file.read())
        let panes = try #require(written.windowsWithRemote).flatMap(\.sessions).flatMap(\.layout.panes)
        #expect(!panes.flatMap(\.tabs).contains { $0.id == fixture.remote.id })
        #expect(panes.contains { $0.id == fixture.view.id && $0.isRemoteView })
    }

    @Test func remoteTabClosedInAMixedPaneWithTheTerminalsGateOpenIsNotPutBack() throws {
        defer { testDefaults.tearDown() }
        let sessionID = UUID(), windowID = UUID(), paneID = UUID()
        let local = Self.local(), remote = Self.remote(terminal: "t1"), view = Self.remoteView()
        let localOnly = Self.pane(paneID, [local])
        let mixed = Self.pane(paneID, [local, remote])
        let full = Self.session(sessionID, .split(id: UUID(), direction: .horizontal, ratio: 0.5, first: .pane(mixed), second: .pane(view)))
        let snapshot = Snapshot(
            windows: [Self.window(windowID, [Self.session(sessionID, .pane(localOnly))])],
            windowsWithRemote: [Self.window(windowID, [full])]
        )
        let store = makeStore(snapshot, remoteOn: true, remoteViews: false)
        // Non-default: the user closes the remote Tab the launch built beside a local one.
        #expect(store.remoteTabs().map(\.id) == [remote.id])
        store.closeTab(id: remote.id)
        #expect(store.remoteTabs().isEmpty)
        let file = tempFile()
        defer { file.remove() }
        #expect(HostSessionPersistence(file: file, gate: { true }).persist(store: store))
        let written = try #require(file.read())
        let panes = try #require(written.windowsWithRemote).flatMap(\.sessions).flatMap(\.layout.panes)
        #expect(!panes.flatMap(\.tabs).contains { $0.id == remote.id })
        #expect(panes.first { $0.id == paneID }?.tabs.map(\.id) == [local.id])
        #expect(panes.contains { $0.id == view.id && $0.isRemoteView })
    }

    @Test func persistWithTheViewsGateClosedKeepsRemoteViewsAndLocalChanges() throws {
        defer { testDefaults.tearDown() }
        let fixture = ViewFixture()
        let store = makeStore(fixture.snapshot, remoteOn: true, remoteViews: false)
        let tab = try #require(store.windows.flatMap(\.sessions).flatMap { $0.tree.allPanes.flatMap(\.tabs) }.first { $0.id == fixture.local.id })
        tab.titleOverride = "renamed"
        let file = tempFile()
        defer { file.remove() }
        #expect(HostSessionPersistence(file: file, gate: { true }).persist(store: store))
        let written = try #require(file.read())
        let full = try #require(written.windowsWithRemote).flatMap(\.sessions).flatMap(\.layout.panes)
        #expect(full.map(\.id) == [fixture.remotePaneID, fixture.view.id, fixture.localPaneID])
        #expect(full.first { $0.id == fixture.view.id } == fixture.view)
        #expect(full.first { $0.id == fixture.localPaneID }?.tabs.first?.titleOverride == "renamed")
        // Older readers' copies never see it.
        #expect(!written.windows.flatMap(\.sessions).flatMap(\.layout.panes).contains { $0.isRemoteView })
        #expect(!(written.windowsWithViews ?? []).flatMap(\.sessions).flatMap(\.layout.panes).contains { $0.isRemoteView })
    }

    @Test func viewsGateClosedThenOpenRoundTripRestoresTheRemoteViews() throws {
        defer { testDefaults.tearDown() }
        let fixture = ViewFixture()
        let closed = makeStore(fixture.snapshot, remoteOn: true, remoteViews: false)
        #expect(!closed.windows.flatMap(\.sessions).flatMap(\.tree.allPanes).contains { $0.id == fixture.view.id })
        let file = tempFile()
        defer { file.remove() }
        #expect(HostSessionPersistence(file: file, gate: { true }).persist(store: closed))
        let written = try #require(HostSessionPersistence.launchSnapshot(file: file, gateOn: true))

        let open = makeStore(written, remoteOn: true, remoteViews: true)
        let view = try #require(open.windows.flatMap(\.sessions).flatMap(\.tree.allPanes).first { $0.id == fixture.view.id })
        #expect(view.kind == .systemMetrics)
        #expect(view.source.server?.pin == Self.pin)
        #expect(view.content is RemoteViewRestoringPaneContent)
        view.content?.tearDown()
    }
}
