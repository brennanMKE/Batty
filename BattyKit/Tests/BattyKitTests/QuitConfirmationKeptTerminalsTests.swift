// QuitConfirmationKeptTerminalsTests.swift

@testable import BattyKit
import Foundation
import Testing

@MainActor
struct QuitConfirmationKeptTerminalsTests {
    private let testDefaults = TestDefaults()

    private func bridged(keeps: Bool) -> TabRuntime {
        TabRuntime(hostBridgeFactory: HostBridgeFactory { tabID, inputs in
            HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs, transport: FakeTransport(keepsRunningAfterQuit: keeps), fallback: { FakeTransport() })
        })
    }

    private func fallenBack() -> TabRuntime {
        let helper = FakeTransport(keepsRunningAfterQuit: true)
        let tab = TabRuntime(hostBridgeFactory: HostBridgeFactory { tabID, inputs in
            HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs, transport: helper, fallback: { FakeTransport() })
        })
        tab.hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        helper.emit(.unavailable("no helper"))
        return tab
    }

    /// 3 kept, 1 `.exec`, 1 fallen back, 1 on a non-holding transport, and a
    /// non-terminal Pane.
    private func mixedSession() -> SessionRuntime {
        let terminals = PaneRuntime(tabs: [
            bridged(keeps: true), bridged(keeps: true), bridged(keeps: true),
            TabRuntime(hostBridgeFactory: .disabled), fallenBack(), bridged(keeps: false),
        ])
        let metrics = PaneRuntime(kind: .systemMetrics)
        return SessionRuntime(tree: SplitTree(root: .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: .leaf(terminals), right: .leaf(metrics))))
    }

    private func keptOnlySession(extra: [TabRuntime] = []) -> SessionRuntime {
        SessionRuntime(tree: SplitTree(root: .leaf(PaneRuntime(tabs: [bridged(keeps: true), bridged(keeps: true)] + extra))))
    }

    private func makeStore(flag: Bool, optIn: Bool, confirmQuit: Bool = true, session: SessionRuntime) -> AppStateStore {
        makeStore(flag: flag, optIn: optIn, confirmQuit: confirmQuit, sessions: [session])
    }

    private func makeStore(flag: Bool, optIn: Bool, confirmQuit: Bool = true, sessions: [SessionRuntime]) -> AppStateStore {
        let defaults = testDefaults.defaults
        defaults.set(optIn, forKey: SettingsPreference.keepTerminalsRunningKey)
        defaults.set(confirmQuit, forKey: SettingsPreference.confirmQuitKey)
        defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let store = AppStateStore(sessions: sessions, preferences: defaults, featureFlags: FeatureFlags(sharedProjectImages: false, ptyHost: flag))
        store.isBattyActiveProvider = { false }
        return store
    }

    @Test func terminalCountSplitsKeptTabsFromClosingOnes() {
        let store = makeStore(flag: true, optIn: true, session: mixedSession())
        #expect(QuitConfirmation.terminalCount(store: store) == QuitTerminalCount(open: 6, closing: 3))
        #expect(QuitConfirmation.openTerminalTabCount(store: store) == 6)
    }

    // MARK: - Pure text

    @Test func optInOffKeepsTodaysTextByteForByte() {
        let count = QuitTerminalCount(open: 5, closing: 2)
        let notify = QuitConfirmation.alertText(count: count, keepsTerminals: false, pendingReminders: 2, remindersStillNotify: true)
        #expect(notify == "There 5 open terminal(s). 2 pending reminder(s) will still notify you, but their Sessions will close.")
        #expect(notify == QuitConfirmation.informativeText(openTabs: 5, pendingReminders: 2, remindersStillNotify: true))
        let cancel = QuitConfirmation.alertText(count: count, keepsTerminals: false, pendingReminders: 2, remindersStillNotify: false)
        #expect(cancel == "There 5 open terminal(s). 2 pending reminder(s) will be cancelled.")
        #expect(cancel == QuitConfirmation.informativeText(openTabs: 5, pendingReminders: 2, remindersStillNotify: false))
    }

    @Test func allKeptWithNoRemindersQuitsWithoutAnAlert() {
        #expect(QuitConfirmation.alertText(count: QuitTerminalCount(open: 4, closing: 0), keepsTerminals: true, pendingReminders: 0, remindersStillNotify: false) == nil)
    }

    @Test func allKeptWithRemindersThatStillNotifyQuitsWithoutAnAlert() {
        #expect(QuitConfirmation.alertText(count: QuitTerminalCount(open: 4, closing: 0), keepsTerminals: true, pendingReminders: 2, remindersStillNotify: true) == nil)
    }

    @Test func allKeptWithRemindersThatWouldBeCancelledStillWarns() {
        #expect(QuitConfirmation.alertText(count: QuitTerminalCount(open: 4, closing: 0), keepsTerminals: true, pendingReminders: 2, remindersStillNotify: false)
                == "2 pending reminder(s) will be cancelled. Your terminals keep running.")
    }

    @Test func someKeptNamesOnlyTheClosingTerminals() throws {
        let text = try #require(QuitConfirmation.alertText(count: QuitTerminalCount(open: 5, closing: 2), keepsTerminals: true, pendingReminders: 0, remindersStillNotify: false))
        #expect(text == "2 terminal(s) will close. The other terminals keep running.")
        #expect(!text.contains("5"))
    }

    @Test func someKeptWithRemindersThatStillNotifyDropsTheSessionsClause() throws {
        let text = try #require(QuitConfirmation.alertText(count: QuitTerminalCount(open: 5, closing: 2), keepsTerminals: true, pendingReminders: 3, remindersStillNotify: true))
        #expect(text == "2 terminal(s) will close. The other terminals keep running. 3 pending reminder(s) will still notify you.")
        #expect(!text.contains("Sessions will close"))
    }

    @Test func someKeptWithRemindersThatWouldBeCancelled() throws {
        let text = try #require(QuitConfirmation.alertText(count: QuitTerminalCount(open: 5, closing: 2), keepsTerminals: true, pendingReminders: 1, remindersStillNotify: false))
        #expect(text.hasSuffix("1 pending reminder(s) will be cancelled."))
    }

    @Test func noneKeptUnderTheOptInUsesTheOpenCount() {
        #expect(QuitConfirmation.alertText(count: QuitTerminalCount(open: 3, closing: 3), keepsTerminals: true, pendingReminders: 2, remindersStillNotify: true)
                == "There 3 open terminal(s). 2 pending reminder(s) will still notify you.")
    }

    @Test func noTerminalsMeansNoAlertWhateverTheReminders() {
        for keeps in [true, false] {
            #expect(QuitConfirmation.alertText(count: QuitTerminalCount(open: 0, closing: 0), keepsTerminals: keeps, pendingReminders: 2, remindersStillNotify: false) == nil)
        }
    }

    // MARK: - Store

    /// The opt-in turned off mid-run: held Tabs are not restored, so they close.
    @Test func optInOffCountsEveryTabIncludingHeldOnes() {
        let store = makeStore(flag: true, optIn: false, session: mixedSession())
        #expect(QuitConfirmation.alertText(store: store) == "There 6 open terminal(s).")
    }

    @Test func flagOffCountsEveryTabEvenWithTheOptInSet() {
        let store = makeStore(flag: false, optIn: true, session: mixedSession())
        #expect(QuitConfirmation.alertText(store: store) == "There 6 open terminal(s).")
    }

    @Test func optInOnUsesTheClosingCountFromTheStore() {
        let store = makeStore(flag: true, optIn: true, session: mixedSession())
        #expect(QuitConfirmation.alertText(store: store) == "3 terminal(s) will close. The other terminals keep running.")
    }

    @Test func optInOnWithEveryTabKeptReturnsNil() {
        let kept = makeStore(flag: true, optIn: true, session: keptOnlySession())
        #expect(QuitConfirmation.alertText(store: kept) == nil)
        let control = makeStore(flag: true, optIn: true, session: keptOnlySession(extra: [TabRuntime(hostBridgeFactory: .disabled)]))
        #expect(QuitConfirmation.alertText(store: control) != nil)
    }

    @Test func confirmQuitOffNeverAlerts() {
        let store = makeStore(flag: true, optIn: true, confirmQuit: false, session: mixedSession())
        store.setReminder(.after(minutes: 15), note: nil, forSessionID: store.sessions[0].id)
        #expect(QuitConfirmation.alertText(store: store) == nil)
        testDefaults.defaults.set(true, forKey: SettingsPreference.confirmQuitKey)
        #expect(QuitConfirmation.alertText(store: store) != nil)
    }

    @Test func aReminderOnARestoredSessionAddsNoClause() throws {
        let store = makeStore(flag: true, optIn: true, session: mixedSession())
        try #require(store.setReminder(.after(minutes: 15), note: "kept", forSessionID: store.sessions[0].id) != nil)
        #expect(QuitConfirmation.alertText(store: store) == "3 terminal(s) will close. The other terminals keep running.")
    }

    @Test func everyTabKeptWithARestoredReminderQuitsWithoutAnAlert() throws {
        let store = makeStore(flag: true, optIn: true, session: keptOnlySession())
        try #require(store.setReminder(.after(minutes: 15), note: "kept", forSessionID: store.sessions[0].id) != nil)
        #expect(QuitConfirmation.alertText(store: store) == nil)
    }

    @Test func aReminderOnASessionTheLayoutCannotKeepStillWarns() throws {
        let lmStudioOnly = SessionRuntime(tree: SplitTree(root: .leaf(PaneRuntime(kind: .lmStudioDashboard, contentFactory: { _ in nil }))))
        let store = makeStore(flag: true, optIn: true, sessions: [keptOnlySession(), lmStudioOnly])
        try #require(store.setReminder(.after(minutes: 15), note: "lost", forSessionID: lmStudioOnly.id) != nil)
        #expect(store.pendingRemindersNotRestored == 1)
        #expect(QuitConfirmation.alertText(store: store) == "1 pending reminder(s) will be cancelled. Your terminals keep running.")
    }

    @Test func aReminderOnAViewOnlySessionIsKept() throws {
        let metricsOnly = SessionRuntime(tree: SplitTree(root: .leaf(PaneRuntime(kind: .systemMetrics, isSessionSelected: false, contentFactory: { _ in nil }))))
        let store = makeStore(flag: true, optIn: true, sessions: [keptOnlySession(), metricsOnly])
        try #require(store.setReminder(.after(minutes: 15), note: "kept", forSessionID: metricsOnly.id) != nil)
        #expect(store.pendingRemindersNotRestored == 0)
        #expect(QuitConfirmation.alertText(store: store) == nil)
    }

    @Test func optInOffStillCountsEveryPendingReminder() throws {
        let store = makeStore(flag: true, optIn: false, session: mixedSession())
        try #require(store.setReminder(.after(minutes: 15), note: "kept", forSessionID: store.sessions[0].id) != nil)
        #expect(QuitConfirmation.alertText(store: store) == "There 6 open terminal(s). 1 pending reminder(s) will be cancelled.")
    }

    @Test func remoteSentenceAppendedWhenAlertShows() throws {
        let text = try #require(QuitConfirmation.alertText(count: QuitTerminalCount(open: 2, closing: 2, remoteRunning: 2), keepsTerminals: false, pendingReminders: 0, remindersStillNotify: false))
        #expect(text.hasSuffix(" 2 remote terminals keep running on their servers."))
    }

    @Test func remoteTabsAloneNeverShowAlert() {
        #expect(QuitConfirmation.alertText(count: QuitTerminalCount(open: 0, closing: 0, remoteRunning: 3), keepsTerminals: false, pendingReminders: 0, remindersStillNotify: false) == nil)
        #expect(QuitConfirmation.alertText(count: QuitTerminalCount(open: 2, closing: 0, remoteRunning: 3), keepsTerminals: true, pendingReminders: 0, remindersStillNotify: false) == nil)
    }

    @Test func oneRemoteTerminalSingular() throws {
        let text = try #require(QuitConfirmation.alertText(count: QuitTerminalCount(open: 1, closing: 1, remoteRunning: 1), keepsTerminals: true, pendingReminders: 0, remindersStillNotify: false))
        #expect(text.hasSuffix(" 1 remote terminal keeps running on its server."))
    }
}
