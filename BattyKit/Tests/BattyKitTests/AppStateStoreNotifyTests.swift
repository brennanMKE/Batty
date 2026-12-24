// AppStateStoreNotifyTests.swift

import Foundation
import Testing
@testable import BattyKit

/// Covers `AppStateStore.recordCLINotification(tabID:title:body:playSound:)`
/// / `focusedTabIDFallback()` — #0284's XPC `notify` verb, the terminal step
/// of the agent loop. Distinct from `SessionMuteTests` (which exercises the
/// existing BEL/OSC-9 record sites): this covers the new CLI-originated
/// entry point and the attribution/mute/sound decisions #0284 pins.
@MainActor
struct AppStateStoreNotifyTests {

    // MARK: - Attribution: the headline property. A wrong-tab attribution
    // (e.g. always landing on the pane's active tab) must fail this test —
    // asserting only "some entry exists" or a count would pass identically
    // whether the entry landed on the targeted inactive tab or the active
    // one, so every id on the recorded entry is checked against the
    // *specific* non-active tab that was targeted.

    @Test func notifyingANonActiveTabAttributesTheEntryToThatExactTabNotTheActiveOne() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let pane = session.tree.allPanes[0]
        let originalTabID = pane.activeTabID
        // addTab() makes the new tab active, leaving originalTabID inactive
        // — the non-active tab this test deliberately targets.
        let newTab = pane.addTab()
        #expect(pane.activeTabID == newTab.id, "precondition: the new tab is now active")
        #expect(pane.activeTabID != originalTabID)

        let outcome = store.recordCLINotification(tabID: originalTabID, title: "Build finished", body: "0 errors", playSound: false)

