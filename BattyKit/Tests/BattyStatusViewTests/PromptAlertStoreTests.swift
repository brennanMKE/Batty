// PromptAlertStoreTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// The Bell Feed entries for the permission prompts of paired servers.
@MainActor
struct PromptAlertStoreTests {
    private typealias F = PromptAlertFixture

    @Test func aPromptOfAnOpenTerminalIsOnItsPane() throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1")
        try f.send([F.prompt(terminal: "t1")])
        let entry = try #require(f.entry())
        #expect((entry.windowID, entry.sessionID, entry.paneID, entry.tabID) == (f.store.windows[0].id.value, f.session.id, f.base.firstPane.id, tab.id))
        #expect(entry.message == "macOS on gordon may be asking for access to the camera. Asked by a program named “ffmpeg”.")
        #expect(entry.source == .remote && entry.prompt == PromptRef(pin: "aa11", id: "p-1", serverName: "gordon"))
        #expect(entry.timestamp == F.time.addingTimeInterval(-10))
        #expect(f.counts(tab) == [1, 1, 1])
    }

    /// Its age is by the server's clock, and it is never in the future.
    @Test func theTimeGoesByTheServersClock() throws {
        let f = try F()
        defer { f.tearDown() }
        let off: TimeInterval = 50_000
        try f.send([F.prompt(age: -off), F.prompt("p-2", age: -off - 60)], asOf: F.time.addingTimeInterval(off + 30))
        #expect(f.entry()?.timestamp == F.time.addingTimeInterval(-30))
        #expect(f.entry("p-2")?.timestamp == F.time)
    }

    @Test func theTabInControlIsPreferred() throws {
        let f = try F()
        defer { f.tearDown() }
        let watching = try f.openTab("t1", controls: false), controlling = try f.openTab("t1")
        try f.send([F.prompt(terminal: "t1")])
        #expect(f.entry()?.tabID == controlling.id)
        // It stays there when another one takes control.
        controlling.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer)))
        watching.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller)))
        f.store.updatePromptAlerts()
        #expect(f.entry()?.tabID == controlling.id && f.counts(watching)[0] == 0)
    }

    @Test func aPromptWithoutATabBelongsToTheServer() throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt(), F.prompt("p-2", terminal: "elsewhere")])
        #expect(f.feed.entries.count == 2 && f.feed.unseenCount == 2)
        #expect(f.feed.entries.allSatisfy { [$0.windowID, $0.sessionID, $0.paneID, $0.tabID, $0.surfaceID].allSatisfy { $0 == BellFeedEntry.systemID } })
        #expect(f.entry("p-2")?.message?.contains("isn't open here") == true)
        #expect(f.session.unseenBellCount == 0)
    }

    /// A terminal named with any other origin proves nothing.
    @Test func onlyAProvenTerminalGetsAPane() throws {
        let f = try F()
        defer { f.tearDown() }
        try f.openTab("t1", pin: "bb22")
        try f.send([F.prompt(terminal: "t0", origin: .otherApp), F.prompt("p-2", terminal: "t1")])
        #expect(f.entry()?.tabID == BellFeedEntry.systemID)
        #expect(f.entry("p-2")?.tabID == BellFeedEntry.systemID, "the same id on another server")
    }

    @Test func aTerminalLearnedLaterMovesTheEntry() throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1")
        try f.send([F.bare()])
        #expect(f.entry()?.tabID == BellFeedEntry.systemID && f.counts(tab) == [0, 0, 0], "precondition")
        try f.send([F.prompt(terminal: "t1")])
        #expect(f.entry()?.tabID == tab.id && f.entry()?.message?.contains("camera") == true)
        #expect(f.counts(tab) == [1, 1, 1] && f.feed.entries.count == 1)
        f.store.markBellSeen(id: try #require(f.entry()?.id))
        #expect(f.counts(tab) == [0, 0, 0])
    }

    @Test func openingTheTabMovesTheEntry() throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt(terminal: "t1")])
        #expect(f.entry()?.tabID == BellFeedEntry.systemID, "precondition")
        let tab = try f.openTab("t1")
        #expect(f.entry()?.tabID == tab.id && f.counts(tab) == [1, 1, 1])
        #expect(f.entry()?.message?.contains("isn't open here") == false)
    }

    @Test func itIsUnreadAlsoWithItsTabInFront() throws {
        let f = try F()
        defer { f.tearDown() }
        f.store.isBattyActiveProvider = { true }
        let tab = try f.openTab("t1")
        #expect(f.store.windows[0].locate(tabID: tab.id)?.isFocused == true, "precondition")
        try f.send([F.prompt(terminal: "t1")])
        #expect(f.entry()?.seen == false && f.counts(tab) == [1, 1, 1])
    }

    @Test func aClearedPromptLeavesFeedCountsAndNotification() throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1")
        try f.send([F.prompt(terminal: "t1")])
        let id = try #require(f.entry()?.id)
        #expect(f.notifier.count == 1, "precondition")
        try f.send([], complete: false)
        try f.send([], watcher: .failed)
        #expect(f.entry() != nil && f.notifier.withdrawn.isEmpty)
        try f.send([])
        #expect(f.feed.entries.isEmpty && f.counts(tab) == [0, 0, 0] && f.notifier.withdrawn == [id])
    }

    // MARK: - Visits

    /// Each way to visit a Tab, by the call that the UI or the CLI makes.
    nonisolated enum Visit: CaseIterable, Sendable {
        case notification, feedRow, latestUnread, terminalClick, chip, sidebarSession, sidebarPane, sessionNumber, adjacentPane, tabNumber, nextTab, previousTab
        case openQuickly, remoteTerminalsList, reminder, cliSession, cliPane, cliTab
    }

    /// Goes to `tab`, which is the second of two in the left one of two Panes.
    private func visit(_ tab: TabRuntime, by way: Visit, _ f: F, _ place: PromptTwoPanes) throws {
        let window = f.store.windows[0], session = place.session
        // Where the user comes from.
        let first = place.left.tabs[0].id, entry = f.entry()
        switch way {
        case .notification, .feedRow, .latestUnread, .openQuickly, .remoteTerminalsList, .cliTab:
            place.left.activeTabID = first
            session.tree.focusedPaneID = place.right.id
        case .sidebarPane, .cliPane:
            session.tree.focusedPaneID = place.right.id
        case .sidebarSession, .sessionNumber, .reminder, .cliSession:
            session.tree.focusedPaneID = place.left.id
        case .terminalClick, .adjacentPane:
            session.tree.focusedPaneID = place.right.id
            window.selectedSessionID = session.id
        case .chip, .tabNumber, .nextTab, .previousTab:
            place.left.activeTabID = first
            session.tree.focusedPaneID = place.left.id
            window.selectedSessionID = session.id
        }
        #expect(entry?.seen == false && window.locate(tabID: tab.id)?.isFocused == false, "precondition")
        switch way {
        case .notification: f.store.handleNotificationTap(try #require(f.notifier.clicks.last))
        case .feedRow:
            f.store.markBellSeen(id: try #require(entry?.id))
            f.store.jumpToBellEntry(try #require(entry))
        case .latestUnread: #expect(f.store.jumpToLatestUnreadBell()?.tabID == tab.id)
        case .terminalClick: f.store.focusPane(containingTabID: tab.id)
        case .chip:
            place.left.activeTabID = tab.id
            f.store.focusPane(id: place.left.id)
        case .sidebarSession: window.selectSessionFromSidebar(id: session.id)
        case .sidebarPane: window.activatePaneFromSidebar(sessionID: session.id, paneID: place.left.id)
        case .sessionNumber: window.selectSession(at: 1)
        case .adjacentPane:
            session.paneFrames.frames = [place.left.id: CGRect(x: 0, y: 0, width: 100, height: 100), place.right.id: CGRect(x: 100, y: 0, width: 100, height: 100)]
            window.focusPane(adjacent: .left)
        case .tabNumber: window.selectTabInFocusedPane(at: 1)
        case .nextTab: window.selectNextTabInFocusedPane()
        case .previousTab: window.selectPreviousTabInFocusedPane()
        case .openQuickly: f.store.jumpToTab(sessionID: session.id, tabID: tab.id)
        case .remoteTerminalsList: f.store.revealTab(id: tab.id, from: nil)
        case .reminder: window.jumpToReminderSession(session.id)
        case .cliSession: f.store.focusSessionForXPC(id: session.id)
        case .cliPane: f.store.focusPaneForXPC(id: place.left.id)
        case .cliTab: f.store.focusTabForXPC(id: tab.id)
        }
        #expect(window.locate(tabID: tab.id)?.isFocused == true)
    }

    @Test(arguments: Visit.allCases)
    func everyWayToVisitKeepsThePromptRead(way: Visit) throws {
        let f = try F()
        defer { f.tearDown() }
        let place = try f.addTwoPanes()
        let tab = try f.openTab("t1", in: place.left), other = try #require(f.firstTab)
        #expect(place.left.tabs.count == 2, "precondition")
        f.store.recordCLINotification(tabID: tab.id, title: "bell", body: nil, playSound: false)
        try f.send([F.prompt(terminal: "t1"), F.prompt("p-2", terminal: "t0", age: 20)])
        #expect(f.feed.entries.count == 3 && f.counts(tab) == [2, 2, 2] && f.counts(other) == [1, 1, 1], "precondition")
        try visit(tab, by: way, f, place)
        #expect(Set(f.feed.entries.map(\.prompt?.id)) == ["p-1", "p-2"] && f.feed.entries.count == 2)
        #expect(f.entry()?.seen == true && f.entry()?.tabID == tab.id && f.counts(tab) == [0, 0, 0])
        #expect(f.entry("p-2")?.seen == false && f.counts(other) == [1, 1, 1] && f.feed.unseenCount == 1)
    }

    @Test func aVisitMarksAPromptReadAndKeepsIt() throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1")
        try f.send([F.prompt(terminal: "t1"), F.prompt("p-2", terminal: "t1")])
        let summary = try #require(f.notifier.summaries.first?.id)
        #expect(f.counts(tab) == [2, 2, 2], "precondition")
        for _ in 0..<2 {
            f.store.focusPane(containingTabID: tab.id)
            #expect(f.feed.entries.count == 2 && f.feed.entries.allSatisfy { $0.seen && $0.tabID == tab.id })
            #expect(f.counts(tab) == [0, 0, 0] && f.feed.unseenCount == 0)
            #expect(f.notifier.withdrawn.contains(summary) && f.notifier.count == 1)
        }
    }

    @Test func aVisitedPromptLeavesWhenItIsGone() throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1")
        try f.send([F.prompt(terminal: "t1")])
        f.store.focusPane(containingTabID: tab.id)
        try f.send([], watcher: .failed)
        #expect(f.entry()?.seen == true, "nobody says that it is gone")
        try f.send([])
        #expect(f.feed.entries.isEmpty && f.counts(tab) == [0, 0, 0] && f.notifier.count == 1)
    }

    @Test func aVisitedPromptDoesNotRingAgain() throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1")
        try f.send([F.prompt(terminal: "t1")])
        f.store.focusPane(containingTabID: tab.id)
        try f.send([F.prompt("p-1", .contacts, terminal: "t1")])
        #expect(f.entry()?.message?.contains("contacts") == true, "the text still changes")
        let error = RemoteTerminalError(.dataSubscriptionNotLive, operation: .data, serverName: "gordon")
        f.subscription()?.send(.interrupted(error, attempt: 1, retrying: true))
        f.subscription()?.send(.opened(DataOpened(service: "prompts", version: 1)))
        try f.send([F.prompt("p-1", .contacts, terminal: "t1")])
        f.store.updatePromptAlerts()
        #expect(f.feed.entries.count == 1 && f.entry()?.seen == true && f.counts(tab) == [0, 0, 0])
        #expect(f.notifier.count == 1 && f.store.promptBatches.isEmpty)
    }

    @Test func aVisitWhileTheDetailsAreAwaitedSendsNoNotification() async throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1")
        try f.send([F.bare(terminal: "t1")])
        f.store.focusPane(containingTabID: tab.id)
        await f.wait(.seconds(4))
        try f.send([F.prompt(terminal: "t1")])
        #expect(f.notifier.count == 0 && f.store.promptBatches.isEmpty && f.entry()?.seen == true)
    }

    @Test func clearReadRemovesAVisitedPromptForGood() throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1")
        let prompts = [F.prompt(), F.prompt("p-2", terminal: "t1")]
        try f.send(prompts)
        f.store.markBellSeen(id: try #require(f.entry()?.id))
        f.store.focusPane(containingTabID: tab.id)
        #expect(f.feed.entries.count == 2 && f.feed.readCount == 2, "precondition")
        f.store.clearReadBells()
        #expect(f.feed.entries.isEmpty)
        try f.send(prompts)
        try f.send([prompts[0], F.prompt("p-2", .contacts, terminal: "t1")])
        f.store.updatePromptAlerts()
        #expect(f.feed.entries.isEmpty && f.counts(tab) == [0, 0, 0] && f.notifier.count == 1)
    }

    // MARK: - Closing

    /// The entry belongs to the server, and nothing is left of its Tab.
    private func expectOnServer(_ entry: BellFeedEntry?, seen: Bool, _ f: F, server: String = "gordon") {
        guard let entry else {
            Issue.record("the entry is gone")
            return
        }
        #expect([entry.windowID, entry.sessionID, entry.paneID, entry.tabID, entry.surfaceID].allSatisfy { $0 == BellFeedEntry.systemID })
        #expect(f.store.bellFeedPathLabel(for: entry) == server && entry.message?.contains("isn't open here") == true)
        #expect(entry.seen == seen)
    }

    @Test(arguments: [true, false])
    func closingTheTabMovesItsPromptToTheServer(seen: Bool) throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1")
        try f.send([F.prompt(terminal: "t1")])
        let id = try #require(f.entry()?.id)
        if seen { f.store.focusPane(containingTabID: tab.id) }
        f.store.closeTab(id: tab.id)
        for _ in 0..<2 {
            expectOnServer(f.entry(), seen: seen, f)
            #expect(f.session.unseenBellCount == 0 && f.base.firstPane.unseenBellCount == 0 && f.feed.unseenCount == (seen ? 0 : 1))
            #expect(f.notifier.withdrawn.contains(id) == seen && f.notifier.count == 1)
            f.store.updatePromptAlerts()
        }
    }

    @Test(arguments: [true, false])
    func closingTheTabMovesItsPromptToAnotherTabOfTheTerminal(seen: Bool) throws {
        let f = try F()
        defer { f.tearDown() }
        let other = try f.openTab("t1", controls: false), closing = try f.openTab("t1")
        try f.send([F.prompt(terminal: "t1")])
        #expect(f.entry()?.tabID == closing.id, "precondition")
        if seen { f.store.focusPane(containingTabID: closing.id) }
        f.store.closeTab(id: closing.id)
        #expect(f.entry()?.tabID == other.id && f.entry()?.seen == seen && f.entry()?.message?.contains("isn't open here") == false)
        #expect(f.counts(other) == (seen ? [0, 0, 0] : [1, 1, 1]) && f.notifier.count == 1)
    }

    @Test func closingOtherTabsAndAPaneMovesTheirPrompts() throws {
        let f = try F()
        defer { f.tearDown() }
        let place = try f.addTwoPanes()
        try f.openTab("t1", in: place.left)
        try f.openTab("t2", in: place.left)
        let kept = try f.openTab("t3", in: place.left)
        try f.send([F.prompt(terminal: "t1"), F.prompt("p-2", terminal: "t2"), F.prompt("p-3", terminal: "t3")])
        #expect(f.counts(kept) == [1, 3, 3], "precondition")
        f.store.windows[0].closeOtherTabs(in: place.left, keeping: kept.id)
        expectOnServer(f.entry(), seen: false, f)
        expectOnServer(f.entry("p-2"), seen: false, f)
        #expect(f.entry("p-3")?.tabID == kept.id && f.counts(kept) == [1, 1, 1])
        #expect(f.store.closePane(id: place.left.id, force: true) == .closed)
        expectOnServer(f.entry("p-3"), seen: false, f)
        #expect(place.session.unseenBellCount == 0 && f.feed.unseenCount == 3 && f.notifier.count == 1)
    }

    /// Both Tabs of the terminal close, so neither takes the entry.
    @Test func closingTheSessionMovesItsPromptsToTheServer() throws {
        let f = try F()
        defer { f.tearDown() }
        let closing = f.addSession(), pane = closing.tree.allPanes[0]
        try f.openTab("t1", in: pane, controls: false)
        try f.openTab("t1", in: pane)
        try f.send([F.prompt(terminal: "t1"), F.prompt("p-2", terminal: "t1")])
        #expect(closing.unseenBellCount == 2, "precondition")
        f.store.markBellSeen(id: try #require(f.entry("p-2")?.id))
        f.store.removeSession(id: closing.id)
        expectOnServer(f.entry(), seen: false, f)
        expectOnServer(f.entry("p-2"), seen: true, f)
        #expect(f.feed.unseenCount == 1 && f.session.unseenBellCount == 0 && f.notifier.count == 1)
    }

    /// Its Tabs stay in the model until the Window is removed.
    @Test func closingAWindowMovesItsPromptsToTheServer() throws {
        let f = try F()
        defer { f.tearDown() }
        let window = f.store.openWindowRuntime(for: WindowID())
        let session = window.addSession(tab: TabRuntime(hostBridgeFactory: .disabled), selects: true)
        try f.openTab("t1", in: session.tree.allPanes[0])
        try f.send([F.prompt(terminal: "t1")])
        #expect(f.entry()?.windowID == window.id.value && session.unseenBellCount == 1, "precondition")
        window.tearDownForWindowClose()
        expectOnServer(f.entry(), seen: false, f)
        #expect(session.unseenBellCount == 0)
        f.store.removeWindow(id: window.id)
        f.store.updatePromptAlerts()
        expectOnServer(f.entry(), seen: false, f)
        #expect(f.feed.unseenCount == 1 && f.notifier.count == 1)
    }

    @Test func closingTheLastTabOfAServerNotFollowedRemovesItsPrompts() throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1", pin: "bb22")
        let prompts = [F.prompt(terminal: "t1"), F.prompt("p-2", terminal: "t1")]
        try f.send(prompts, pin: "bb22")
        f.store.markBellSeen(id: try #require(f.entry(pin: "bb22")?.id))
        f.store.closeTab(id: tab.id)
        expectOnServer(f.entry(pin: "bb22"), seen: true, f, server: "joe")
        expectOnServer(f.entry("p-2", pin: "bb22"), seen: false, f, server: "joe")
        f.store.updatePromptAlerts()
        #expect(f.feed.entries.isEmpty && f.session.unseenBellCount == 0)
        // Followed again, what the user hadn't read comes back, without a notification.
        let again = try f.openTab("t1", pin: "bb22")
        try f.send(prompts, pin: "bb22")
        #expect(f.feed.entries.map(\.prompt?.id) == ["p-2"] && f.counts(again) == [1, 1, 1])
        #expect(f.notifier.count == 1 && f.store.promptBatches.isEmpty)
    }

    /// No entry may point to a closed Tab.
    @Test func closingATabRemovesAPromptThatNobodyKnows() throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1"), window = f.store.windows[0]
        let place = try #require(window.locate(tabID: tab.id))
        for ref in [PromptRef(pin: "aa11", id: "p-9"), PromptRef(pin: "cc33", id: "p-1"), PromptRef(pin: nil, id: "p-1")] {
            f.feed.record(BellFeedEntry(id: ref.entryID, timestamp: F.time, windowID: window.id.value, sessionID: place.session.id, paneID: place.pane.id,
                                        tabID: tab.id, surfaceID: tab.id, message: "prompt", source: .remote, prompt: ref))
            window.propagateUnseenForced(at: place)
        }
        f.store.closeTab(id: tab.id)
        #expect(f.feed.entries.isEmpty && f.session.unseenBellCount == 0 && f.base.firstPane.unseenBellCount == 0)
    }

    @Test func aReconnectDoesNotRingAgain() throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt()])
        let error = RemoteTerminalError(.dataSubscriptionNotLive, operation: .data, serverName: "gordon")
        f.subscription()?.send(.interrupted(error, attempt: 1, retrying: true))
        f.subscription()?.send(.opened(DataOpened(service: "prompts", version: 1)))
        try f.send([], watcher: .failed)
        try f.send([F.prompt()])
        #expect(f.feed.entries.count == 1 && f.notifier.count == 1 && f.notifier.withdrawn.isEmpty)
    }

    @Test func theFirstSnapshotAfterARelaunchMakesTheEntryAgain() throws {
        let before = try F()
        try before.send([F.prompt()])
        before.tearDown()
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt()])
        #expect(f.entry() != nil && f.entry()?.id.uuidString == before.notifier.withoutTab.first?.identifier)
        #expect(f.notifier.withoutTab.first?.identifier == before.notifier.withoutTab.first?.identifier, "it replaces the old one")
    }

    private func addBell(_ f: F) -> BellFeedEntry {
        let id = BellFeedEntry.systemID
        return f.feed.record(BellFeedEntry(timestamp: F.time, windowID: id, sessionID: id, paneID: id, tabID: id, surfaceID: id, message: "bell"))
    }

    @Test func switchingOffRemovesOnlyPromptEntries() throws {
        let f = try F()
        defer { f.tearDown() }
        let bell = addBell(f)
        try f.send([F.prompt(terminal: "t0"), F.bare("p-2")])
        f.base.defaults.set(false, forKey: SettingsPreference.promptAlertsKey)
        f.store.updatePromptAlerts()
        #expect(f.feed.entries == [bell] && f.session.unseenBellCount == 0)
        #expect(f.subscription()?.cancelCount == 1 && f.store.promptBatches.isEmpty)
    }

    /// Settings stores the value first and then says so.
    @Test func theSwitchInSettingsActsAtOnce() throws {
        let f = try F(setting: false)
        defer { f.tearDown() }
        let settings = try #require(PromptAlertSettings(flags: F.flags, store: { f.store }))
        #expect(f.data.subscribes(service: "prompts").isEmpty, "precondition")
        f.base.defaults.set(true, forKey: SettingsPreference.promptAlertsKey)
        settings.changed()
        try f.send([F.prompt()], watcher: .off)
        #expect(f.entry() != nil && settings.watchers() == ["aa11": .off])
        f.base.defaults.set(false, forKey: SettingsPreference.promptAlertsKey)
        settings.changed()
        #expect(f.entry() == nil && settings.watchers().isEmpty && f.subscription()?.cancelCount == 1)
    }

    /// The store's own question, which the registry asks for it.
    @Test func onlyWithTheSwitchOnAServerIsAskedForPrompts() throws {
        for (flag, setting) in [(true, true), (true, false), (false, true)] {
            var flags = F.flags
            flags.promptAlerts = flag
            let f = try F(flags: flags, setting: setting)
            defer { f.tearDown() }
            let info = ServerInfo(name: "gordon", serverVersion: "0.4.5", keyHash: "aa11", capabilities: ["terminals/1"])
            #expect(f.store.remoteTerminalRegistry.wantsInfo?("aa11") == false)
            f.store.remoteServerDirectory.noteInfo(pin: "aa11", info)
            #expect(f.store.remoteTerminalRegistry.wantsInfo?("aa11") == (flag && setting))
        }
    }

    @Test func unpairingRemovesItsEntriesOnly() throws {
        let f = try F()
        defer { f.tearDown() }
        let bell = addBell(f)
        try f.openTab("t1", pin: "bb22")
        try f.send([F.prompt()])
        try f.send([F.prompt()], pin: "bb22")
        #expect(f.feed.entries.count == 3, "precondition")
        f.store.remoteServerDirectory.replace(with: [RemoteCreateFixture.joe])
        #expect(f.entry() == nil && f.entry(pin: "bb22") != nil && f.feed.entries.contains(bell))
        f.store.remoteServerDirectory.replace(with: [])
        #expect(f.feed.entries == [bell])
    }

    @Test func aServerNoLongerFollowedLosesItsEntries() throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt(), F.prompt("p-2")])
        f.store.markBellSeen(id: try #require(f.entry("p-2")?.id))
        f.store.closeTab(id: try #require(f.firstTab?.id))
        f.store.updatePromptAlerts()
        #expect(f.feed.entries.isEmpty && f.subscription()?.cancelCount == 1)
        // Followed again, what the user hadn't read comes back, without a notification.
        try f.openTab("t0")
        try f.send([F.prompt(), F.prompt("p-2")])
        #expect(f.feed.entries.map(\.prompt?.id) == ["p-1"] && f.feed.unseenCount == 1)
        #expect(f.notifier.count == 1 && f.store.promptBatches.isEmpty)
    }

    /// Unread and counted like any entry, but without a notification.
    @Test func aMutedSessionListsItsPromptsSilently() throws {
        let f = try F()
        defer { f.tearDown() }
        let muted = f.addSession()
        muted.notificationsMuted = true
        let tab = try f.openTab("t1", in: muted.tree.allPanes[0])
        try f.send([F.prompt(terminal: "t1")])
        try f.send([F.prompt("p-1", .contacts, terminal: "t1")])
        #expect(f.feed.entries.count == 1 && f.entry()?.tabID == tab.id && f.entry()?.seen == false)
        #expect(f.counts(tab) == [1, 1, 1] && f.feed.unseenCount == 1)
        #expect(f.notifier.count == 0 && f.store.promptBatches.isEmpty)
        try f.send([])
        #expect(f.feed.entries.isEmpty && f.counts(tab) == [0, 0, 0] && f.feed.unseenCount == 0)
    }

    @Test func anEntryThatMovesToAMutedSessionStaysListed() throws {
        let f = try F()
        defer { f.tearDown() }
        let muted = f.addSession()
        muted.notificationsMuted = true
        let tab = try f.openTab("t1", in: muted.tree.allPanes[0])
        try f.send([F.bare()])
        #expect(f.entry()?.tabID == BellFeedEntry.systemID && f.store.promptBatches.count == 1, "precondition")
        try f.send([F.prompt(terminal: "t1")])
        #expect(f.feed.entries.count == 1 && f.entry()?.sessionID == muted.id && f.counts(tab) == [1, 1, 1])
        #expect(f.notifier.count == 0 && f.store.promptBatches.isEmpty)
        try f.send([])
        #expect(f.feed.entries.isEmpty && f.counts(tab) == [0, 0, 0])
    }

    @Test func noSummaryIsAsked() throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt(terminal: "t0")])
        #expect(f.entry()?.summary == nil && f.store.bellDecisionHistory.records.isEmpty)
    }

    @Test func aRenamedServerChangesTheText() throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt()])
        var renamed = RemoteCreateFixture.gordon
        renamed.shortName = "stu\u{202E}dio"
        f.store.remoteServerDirectory.replace(with: [renamed, RemoteCreateFixture.joe])
        #expect(f.entry()?.message?.hasPrefix("macOS on studio may be asking") == true)
        #expect(f.entry().map(f.store.bellFeedPathLabel) == "studio")
        // The subscription began under the old name.
        try f.send([F.prompt(), F.prompt("p-2")])
        #expect(f.entry("p-2")?.message?.hasPrefix("macOS on studio may be asking") == true && f.notifier.withoutTab.last?.title == "studio")
    }

    @Test func theServersConfidenceChangesTheText() throws {
        let f = try F()
        defer { f.tearDown() }
        for (confidence, words) in [(nil, "may be asking"), (.certain, "asks"), (.possible, "may be asking"), (.unknown("RAW"), "may be asking")]
            as [(PromptConfidence?, String)] {
            try f.send([F.prompt(confidence: confidence)])
            #expect(f.entry()?.message?.hasPrefix("macOS on gordon \(words) for access to the camera. ") == true)
        }
        #expect(f.notifier.count == 1)
    }

    /// It belongs to the whole snapshot, so the prompts themselves are the same.
    @Test func aReasonAloneChangesTheTextOfEveryPrompt() throws {
        let f = try F()
        defer { f.tearDown() }
        let prompts = [F.prompt(), F.prompt("p-2")]
        try f.send(prompts)
        let before = f.feed.entries.map(\.message)
        func areBlocked() -> [Bool] { f.feed.entries.map { $0.message?.contains("Nobody can answer it until") == true } }
        try f.send(prompts, complete: false, reason: .sessionNotInFront)
        #expect(areBlocked() == [true, true])
        try f.send(prompts + [F.prompt("p-3")], complete: false, reason: .unknown("RAW"))
        #expect(areBlocked() == [false, false, false], "also when a new prompt comes with it")
        try f.send([], complete: false, reason: .sessionNotInFront)
        #expect(areBlocked() == [true, true, true], "none is gone")
        try f.send(prompts)
        #expect(f.feed.entries.map(\.message) == before && f.notifier.count == 2)
    }

    @Test func aReasonAloneLeavesReadAndUnreadAsTheyAre() throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try #require(f.firstTab)
        let prompts = [F.prompt(terminal: "t0"), F.prompt("p-2", terminal: "t0")]
        try f.send(prompts)
        f.store.markBellSeen(id: try #require(f.entry()?.id))
        #expect(f.counts(tab) == [1, 1, 1] && f.notifier.count == 1, "precondition")
        for reason in [.sessionNotInFront, .loginWindow, nil] as [PromptWatchReason?] {
            try f.send(prompts, complete: reason == nil, reason: reason)
            #expect(f.entry()?.message?.contains("Nobody can answer it until") == (reason == .sessionNotInFront))
            #expect(f.entry()?.seen == true && f.entry("p-2")?.seen == false)
            #expect(f.counts(tab) == [1, 1, 1] && f.feed.unseenCount == 1 && f.notifier.count == 1)
        }
    }

    @Test func withTheFlagOffNothingIsSubscribed() throws {
        for (flag, setting) in [(false, true), (true, false)] {
            var flags = F.flags
            flags.promptAlerts = flag
            let f = try F(flags: flags, setting: setting)
            defer { f.tearDown() }
            #expect(f.store.remoteTerminalRegistry.pollablePins() == ["aa11"], "precondition")
            #expect(f.data.subscribes(service: "prompts").isEmpty && f.feed.entries.isEmpty)
        }
    }

    /// With the flags each app ships with, and the switch left on from a Beta.
    @Test func aProdBuildShowsAndAsksNothing() throws {
        for variant in [ServiceNames.Variant.prod, .beta] {
            let isBeta = variant == .beta
            let flags = FeatureFlags.resolved(bundleIdentifier: variant.appBundleIdentifier, environment: [:])
            let f = try F(flags: flags)
            defer { f.tearDown() }
            #expect(f.store.remoteTerminalRegistry.pollablePins() == ["aa11"], "precondition")
            #expect(f.data.subscribes(service: "prompts").isEmpty == !isBeta)
            let old = ServerInfo(name: "gordon", serverVersion: "0.4.5", keyHash: "aa11", capabilities: ["terminals/1"])
            f.store.remoteServerDirectory.noteInfo(pin: "aa11", old)
            #expect(f.store.remoteTerminalRegistry.wantsInfo?("aa11") == isBeta)
            #expect((PromptAlertSettings(flags: flags, store: { f.store }) != nil) == isBeta)
            #expect(HelpCatalog.sections(flags: flags).contains { $0.id == "17-permission-prompts" } == isBeta)
            #expect(f.feed.entries.isEmpty && f.notifier.count == 0)
        }
    }
}
