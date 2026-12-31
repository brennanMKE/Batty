// MenuBarModelTests.swift

import AppKit
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

@MainActor
struct MenuBarModelTests {
    private static func titled(_ title: String) -> RemoteTerminalSnapshot {
        RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller), metadata: TerminalMetadata(title: title))
    }

    private static func bell() -> BellFeedEntry {
        BellFeedEntry(timestamp: Date(), windowID: UUID(), sessionID: UUID(), paneID: UUID(), tabID: UUID(), surfaceID: UUID(), message: nil, seen: false)
    }

    @Test func startMakesTheFirstSnapshot() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        #expect(f.makes == 1)
        #expect(f.model.snapshot.hasWindow)
        #expect(f.model.snapshot.newItemEnabled)
        #expect(f.turns.isEmpty)
    }

    @Test func equalSnapshotDoesNotNotify() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        f.store.bellFeed.record(Self.bell())
        f.turns.runOne()
        #expect(f.model.snapshot.hasUnseenBells)
        let makes = f.makes
        let notified = f.notifies {
            f.store.bellFeed.record(Self.bell())
            f.turns.runOne()
        }
        #expect(f.makes == makes + 1, "the second bell was read")
        #expect(!notified)
    }

    @Test func remoteMetadataTitleInABackgroundTabDoesNotNotify() throws {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let tab = try #require(f.remote.tab(f.store.createRemoteTerminal(in: f.window)))
        let remote = try #require(tab.remote)
        remote.apply(Self.titled("one"))
        f.window.addSession()
        f.turns.runOne()
        #expect(f.window.selectedSession?.focusedTerminalPane?.tabs.contains { $0.id == tab.id } == false)

        let makes = f.makes
        var rowsNotified = false
        let notified = f.notifies {
            rowsNotified = f.notifiesRows {
                for title in ["two", "three"] {
                    remote.apply(Self.titled(title))
                    f.turns.runOne()
                }
            }
        }
        #expect(f.makes == makes + 2, "each title was read")
        #expect(!notified)
        #expect(!rowsNotified)
    }

    /// What `RemoteTitleMenuTests` relies on: a title in the focused remote terminal's own
    /// output (OSC 2) changes its item, so only the freeze keeps an open menu as it is.
    @Test func focusedRemoteTitleChangesItsRowOnlyWithNoMenuOpen() throws {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let tab = try #require(f.remote.tab(f.store.createRemoteTerminal(in: f.window)))
        try #require(tab.remote).apply(Self.titled("from the server"))
        f.turns.runOne()
        let setTitle = try #require(tab.terminalDelegate.onTitleChange)

        let whileClosed = f.notifiesRows {
            setTitle("remote-title-1")
            f.turns.runOne()
        }
        #expect(whileClosed)
        #expect(f.model.tabRows.last?.title == "remote-title-1")

        f.menus.begin(f.menus.main)
        let whileOpen = f.notifiesRows {
            setTitle("remote-title-2")
            f.turns.runOne()
        }
        #expect(!whileOpen)
        #expect(f.model.tabRows.last?.title == "remote-title-1")

        f.menus.end(f.menus.main)
        f.turns.runOne()
        #expect(f.model.tabRows.last?.title == "remote-title-2")
    }

    @Test func registryRefreshDoesNotNotify() async {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let calls = FakeTargetedGatewayCalls()
        calls.answer("device", pin: "aa11", with: .success(.device(DeviceInfo(deviceName: "Batty", keyHash: "cc33", permissions: ["controlOwn"]))))
        calls.answer("terminals", pin: "aa11", with: .success(.terminals([])))
        f.store.remoteCalls = calls
        let registry = f.store.remoteTerminalRegistry
        defer { registry.stop() }
        await registry.refresh(pins: ["aa11"])
        f.turns.runOne()

        let flag = MenuChangeFlag()
        withObservationTracking { _ = f.model.snapshot } onChange: { flag.fired = true }
        let makes = f.makes
        await registry.refresh(pins: ["aa11"])
        f.turns.runOne()
        #expect(f.makes == makes + 1, "the refresh was read")
        #expect(!flag.fired)
    }

    @Test func focusedTabTitleNotifiesOnce() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let tab = f.remote.firstPane.tabs[0]
        let makes = f.makes
        let notified = f.notifiesRows {
            tab.receiveTitleChange("one")
            tab.receiveTitleChange("two")
            tab.receiveTitleChange("three")
            #expect(f.makes == makes, "nothing is made inside the change")
            f.turns.runOne()
        }
        #expect(notified)
        #expect(f.makes == makes + 1)
        #expect(f.model.tabRows.first?.title == "three")
        #expect(f.turns.isEmpty)
    }

    @Test func noUpdateWhileTracking() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let tab = f.remote.firstPane.tabs[0]
        let before = f.model.snapshot
        let rowsBefore = [f.model.sessionRows, f.model.tabRows]
        f.menus.begin(f.menus.main)
        let makes = f.makes
        var rowsNotified = false
        let notified = f.notifies {
            rowsNotified = f.notifiesRows {
                tab.receiveTitleChange("one")
                f.turns.runOne()
                f.store.bellFeed.record(Self.bell())
                f.turns.runOne()
                f.window.addSession()
                f.turns.runOne()
                f.store.remoteServerDirectory.noteCreateRefused(pin: "aa11")
                f.turns.runOne()
                f.menus.center.post(name: UserDefaults.didChangeNotification, object: nil)
                f.turns.runOne()
            }
        }
        #expect(f.makes == makes)
        #expect(!notified)
        #expect(!rowsNotified)
        #expect(f.model.snapshot == before)
        #expect([f.model.sessionRows, f.model.tabRows] == rowsBefore)
        #expect(f.model.isPending)
    }

    @Test func pendingUpdateIsAppliedAfterTrackingEnds() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let tab = f.remote.firstPane.tabs[0]
        f.menus.begin(f.menus.main)
        tab.receiveTitleChange("one")
        f.turns.runOne()
        tab.receiveTitleChange("two")
        let makes = f.makes
        let duringEnd = f.notifiesRows { f.menus.end(f.menus.main) }
        #expect(!duringEnd)
        #expect(f.makes == makes, "not inside the notification")
        let nextTurn = f.notifiesRows { f.turns.runOne() }
        #expect(nextTurn)
        #expect(!f.model.isPending)
        #expect(f.model.tabRows.first?.title == "two")
        tab.receiveTitleChange("three")
        f.turns.runOne()
        #expect(f.model.tabRows.first?.title == "three", "observed again")
    }

    /// The chosen item's action runs between the end and the next turn.
    @Test func pendingUpdateIsAppliedWhenTheActionClosesTheLastWindow() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        f.store.terminateHandler = {}
        f.menus.begin(f.menus.main)
        f.remote.firstPane.tabs[0].receiveTitleChange("one")
        f.turns.runOne()
        f.menus.end(f.menus.main)
        f.store.removeWindow(id: f.window.id)
        f.turns.runOne()
        #expect(!f.model.snapshot.hasWindow)
        #expect(f.model.sessionRows.isEmpty)
        #expect(!f.model.isPending)
    }

    @Test func reopeningBeforeThePendingTurnKeepsItPending() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        f.menus.begin(f.menus.main)
        f.remote.firstPane.tabs[0].receiveTitleChange("one")
        f.turns.runOne()
        f.menus.end(f.menus.main)
        f.menus.begin(f.menus.main)
        let notified = f.notifiesRows { f.turns.runOne() }
        #expect(!notified)
        #expect(f.model.isPending)
        f.menus.end(f.menus.main)
        f.turns.runOne()
        #expect(f.model.tabRows.first?.title == "one")
    }

    @Test func missedTrackingEndDoesNotFreezeTheMenus() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        f.menus.begin(f.menus.main)
        f.remote.firstPane.tabs[0].receiveTitleChange("one")
        f.turns.runOne()
        #expect(f.model.isPending)
        f.menus.idle.runOne()
        f.turns.runOne()
        #expect(!f.model.isPending)
        #expect(f.model.tabRows.first?.title == "one")
    }

    @Test func defaultsKeyWindowAndAppearanceChangesRefresh() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        f.remote.defaults.set(CmdNumberTarget.tabs.rawValue, forKey: SettingsPreference.cmdNumberTargetKey)
        f.menus.center.post(name: UserDefaults.didChangeNotification, object: nil)
        f.turns.runOne()
        #expect(!f.model.snapshot.cmdNumberSwitchesSessions)

        var makes = f.makes
        f.menus.center.post(name: NSWindow.didBecomeKeyNotification, object: nil)
        f.turns.runOne()
        #expect(f.makes == makes + 1)

        makes = f.makes
        f.changeAppearance()
        f.turns.runOne()
        #expect(f.makes == makes + 1)
    }

    /// Turning the opt-in off is not observed, so the observation from before
    /// it stays armed on `lastClosedRemoteTab`, which is no longer read.
    @Test func anObservationReplacedByARefreshIsIgnored() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        f.remote.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        f.menus.center.post(name: UserDefaults.didChangeNotification, object: nil)
        f.turns.runOne()
        #expect(f.model.snapshot.remote == nil)
        f.store.lastClosedRemoteTab = ClosedRemoteTab(server: RemoteFinishing.server, terminalID: "t1", role: .controller)
        #expect(f.turns.isEmpty)
        f.remote.firstPane.tabs[0].receiveTitleChange("one")
        #expect(!f.turns.isEmpty, "the newest observation still works")
    }

    /// A shortcut recorded in Settings reaches the menu bar without a menu
    /// ever opening.
    @Test func recordedShortcutReachesTheSnapshot() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let binding = ShortcutBinding(key: "j", modifiers: ShortcutAction.newTab.defaultBinding.modifiers)
        f.shortcuts.setBinding(binding, for: .newTab)
        f.turns.runOne()
        #expect(f.model.snapshot.bindings[.newTab] == binding)
    }

    // MARK: - Titles

    @Test func aTabTitleChangesOnlyTheTabRows() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let tab = f.remote.firstPane.tabs[0]
        var tabs = false
        var sessions = false
        let snapshot = f.notifies {
            sessions = f.notifies(reading: { _ = $0.sessionRows }) {
                tabs = f.notifies(reading: { _ = $0.tabRows }) {
                    tab.receiveTitleChange("working")
                    f.turns.runOne()
                }
            }
        }
        #expect(f.model.tabRows.first == MenuBarContent.Row(id: tab.id, title: "working"))
        #expect(tabs)
        #expect(!sessions)
        #expect(!snapshot)
    }

    @Test func aSessionTitleChangesOnlyTheSessionRows() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let session = f.window.sessions[0]
        var tabs = false
        var sessions = false
        let snapshot = f.notifies {
            tabs = f.notifies(reading: { _ = $0.tabRows }) {
                sessions = f.notifies(reading: { _ = $0.sessionRows }) {
                    f.store.renameSession(id: session.id, to: "Mine")
                    f.turns.runOne()
                }
            }
        }
        #expect(f.model.sessionRows.first == MenuBarContent.Row(id: session.id, title: "Mine"))
        #expect(sessions)
        #expect(!tabs)
        #expect(!snapshot)
    }

    @Test func rowsStayWhileAMenuIsOpen() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let before = [f.model.sessionRows, f.model.tabRows]
        #expect(before.allSatisfy { !$0.isEmpty })
        f.menus.begin(f.menus.main)
        let notified = f.notifiesRows {
            f.remote.firstPane.tabs[0].receiveTitleChange("working")
            f.turns.runOne()
            f.store.renameSession(id: f.window.sessions[0].id, to: "Mine")
            f.turns.runOne()
        }
        #expect(!notified)
        #expect([f.model.sessionRows, f.model.tabRows] == before)
        #expect(f.model.isPending)
    }

    @Test func rowsFollowWhenTheMenuCloses() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        f.menus.begin(f.menus.main)
        f.remote.firstPane.tabs[0].receiveTitleChange("working")
        f.store.renameSession(id: f.window.sessions[0].id, to: "Mine")
        f.turns.runOne()
        f.menus.end(f.menus.main)
        f.turns.runOne()
        #expect(f.model.tabRows.first?.title == "working")
        #expect(f.model.sessionRows.first?.title == "Mine")
    }

    @Test func equalRowsDoNotNotify() {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let makes = f.makes
        var snapshot = false
        let rows = f.notifiesRows {
            snapshot = f.notifies {
                f.store.bellFeed.record(Self.bell())
                f.turns.runOne()
            }
        }
        #expect(f.makes == makes + 1)
        #expect(snapshot, "the bell was read")
        #expect(!rows)
    }

    /// The terminal list named a run that Batty didn't know, and the server says which Project it is.
    @Test func aNewRunWaitsForTheMenuToClose() async {
        let f = MenuBarFixture(projectRuns: true)
        defer { f.tearDown() }
        let site = RunningProjectRowFixtures.run(name: "Site")
        await f.answerRuns([site])
        f.turns.runOne()
        #expect(f.model.snapshot.remote?.running.map(\.name) == ["Site"])
        f.menus.begin(f.menus.main)
        let (before, makes) = (f.model.snapshot, f.makes)
        await f.answerRuns([site, RunningProjectRowFixtures.run("7f1c1d2a-6e43-4c49-9c1b-8f6a3c2e4b10", run: "other", name: "Web")])
        f.turns.runOne()
        await f.answerRuns([])
        f.window.sessions[0].run = SessionRun(pin: "aa11", projectID: UUID(), runID: "run")
        f.turns.runOne()
        #expect(f.model.snapshot == before && f.makes == makes && f.model.isPending)
        f.menus.end(f.menus.main)
        f.turns.runOne()
        #expect(f.model.snapshot.remote?.running == [] && f.model.snapshot.remote?.canDetach == true)
    }
}
