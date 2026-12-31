// BellSeenRuleTests.swift

import AppKit
import Foundation
import Observation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

private nonisolated final class ChangeFlag: @unchecked Sendable {
    var fired = false
}

/// A window that reports a sheet parent. No real sheet is begun, because one
/// can surface on the user's screen (#0762); `AuxiliaryWindowGateTests` covers
/// the walk up from a real one.
@MainActor
private final class StubSheet: NSWindow {
    weak var stubParent: NSWindow?
    override var sheetParent: NSWindow? { stubParent }
}

/// The rule for when a bell counts as seen (#1157), one test per row of the
/// table in `docs/notifications.md` section 4, and what marks a front Tab
/// read when the user comes back. The `NSWindow`s are never shown.
@MainActor
final class BellSeenRuleTests {
    nonisolated enum Source: CaseIterable, Sendable {
        case bel, osc, notify
    }

    private let testDefaults = TestDefaults()
    private var nsWindows: [NSWindow] = []

    @MainActor deinit { testDefaults.tearDown() }

    private func makeStore(active: Bool, notifier: BellNotifying? = nil) -> AppStateStore {
        let store = AppStateStore(notifier: notifier, preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { active }
        store.keyWindowProvider = { nil }
        return store
    }

    private func makeNSWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        nsWindows.append(window)
        return window
    }

    private func makeSheet(over parent: NSWindow) -> NSWindow {
        let sheet = StubSheet(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50),
                              styleMask: [.titled], backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        sheet.stubParent = parent
        nsWindows.append(sheet)
        return sheet
    }

    private func frontTab(_ window: WindowRuntime) -> TabRuntime {
        window.sessions[0].focusedPaneAnyKind.activeTab!
    }

    /// Two registered Windows with one Session each; `w2` is the last used.
    private struct TwoWindows {
        let store: AppStateStore
        let w1: WindowRuntime
        let w2: WindowRuntime
        let ns1: NSWindow
        let ns2: NSWindow
        let tab1: TabRuntime
        let tab2: TabRuntime
    }

    private func makeTwoWindows(active: Bool, notifier: BellNotifying? = nil) -> TwoWindows {
        let store = makeStore(active: active, notifier: notifier)
        let w1 = store.windows[0]
        let w2 = store.openWindowRuntime(for: WindowID())
        let ns1 = makeNSWindow(), ns2 = makeNSWindow()
        store.registerNSWindow(ns1, for: w1.id)
        store.registerNSWindow(ns2, for: w2.id)
        store.contentWindowBecameKey(w1.id)
        store.contentWindowBecameKey(w2.id)
        return TwoWindows(store: store, w1: w1, w2: w2, ns1: ns1, ns2: ns2, tab1: frontTab(w1), tab2: frontTab(w2))
    }

    /// The user comes back to `window`: Batty is active and `ns` is key.
    private func comeBack(_ store: AppStateStore, to window: WindowRuntime, _ ns: NSWindow) {
        store.isBattyActiveProvider = { true }
        store.keyWindowProvider = { ns }
        store.contentWindowBecameKey(window.id)
    }

    /// One registered Window that is key, with Batty active.
    private func makeKeyWindow() -> (store: AppStateStore, window: WindowRuntime) {
        let store = makeStore(active: true)
        let ns = makeNSWindow()
        store.registerNSWindow(ns, for: store.windows[0].id)
        store.keyWindowProvider = { ns }
        return (store, store.windows[0])
    }

    private func ask(_ store: AppStateStore, _ tab: TabRuntime) {
        store.requestDesktopNotification(in: tab, title: "", body: "Claude needs your permission")
    }

    private func expectUnread(_ store: AppStateStore, _ window: WindowRuntime, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(store.bellFeed.entries.count == 1, sourceLocation: sourceLocation)
        #expect(store.bellFeed.unseenCount == 1, sourceLocation: sourceLocation)
        #expect(window.sessions[0].unseenBellCount == 1, sourceLocation: sourceLocation)
    }

    private func expectRead(_ store: AppStateStore, _ window: WindowRuntime, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(store.bellFeed.entries.count == 1, "the row stays", sourceLocation: sourceLocation)
        #expect(store.bellFeed.unseenCount == 0, sourceLocation: sourceLocation)
        #expect(window.sessions[0].unseenBellCount == 0, sourceLocation: sourceLocation)
    }

    // MARK: - Batty active

