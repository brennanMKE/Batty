// BannerWithdrawalTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Notification Center keeps only the banners of rows that still wait (#1160).
@MainActor
final class BannerWithdrawalTests {
    private let testDefaults = TestDefaults()
    private let notifier = SpyBellNotifier()
    private let store: AppStateStore
    private let other: SessionRuntime

    private var window: WindowRuntime { store.windows[0] }
    private var front: TabRuntime { window.sessions[0].focusedPaneAnyKind.activeTab! }
    private var tab: TabRuntime { other.focusedPaneAnyKind.activeTab! }

    init() {
        store = AppStateStore(notifier: notifier, preferences: testDefaults.defaults)
        store.isBattyActiveProvider = { false }
        store.keyWindowProvider = { nil }
        other = store.windows[0].addSession(title: "claude")
        store.windows[0].selectedSessionID = store.windows[0].sessions[0].id
    }

    @MainActor deinit { testDefaults.tearDown() }

    /// The new row's id, for a bell that got a banner.
    private func ring(_ tab: TabRuntime, _ body: String = "Claude needs your permission") throws -> UUID {
        store.requestDesktopNotification(in: tab, title: "", body: body)
        let id = try #require(store.bellFeed.entries.first).id
        #expect(notifier.postedEntries.last?.id == id, "precondition: a banner was posted")
        return id
    }

    @Test func visitingWithdraws() throws {
        let first = try ring(tab, "one"), second = try ring(tab, "two")
        let elsewhere = try ring(front)
        window.selectSessionFromSidebar(id: other.id)
        #expect(notifier.withdrawn.count == 1, "one call for the Tab's banners")
        #expect(Set(notifier.withdrawn.joined()) == [first, second])
        #expect(!notifier.withdrawn.joined().contains(elsewhere))
    }

    @Test func markingOneRowReadWithdrawsIt() throws {
        let id = try ring(tab, "one")
        _ = try ring(tab, "two")
        store.markBellSeen(id: id)
        #expect(notifier.withdrawn == [[id]])
    }

    @Test func markAllReadWithdraws() throws {
        let unread = try ring(tab), read = try ring(front)
        store.markAllBellsSeen()
        #expect(Set(notifier.withdrawn.joined()) == [unread, read])
        store.markAllBellsSeen()
        #expect(notifier.withdrawn.joined().count == 2, "nothing is withdrawn twice")
    }

    @Test func clearReadWithdraws() throws {
        _ = try ring(tab)
        let read = try ring(front)
        store.clearReadBells()
        #expect(notifier.withdrawn == [[read]])
    }

    @Test func closingTheTabWithdraws() throws {
        let closing = other.focusedPaneAnyKind.addTab()
        let id = try ring(closing)
        store.closeTab(id: closing.id)
        #expect(notifier.withdrawn == [[id]])
    }

    /// Closing the last Window quits. With Keep terminals running its
    /// terminals run on, so what waits in one still shows, as after Cmd-Q.
    @Test(arguments: [true, false])
    func closingTheLastWindowKeepsTheBannersOfTerminalsThatRunOn(keepsTerminals: Bool) throws {
        let file = HostLayoutFile(url: TestTemporaryDirectory.runRoot
            .appendingPathComponent("banner-quit-\(UUID().uuidString)")
            .appendingPathComponent(HostLayoutFile.fileName))
        store.hostQuit = HostQuitSequence(
            persistence: HostSessionPersistence(file: file, gate: { keepsTerminals }), gate: { keepsTerminals }, setTerminating: { _ in })
        let id = try ring(tab)
        // `RootWindowView`'s `windowWillClose` for the last Window.
        store.hostQuit.lastWindowWillClose(store: store)
        window.tearDownForWindowClose()
        #expect(store.bellFeed.entries.isEmpty)
        #expect(notifier.withdrawn == (keepsTerminals ? [] : [[id]]))
    }

    /// The front Tab's bell is read from the start; only its banner waits.
    @Test func comingBackWithdrawsTheFrontTabsBanner() throws {
        let id = try ring(front)
        let waiting = try ring(tab)
        window.markFrontTabBellsSeen()
        #expect(notifier.withdrawn == [[id]])
        #expect(!notifier.withdrawn.joined().contains(waiting))
    }

    @Test func evictionKeepsTheBanner() throws {
        let id = try ring(tab, "first")
        for n in 0..<BellFeedStore.cap { _ = try ring(tab, "text \(n)") }
        #expect(!store.bellFeed.entries.contains { $0.id == id }, "precondition: pushed out")
        #expect(notifier.withdrawn.isEmpty)
    }

    @Test func aVisitWithNoBannerCallsNothing() {
        // A row without a banner, and a Tab without rows.
        _ = store.seedBellRow(tabID: tab.id)
        window.selectSessionFromSidebar(id: other.id)
        window.selectSessionFromSidebar(id: window.sessions[0].id)
        #expect(store.bellFeed.entries.isEmpty)
        #expect(notifier.withdrawn.isEmpty)
    }

    @Test func aCollapsedRepeatHasNoBannerToWithdraw() throws {
        let id = try ring(tab)
        store.requestDesktopNotification(in: tab, title: "", body: "Claude needs your permission")
        #expect(notifier.postedEntries.count == 1)
        window.selectSessionFromSidebar(id: other.id)
        #expect(notifier.withdrawn == [[id]])
    }
}