        #expect(outcome.reply?.result == .recorded)
        #expect(store.bellFeed.entries.count == 1)
        let entry = try #require(store.bellFeed.entries.first)
        #expect(entry.tabID == originalTabID, "must attribute to the targeted tab")
        #expect(entry.tabID != pane.activeTabID, "must not default to the pane's active tab")
        #expect(entry.paneID == pane.id)
        #expect(entry.sessionID == session.id)
        #expect(entry.windowID == store.windows[0].id.value)
        #expect(entry.surfaceID == originalTabID, "surfaceID should carry the real tab id, not a throwaway random UUID")
        #expect(entry.message == "Build finished\n0 errors")
    }

    @Test func notifyingAnUnknownTabIDReportsUnknownTabAndRecordsNoEntry() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let outcome = store.recordCLINotification(tabID: UUID(), title: "Done", body: nil, playSound: false)
        #expect(outcome == .unknownTab)
        #expect(store.bellFeed.entries.isEmpty)
    }

    // MARK: - Message formatting

    @Test func aLongNotifyKeepsItsWholeStoredMessage() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let title = String(repeating: "_ __a ", count: 4_000), body = String(repeating: "b", count: 1_000)
        _ = store.recordCLINotification(tabID: store.sessions[0].focusedPaneAnyKind.activeTabID, title: title, body: body, playSound: false)
        let entry = try #require(store.bellFeed.entries.first)
        #expect(entry.message == title + "\n" + body)
        #expect(try #require(entry.displayText).count < 3 * BellText.displayLimit)
    }

    @Test func messageIsTitleAloneWhenNoBody() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let tabID = store.sessions[0].focusedPaneAnyKind.activeTabID
        store.recordCLINotification(tabID: tabID, title: "Done", body: nil, playSound: false)
        #expect(store.bellFeed.entries.first?.message == "Done")
    }

    @Test func messageIsTitleAndBodyWhenBodyGiven() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let tabID = store.sessions[0].focusedPaneAnyKind.activeTabID
        store.recordCLINotification(tabID: tabID, title: "Done", body: "All tests passed", playSound: false)
        #expect(store.bellFeed.entries.first?.message == "Done\nAll tests passed")
    }

    // MARK: - Seen-ness follows the same focus gate as bells/OSC 9

    @Test func notifyingTheFocusedTabRecordsAsSeenAndDoesNotBumpUnseenCounters() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let tabID = session.focusedPaneAnyKind.activeTabID

        store.recordCLINotification(tabID: tabID, title: "Done", body: nil, playSound: false)

        #expect(store.bellFeed.entries.first?.seen == true)
        #expect(session.unseenBellCount == 0)
    }

    @Test func notifyingANonFocusedSessionsTabRecordsAsUnseenAndBumpsCounters() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let tabID = session.focusedPaneAnyKind.activeTabID
        store.addSession(title: "Other")
        store.selectedSessionID = store.sessions.last?.id

        store.recordCLINotification(tabID: tabID, title: "Need input", body: nil, playSound: false)

        #expect(store.bellFeed.entries.first?.seen == false)
        #expect(session.unseenBellCount == 1)
    }

    // MARK: - focusedTabIDFallback (no --tab flag, no BATTY_TAB_ID env)

    @Test func focusedTabIDFallbackResolvesTheFocusedPanesActiveTab() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let expected = session.focusedPaneAnyKind.activeTabID
        #expect(store.focusedTabIDFallback() == expected)
    }

    @Test func focusedTabIDFallbackTracksAPaneSwitchToANewlyAddedTab() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let pane = store.sessions[0].focusedPaneAnyKind
        let newTab = pane.addTab()
        pane.activeTabID = newTab.id
        #expect(store.focusedTabIDFallback() == newTab.id)
    }

    /// #0332 B2: without this gate, `batty notify` with no `--tab` (and no
    /// `BATTY_TAB_ID` — never injected for a non-terminal pane per #0315's
    /// Gotchas) would resolve a non-terminal focused pane's structural
    /// placeholder tab as the notify target — a `BellFeedEntry` no
    /// `PaneView` ever renders, whose unseen count `WindowRuntime
    /// .markActiveTabSeen()` can never clear because it only walks tabs the
    /// session's tree actually surfaces.
    @Test func focusedTabIDFallbackIsNilWhenTheFocusedPaneIsNotTerminal() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let terminalPane = session.focusedPaneAnyKind
        // `contentFactory: { _ in nil }` (#0313's seam) keeps this split
        // from starting `.gitStatus`'s real conformer (a real
        // `FSEventStream`) as a side effect.
        let nonTerminalPane = session.tree.splitPane(id: terminalPane.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
        #expect(nonTerminalPane?.content == nil)
        #expect(session.focusedPaneAnyKind.kind == .gitStatus, "test setup: the split must move focus to the non-terminal pane")

        #expect(store.focusedTabIDFallback() == nil)
    }

    // MARK: - A muted Session's notify reports dropped and adds no feed
    // entry and no banner (#0558)

    @Test func mutedSessionNotifyReportsDroppedMutedAndAddsNoEntryOrBanner() {
        let notifier = SpyBellNotifier()
        let store = AppStateStore(notifier: notifier)
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        session.notificationsMuted = true
        let tabID = session.focusedPaneAnyKind.activeTabID

        let outcome = store.recordCLINotification(tabID: tabID, title: "Done", body: nil, playSound: true)

        #expect(outcome.reply?.result == .dropped)
        #expect(outcome.reply?.dropReason == .muted)
        #expect(outcome.reply?.bellID == nil)
        #expect(store.bellFeed.entries.isEmpty)
        #expect(notifier.postedEntries.isEmpty)
    }

    @Test func unmutedSessionPostsThroughTheNotifier() {
        let notifier = SpyBellNotifier()
        let store = AppStateStore(notifier: notifier)
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        #expect(session.notificationsMuted == false)
        let tabID = session.focusedPaneAnyKind.activeTabID

        store.recordCLINotification(tabID: tabID, title: "Done", body: nil, playSound: true)

        #expect(notifier.postedEntries.count == 1)
    }

    // MARK: - --sound is a per-call gate forwarded to the notifier, never
    // forced past the app-wide toggle (`BellNotifier.post` itself is what
    // consults the toggle; this only checks the flag is plumbed through)

    @Test func soundFlagTrueIsForwardedToTheNotifier() {
        let notifier = SpyBellNotifier()
        let store = AppStateStore(notifier: notifier)
        store.isBattyActiveProvider = { false }
        let tabID = store.sessions[0].focusedPaneAnyKind.activeTabID

        store.recordCLINotification(tabID: tabID, title: "Done", body: nil, playSound: true)

        #expect(notifier.postedPlaySoundFlags == [true])
    }

    @Test func soundFlagFalseIsForwardedToTheNotifier() {
        let notifier = SpyBellNotifier()
        let store = AppStateStore(notifier: notifier)
        store.isBattyActiveProvider = { false }
        let tabID = store.sessions[0].focusedPaneAnyKind.activeTabID

        store.recordCLINotification(tabID: tabID, title: "Done", body: nil, playSound: false)

        #expect(notifier.postedPlaySoundFlags == [false])
    }

    // MARK: - Background-session notify must not steal focus or switch the
    // active session (#0257's rule for every mutating verb, same discipline
    // as #0282/#0283)

    @Test func notifyingATabInABackgroundSessionDoesNotChangeSelectionOrForegroundFocus() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let selected = store.sessions[0]
        let background = store.addSession(title: "Background")!
        store.windows[0].selectedSessionID = selected.id
        let selectedFocusedPaneBefore = selected.tree.focusedPaneID
        let selectedSessionIDBefore = store.windows[0].selectedSessionID
        let backgroundTabID = background.focusedPaneAnyKind.activeTabID

        let outcome = store.recordCLINotification(tabID: backgroundTabID, title: "Done", body: nil, playSound: false)

        #expect(outcome.reply?.result == .recorded)
        #expect(store.windows[0].selectedSessionID == selectedSessionIDBefore)
        #expect(selected.tree.focusedPaneID == selectedFocusedPaneBefore)
        #expect(store.bellFeed.entries.first?.sessionID == background.id)
    }

    // MARK: - Cross-window resolution (same discipline as
    // `AppStateStoreClosePaneTests.closePaneResolvesAPaneInANonKeyWindow`)

    @Test func notifyResolvesATabInANonKeyWindow() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let w2 = store.openWindowRuntime(for: WindowID())
        let target = w2.sessions[0].focusedPaneAnyKind.activeTabID

        let outcome = store.recordCLINotification(tabID: target, title: "Done", body: nil, playSound: false)

        #expect(outcome.reply?.result == .recorded)
        #expect(store.bellFeed.entries.first?.windowID == w2.id.value)
    }

    // MARK: - Flood guard: relies on BellFeedStore's existing 200-entry cap
    // (per #0284's resolution — no coalescing added). A tight notify loop
    // still evicts oldest-first rather than growing unbounded.

    @Test func repeatedNotifyCallsRespectTheExistingFeedCap() {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let tabID = store.sessions[0].focusedPaneAnyKind.activeTabID
        for i in 0..<(BellFeedStore.cap + 5) {
            store.recordCLINotification(tabID: tabID, title: "Tick \(i)", body: nil, playSound: false)
        }
        #expect(store.bellFeed.entries.count == BellFeedStore.cap)
    }

    // MARK: - terminalTabIDFallback (#0744): notify / tab focus with a
    // status view focused

    /// Tree order B, A, status; history B then A. Returns (A, B, status).
    private func makeHistoryFixture(_ store: AppStateStore) throws -> (a: PaneRuntime, b: PaneRuntime, status: PaneRuntime) {
        let session = store.sessions[0]
        let b = session.focusedPaneAnyKind
        let a = try #require(session.tree.splitPane(id: b.id, direction: .horizontal, isSessionSelected: true))
        session.tree.focusedPaneID = b.id
        session.tree.focusedPaneID = a.id
        let statusResult = session.tree.splitPane(id: a.id, direction: .vertical, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
        let status = try #require(statusResult)
        #expect(session.tree.focusedPaneID == status.id, "test setup: the status view is focused")
        #expect(session.tree.allPanes.map(\.id) == [b.id, a.id, status.id], "test setup: B is first in tree order")
        return (a, b, status)
    }

    @Test func terminalTabIDFallbackIsTheFocusedTerminalPanesActiveTab() {
        let store = AppStateStore()
        let pane = store.sessions[0].focusedPaneAnyKind
        let second = pane.addTab()
        #expect(pane.activeTabID == second.id)
        #expect(pane.tabs[0].id != second.id)

        #expect(store.terminalTabIDFallback() == second.id)
    }

    @Test func terminalTabIDFallbackUsesTheMostRecentlyFocusedTerminalPaneWhenAStatusViewIsFocused() throws {
        let store = AppStateStore()
        let fixture = try makeHistoryFixture(store)

        #expect(store.terminalTabIDFallback() == fixture.a.activeTabID)
        #expect(store.terminalTabIDFallback() != fixture.status.activeTabID)
    }

    @Test func terminalTabIDFallbackSkipsHiddenTerminalPanes() throws {
        let store = AppStateStore()
        let fixture = try makeHistoryFixture(store)
        fixture.a.isHidden = true

        #expect(store.terminalTabIDFallback() == fixture.b.activeTabID)
    }

    @Test func mostRecentTerminalPaneFallsBackToFirstTerminalInTreeOrderWithoutHistory() {
        let status = PaneRuntime(kind: .gitStatus, contentFactory: { _ in nil })
        let first = PaneRuntime()
        let second = PaneRuntime()
        let root = SplitTreeNode.split(
            id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5),
            left: .leaf(status),
            right: .split(id: UUID(), direction: .vertical, ratio: SplitRatio(0.5), left: .leaf(first), right: .leaf(second))
        )
        let tree = SplitTree(root: root)
        #expect(tree.focusedPaneID == status.id)

        #expect(tree.mostRecentTerminalPane(includingHidden: false)?.id == first.id)
    }

    @Test func terminalTabIDFallbackIsNilWhenNoVisibleTerminalPaneExists() throws {
        let store = AppStateStore()
        let session = store.sessions[0]
        let terminal = session.focusedPaneAnyKind
        let statusResult = session.tree.splitPane(id: terminal.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
        let status = try #require(statusResult)
        terminal.isHidden = true

        let result = store.terminalTabIDFallback()
        #expect(result == nil)
        #expect(result != status.activeTabID)
    }

    @Test func notifyWithoutATabFilesOnTheRecentTerminalTabWhenAStatusViewIsFocused() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let fixture = try makeHistoryFixture(store)
        #expect(store.focusedTabIDFallback() == nil, "the strict fallback still refuses")

        let tabID = try #require(store.terminalTabIDFallback())
        #expect(store.recordCLINotification(tabID: tabID, title: "x", body: nil, playSound: false).reply?.result == .recorded)

        #expect(store.bellFeed.entries.first?.tabID == fixture.a.activeTabID)
    }

    // MARK: - The reply names the row (#0754)

    @Test func notifyReplyCarriesTheNewRowsID() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let session = store.sessions[0]
        let pane = session.focusedPaneAnyKind
        let tabID = pane.activeTabID

        let reply = try #require(store.recordCLINotification(tabID: tabID, title: "Done", body: nil, playSound: false).reply)

        #expect(reply.result == .recorded)
        #expect(reply.bellID != nil)
        #expect(reply.bellID == store.bellFeed.entries.first?.id)
        #expect(reply.dropReason == nil)
        #expect(reply.sessionID == session.id)
        #expect(reply.paneID == pane.id)
        #expect(reply.tabID == tabID)
    }

    @Test func repeatedUnreadNotifyReportsCollapsedWithTheExistingRowsID() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { false }
        let background = try #require(store.addSession(title: "Background"))
        store.windows[0].selectedSessionID = store.sessions[0].id
        let tabID = background.focusedPaneAnyKind.activeTabID

        let first = try #require(store.recordCLINotification(tabID: tabID, title: "Same", body: nil, playSound: false).reply)
        let second = try #require(store.recordCLINotification(tabID: tabID, title: "Same", body: nil, playSound: false).reply)

        #expect(first.result == .recorded)
        #expect(second.result == .collapsed)
        #expect(second.bellID != nil)
        #expect(second.bellID == first.bellID)
        #expect(store.bellFeed.entries.count == 1)
    }

    @Test func notifyOnTheFocusedTabWhileBattyIsActiveReportsDroppedFocused() throws {
        let store = AppStateStore()
        store.isBattyActiveProvider = { true }
        let tabID = store.sessions[0].focusedPaneAnyKind.activeTabID

        let reply = try #require(store.recordCLINotification(tabID: tabID, title: "Done", body: nil, playSound: false).reply)

        #expect(reply.result == .dropped)
        #expect(reply.dropReason == .focused)
        #expect(reply.bellID == nil)
        #expect(reply.tabID == tabID)
        #expect(store.bellFeed.entries.isEmpty)
    }
}

extension AppStateStore.NotifyOutcome {
    var reply: NotifyReply? {
        if case .posted(let reply) = self { reply } else { nil }
    }
}