    @Test func keyVisibleWindowsFrontTabAddsNothing() {
        let f = makeTwoWindows(active: true)
        f.store.keyWindowProvider = { [ns = f.ns1] in ns }
        ask(f.store, f.tab1)
        #expect(f.store.bellFeed.entries.isEmpty)
    }

    @Test func anotherKeyWindowMakesTheBellUnreadWithABanner() {
        let spy = SpyBellNotifier()
        let f = makeTwoWindows(active: true, notifier: spy)
        f.store.keyWindowProvider = { [ns = f.ns2] in ns }
        ask(f.store, f.tab1)
        expectUnread(f.store, f.w1)
        #expect(spy.postedEntries.count == 1)
    }

    @Test func backWindowBellWhileAnAuxiliaryWindowIsKeyIsNotDropped() {
        let f = makeTwoWindows(active: true)
        let settings = makeNSWindow()
        f.store.keyWindowProvider = { settings }
        ask(f.store, f.tab1)
        expectUnread(f.store, f.w1)
        #expect(f.store.recordCLINotification(tabID: f.tab1.id, title: "Done", body: nil, playSound: false).reply?.dropReason == nil)
    }

    @Test func settingsKeyMakesTheLastUsedWindowsBellUnread() {
        let spy = SpyBellNotifier()
        let f = makeTwoWindows(active: true, notifier: spy)
        #expect(f.store.defaultTargetWindow() === f.w2, "precondition")
        let settings = makeNSWindow()
        f.store.keyWindowProvider = { settings }
        ask(f.store, f.tab2)
        expectUnread(f.store, f.w2)
        #expect(spy.postedEntries.count == 1)
    }

    @Test func aSheetOverTheWindowStillCountsAsLooking() {
        let f = makeTwoWindows(active: true)
        let sheet = makeSheet(over: f.ns1)
        f.store.keyWindowProvider = { sheet }
        ask(f.store, f.tab1)
        #expect(f.store.bellFeed.entries.isEmpty)
    }

    @Test func aPopoverOverTheWindowStillCountsAsLooking() {
        let f = makeTwoWindows(active: true)
        let popover = makeNSWindow()
        f.ns1.addChildWindow(popover, ordered: .above)
        defer { f.ns1.removeChildWindow(popover) }
        #expect(popover.parent === f.ns1, "precondition")
        f.store.keyWindowProvider = { popover }
        ask(f.store, f.tab1)
        #expect(f.store.bellFeed.entries.isEmpty)
    }

    @Test func aSheetOverAnotherWindowDoesNot() {
        let f = makeTwoWindows(active: true)
        let sheet = makeSheet(over: f.ns2)
        f.store.keyWindowProvider = { sheet }
        ask(f.store, f.tab1)
        expectUnread(f.store, f.w1)
    }

    @Test func withNoKeyWindowTheLastUsedVisibleWindowCountsAsLooking() {
        let f = makeTwoWindows(active: true)
        ask(f.store, f.tab2)
        #expect(f.store.bellFeed.entries.isEmpty)
        ask(f.store, f.tab1)
        expectUnread(f.store, f.w1)
    }

    @Test func bellWhileTheOnlyWindowIsNotVisibleIsNotDropped() {
        let store = makeStore(active: true)
        let window = store.windows[0]
        window.setWindowVisible(false)
        ask(store, frontTab(window))
        expectUnread(store, window)
    }

    // MARK: - Another app active

    @Test func backWindowBellWhileBattyIsInTheBackgroundIsUnread() {
        let f = makeTwoWindows(active: false)
        #expect(f.store.defaultTargetWindow() === f.w2, "precondition")
        ask(f.store, f.tab1)
        expectUnread(f.store, f.w1)
    }

    @Test func backgroundLastUsedVisibleWindowStaysReadAndPosts() {
        let spy = SpyBellNotifier()
        let f = makeTwoWindows(active: false, notifier: spy)
        ask(f.store, f.tab2)
        expectRead(f.store, f.w2)
        #expect(spy.postedEntries.count == 1)
    }

    @Test func backgroundLastUsedHiddenWindowIsUnread() {
        let f = makeTwoWindows(active: false)
        f.w2.setWindowVisible(false)
        ask(f.store, f.tab2)
        expectUnread(f.store, f.w2)
    }

    // MARK: - Every source, and what doesn't change

