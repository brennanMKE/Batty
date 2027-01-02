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

    @Test func readVisitedOrClosedItDoesNotComeBack() throws {
        let f = try F()
        defer { f.tearDown() }
        let visited = try f.openTab("t1"), closed = try f.openTab("t2")
        let prompts = [F.prompt(), F.prompt("p-2", terminal: "t1"), F.prompt("p-3", terminal: "t2")]
        try f.send(prompts)
        f.store.markBellSeen(id: try #require(f.entry()?.id))
        f.feed.removeReadEntries()
        f.store.windows[0].cleanUpBellState(forTabIDs: [visited.id])
        f.store.closeTab(id: closed.id)
        #expect(f.feed.entries.isEmpty, "precondition")
        try f.send(prompts)
        try f.send([prompts[0], F.prompt("p-2", .contacts, terminal: "t1"), prompts[2]])
        f.store.updatePromptAlerts()
        #expect(f.feed.entries.isEmpty && f.notifier.count == 1)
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