    @Test func aVisibleSplitPaneThatIsNotFocusedIsUnread() throws {
        let store = makeStore(active: true)
        let session = store.sessions[0]
        let original = session.focusedPaneAnyKind
        let addedID = try #require(store.splitPane(id: original.id, direction: .horizontal))
        session.tree.focusedPaneID = original.id
        let added = try #require(session.tree.allPanes.first { $0.id == addedID })
        ask(store, try #require(added.activeTab))
        expectUnread(store, store.windows[0])
    }

    @Test(arguments: Source.allCases)
    func allThreeSourcesFollowTheRule(source: Source) {
        let f = makeTwoWindows(active: true)
        func ring(_ tab: TabRuntime) {
            switch source {
            case .bel: f.store.ringBell(in: tab)
            case .osc: ask(f.store, tab)
            case .notify: f.store.recordCLINotification(tabID: tab.id, title: "Done", body: nil, playSound: false)
            }
        }
        f.store.keyWindowProvider = { [ns = f.ns1] in ns }
        ring(f.tab1)
        #expect(f.store.bellFeed.entries.isEmpty)

        let settings = makeNSWindow()
        f.store.keyWindowProvider = { settings }
        ring(f.tab1)
        expectUnread(f.store, f.w1)
    }

    @Test func mutedStillAddsNothing() {
        let spy = SpyBellNotifier()
        let f = makeTwoWindows(active: false, notifier: spy)
        f.w1.sessions[0].notificationsMuted = true
        ask(f.store, f.tab1)
        #expect(f.store.bellFeed.entries.isEmpty)
        #expect(f.w1.sessions[0].unseenBellCount == 0)
        #expect(spy.postedEntries.isEmpty)
    }

    @Test func theDecisionRecordHoldsTheWindowsFacts() throws {
        let f = makeTwoWindows(active: false)
        f.w2.setWindowVisible(false)
        ask(f.store, f.tab1)
        ask(f.store, f.tab2)
        let records = f.store.bellDecisionHistory.records
        #expect(records.map(\.windowVisible) == [true, false])
        #expect(records.map(\.windowInUse) == [false, true])
    }

    // MARK: - Coming back

    @Test func becomingKeyMarksTheFrontTabRead() {
        let f = makeTwoWindows(active: true)
        f.store.keyWindowProvider = { [ns = f.ns2] in ns }
        ask(f.store, f.tab1)
        expectUnread(f.store, f.w1)

        f.store.keyWindowProvider = { [ns = f.ns1] in ns }
        f.store.contentWindowBecameKey(f.w1.id)
        expectRead(f.store, f.w1)
    }

    @Test func becomingVisibleMarksTheFrontTabRead() {
        let (store, window) = makeKeyWindow()
        window.setWindowVisible(false)
        ask(store, frontTab(window))
        expectUnread(store, window)

        window.setWindowVisible(true)
        expectRead(store, window)
    }

    @Test func becomingVisibleBehindAnotherWindowMarksNothing() {
        let f = makeTwoWindows(active: true)
        f.store.keyWindowProvider = { [ns = f.ns2] in ns }
        f.w1.setWindowVisible(false)
        ask(f.store, f.tab1)
        f.w1.setWindowVisible(true)
        expectUnread(f.store, f.w1)
    }

    /// Uncovering a corner of the last used Window with another app in front.
    @Test func becomingVisibleWhileAnotherAppIsActiveMarksNothing() {
        let f = makeTwoWindows(active: false)
        f.w2.setWindowVisible(false)
        ask(f.store, f.tab2)
        expectUnread(f.store, f.w2)

        f.w2.setWindowVisible(true)
        expectUnread(f.store, f.w2)

        comeBack(f.store, to: f.w2, f.ns2)
        expectRead(f.store, f.w2)
    }

    @Test func activatingWithNoKeyWindowYetMarksNothing() {
        let f = makeTwoWindows(active: false)
        f.w2.setWindowVisible(false)
        ask(f.store, f.tab2)
        f.w2.setWindowVisible(true)
        f.store.isBattyActiveProvider = { true }
        #expect(f.store.keyWindowProvider() == nil, "precondition")
        f.store.applicationActiveDidChange(true)
        expectUnread(f.store, f.w2)
    }

    @Test func activatingBattyMarksOnlyTheWindowInUse() {
        let f = makeTwoWindows(active: false)
        f.w2.setWindowVisible(false)
        ask(f.store, f.tab1)
        ask(f.store, f.tab2)
        // Settings in front: the hidden Window comes into view behind it.
        let settings = makeNSWindow()
        f.store.isBattyActiveProvider = { true }
        f.store.keyWindowProvider = { settings }
        f.w2.setWindowVisible(true)
        f.store.applicationActiveDidChange(true)
        #expect(f.store.bellFeed.unseenCount == 2, "Settings is in front, so the user is looking at neither")

        f.store.keyWindowProvider = { [ns = f.ns2] in ns }
        f.store.applicationActiveDidChange(true)
        #expect(f.w1.sessions[0].unseenBellCount == 1)
        #expect(f.w2.sessions[0].unseenBellCount == 0)
        #expect(f.store.bellFeed.unseenCount == 1)
    }

    @Test func comingBackKeepsTheRows() {
        let f = makeTwoWindows(active: false)
        f.store.requestDesktopNotification(in: f.tab1, title: "one", body: "")
        f.store.requestDesktopNotification(in: f.tab1, title: "two", body: "")
        let before = f.store.bellFeed.entries.map(\.id)
        #expect(before.count == 2, "precondition")
        comeBack(f.store, to: f.w1, f.ns1)
        #expect(f.store.bellFeed.entries.map(\.id) == before)
        #expect(f.store.bellFeed.unseenCount == 0)
    }

    @Test func comingBackLeavesADueReminderUnread() {
        let f = makeTwoWindows(active: false)
        let now = Date()
        f.store.firedReminders.record(FiredReminder(
            id: UUID(), sessionID: f.w1.sessions[0].id, windowID: f.w1.id.value,
            note: "check CI", createdAt: now, dueAt: now, firedAt: now))
        ask(f.store, f.tab1)
        comeBack(f.store, to: f.w1, f.ns1)
        expectRead(f.store, f.w1)
        #expect(f.store.firedReminders.unseenCount == 1)
    }

    @Test func comingBackLeavesOtherTabsUnread() {
        let f = makeTwoWindows(active: false)
        let other = f.w1.sessions[0].focusedPaneAnyKind.addTab()
        f.w1.sessions[0].focusedPaneAnyKind.activeTabID = f.tab1.id
        ask(f.store, other)
        ask(f.store, f.tab1)
        #expect(f.w1.sessions[0].unseenBellCount == 2, "precondition")
        comeBack(f.store, to: f.w1, f.ns1)
        #expect(f.tab1.unseenBellCount == 0)
        #expect(other.unseenBellCount == 1)
        #expect(f.w1.sessions[0].unseenBellCount == 1)
    }

    @Test func aSecondReturnWritesNothing() {
        let f = makeTwoWindows(active: false)
        ask(f.store, f.tab1)
        comeBack(f.store, to: f.w1, f.ns1)
        expectRead(f.store, f.w1)
        let changed = ChangeFlag()
        let session = f.w1.sessions[0]
        withObservationTracking {
            _ = f.store.bellFeed.entries
            _ = session.unseenBellCount
            _ = f.tab1.unseenBellCount
        } onChange: { changed.fired = true }
        f.store.contentWindowBecameKey(f.w1.id)
        f.store.applicationActiveDidChange(true)
        #expect(!changed.fired)
    }

    @Test func closingTheSelectedSessionOfAHiddenWindowKeepsItsNeighbourUnread() {
        let (store, window) = makeKeyWindow()
        let neighbour = window.sessions[0]
        let waiting = frontTab(window)
        let closing = window.addSession(title: "Agent")
        #expect(window.selectedSessionID == closing.id, "precondition")
        ask(store, waiting)
        window.setWindowVisible(false)

        window.removeSession(id: closing.id)
        #expect(window.selectedSessionID == neighbour.id, "precondition")
        expectUnread(store, window)

        window.setWindowVisible(true)
        expectRead(store, window)
    }

    @Test func closingTheSelectedSessionWhileAnotherAppIsActiveKeepsItsNeighbourUnread() {
        let (store, window) = makeKeyWindow()
        store.isBattyActiveProvider = { false }
        let neighbour = window.sessions[0]
        let waiting = frontTab(window)
        let closing = window.addSession(title: "Agent")
        ask(store, waiting)
        let now = Date()
        store.firedReminders.record(FiredReminder(
            id: UUID(), sessionID: neighbour.id, windowID: window.id.value,
            note: "check CI", createdAt: now, dueAt: now, firedAt: now))

        window.removeSession(id: closing.id)
        #expect(window.selectedSessionID == neighbour.id, "precondition")
        expectUnread(store, window)
        #expect(store.firedReminders.unseenCount == 1)
    }
}
