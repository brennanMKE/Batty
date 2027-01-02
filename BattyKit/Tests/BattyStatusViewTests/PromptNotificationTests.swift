// PromptNotificationTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// When the notification for a permission prompt goes out: with its details, after
/// four seconds at the latest, and once.
@MainActor
struct PromptNotificationTests {
    private typealias F = PromptAlertFixture

    @Test func whatCountsAsDetailsDependsOnTheKind() {
        func has(_ kind: PromptKind, _ confidence: PromptAlertText.Confidence? = nil, _ change: (inout PermissionPrompt) -> Void = { _ in }) -> Bool {
            var prompt = F.prompt("p-1", kind, program: nil)
            change(&prompt)
            return PromptAlertText.hasDetails(prompt, confidence: confidence)
        }
        let new = PromptKind.unknown("screen-recording")
        for kind in [PromptKind.camera, .privacy, new] {
            #expect(!has(kind) && !has(kind, .possible))
            #expect(has(kind) { $0.permission = .camera })
            #expect(!has(kind) { $0.programName = "\u{202E}" }, "nothing of it can be shown")
            #expect(has(kind, .certain) == (kind == .camera))
            for confidence in [PromptAlertText.Confidence.certain, .possible, nil] {
                #expect(has(kind, confidence) { $0.programName = "ls" } == (kind != .privacy))
                #expect(has(kind, confidence) { $0.appName = "Notes" } == (kind != .privacy))
            }
        }
    }

    /// The real kind follows in an update. A name alone doesn't say what is asked for.
    @Test(arguments: [nil, "ls"])
    func aCertainPrivacyPromptWaitsForItsKind(program: String?) async throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt("p-1", .privacy, program: program, confidence: .certain)])
        #expect(f.entry()?.message?.hasPrefix("macOS on gordon asks for a permission. ") == true, "the entry doesn't wait")
        await f.wait(.seconds(1))
        #expect(f.notifier.count == 0)
        try f.send([F.prompt("p-1", .folder, program: "ls", permission: .desktopFolder, confidence: .certain)])
        #expect(f.notifier.withoutTab.map(\.body) == [
            "macOS on gordon asks for access to the Desktop folder. It comes from a program named “ls”; it isn't known which app started it.",
        ])
        await f.clock.advance(by: .seconds(10))
        #expect(f.notifier.count == 1)
    }

    @Test(arguments: [PromptKind.privacy, .unknown("screen-recording")])
    func aCertainPromptWithoutAnUpdateGoesInGeneralWords(kind: PromptKind) async throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt("p-1", kind, program: nil, confidence: .certain)])
        await f.wait(.milliseconds(3900))
        #expect(f.notifier.count == 0)
        await f.wait(.milliseconds(100))
        #expect(f.notifier.withoutTab.map(\.body) == ["macOS on gordon asks for a permission. It isn't known where it comes from."])
    }

    @Test func aCertainKindThatSaysEnoughGoesAtOnce() throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt(program: nil, confidence: .certain)])
        #expect(f.notifier.withoutTab.map(\.body) == ["macOS on gordon asks for access to the camera. It isn't known where it comes from."])
        #expect(f.store.promptBatches.isEmpty)
    }

    /// Each gets its real kind in its own snapshot, and the `reason` changes in between.
    @Test func severalThatWaitForTheirKindsSendOne() async throws {
        let f = try F()
        defer { f.tearDown() }
        func bare(_ id: String) -> PermissionPrompt { F.prompt(id, .privacy, program: nil, confidence: .certain) }
        func real(_ id: String) -> PermissionPrompt { F.prompt(id, .camera, program: nil, confidence: .certain) }
        try f.send([bare("p-1"), bare("p-2")])
        #expect(await f.clock.waitForSleepers(1))
        try f.send([real("p-1"), bare("p-2")])
        try f.send([real("p-1"), bare("p-2")], complete: false, reason: .sessionNotInFront)
        #expect(f.notifier.count == 0)
        try f.send([real("p-1"), real("p-2")], complete: false, reason: .sessionNotInFront)
        #expect(f.notifier.count == 1 && f.notifier.summaries.count == 1)
        await f.clock.advance(by: .seconds(10))
        try f.send([real("p-1"), real("p-2")])
        #expect(f.notifier.count == 1 && f.store.promptBatches.isEmpty)
    }

    @Test func aMutedSessionsPromptStaysSilentWhenItsKindComes() async throws {
        let f = try F()
        defer { f.tearDown() }
        f.session.notificationsMuted = true
        try f.send([F.prompt("p-1", .privacy, terminal: "t0", program: nil, confidence: .certain)])
        try f.send([F.prompt("p-1", .camera, terminal: "t0", program: nil, confidence: .certain)], complete: false, reason: .sessionNotInFront)
        #expect(f.entry()?.message?.contains("asks for access to the camera") == true)
        #expect(f.notifier.count == 0 && f.store.promptBatches.isEmpty && f.clock.pendingCount == 0)
    }

    @Test func detailsInTheFirstSnapshotNeedNoWait() throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt(terminal: "t0", program: "**a** `b`")])
        let post = try #require(f.notifier.onTabs.first)
        #expect(f.notifier.count == 1 && post.entry == f.entry())
        #expect(post.banner.body == f.entry()?.message && post.banner.body.contains("“**a** `b`”") && post.banner.title == f.session.title)
        #expect(f.store.promptBatches.isEmpty)
    }

    @Test func theNotificationWaitsForTheDetails() async throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.bare()])
        #expect(f.entry() != nil, "the entry doesn't wait")
        await f.wait(.milliseconds(2500))
        #expect(f.notifier.count == 0)
        try f.send([F.prompt()])
        let post = try #require(f.notifier.withoutTab.first)
        #expect(f.notifier.count == 1 && post.identifier == f.entry()?.id.uuidString)
        #expect(post.title == "gordon" && post.body == f.entry()?.message && post.body.contains("“ffmpeg”"))
        #expect(f.clock.pendingCount == 0)
        await f.clock.advance(by: .seconds(10))
        #expect(f.notifier.count == 1)
    }

    @Test func withoutDetailsItGoesAfterFourSeconds() async throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.bare()])
        await f.wait(.milliseconds(3900))
        #expect(f.notifier.count == 0)
        await f.wait(.milliseconds(100))
        #expect(f.notifier.withoutTab.map(\.body) == [
            "macOS on gordon shows a permission prompt or an ordinary alert. It isn't known where it comes from.",
        ])
        // The details that follow only change the entry.
        try f.send([F.prompt()])
        #expect(f.notifier.count == 1 && f.entry()?.message?.contains("ffmpeg") == true)
    }

    @Test func aPromptGoneInTimeSendsNone() async throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.bare()])
        #expect(await f.clock.waitForSleepers(1))
        let task = f.store.promptBatches.first?.task
        try f.send([])
        await awaitTaskBounded(task)
        await f.clock.advance(by: .seconds(4))
        #expect(f.notifier.count == 0 && f.store.promptBatches.isEmpty)
    }

    @Test func aPromptReadInTimeSendsNone() async throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.bare()])
        f.store.markBellSeen(id: try #require(f.entry()?.id))
        await f.wait(.seconds(4))
        #expect(f.notifier.count == 0 && f.store.promptBatches.isEmpty && f.entry() != nil)
    }

    /// The Session was muted while it waited.
    @Test func aSessionMutedInTimeSendsNone() async throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.bare(terminal: "t0")])
        f.session.notificationsMuted = true
        await f.wait(.seconds(4))
        #expect(f.notifier.count == 0 && f.entry() != nil)
        // Unmuted, the same prompt rings no more, also when the server names it again.
        f.session.notificationsMuted = false
        try f.send([])
        try f.send([F.prompt(terminal: "t0")])
        #expect(f.entry() != nil && f.notifier.count == 0 && f.store.promptBatches.isEmpty)
    }

    @Test func unmutingDoesNotRingForAListedPrompt() throws {
        let f = try F()
        defer { f.tearDown() }
        f.session.notificationsMuted = true
        try f.send([F.bare(terminal: "t0")])
        #expect(f.entry() != nil && f.store.promptBatches.isEmpty, "precondition")
        f.session.notificationsMuted = false
        try f.send([F.prompt(terminal: "t0")])
        f.store.updatePromptAlerts()
        try f.send([])
        try f.send([F.prompt(terminal: "t0")])
        #expect(f.entry() != nil && f.notifier.count == 0 && f.store.promptBatches.isEmpty)
        // A new one does ring.
        try f.send([F.prompt(terminal: "t0"), F.prompt("p-2", terminal: "t0")])
        #expect(f.notifier.count == 1 && f.notifier.onTabs.first?.entry == f.entry("p-2"))
    }

    /// What had its notification is forgotten then, as for every prompt.
    @Test func afterARelaunchAnOpenPromptRingsOnceUnlessItsSessionIsMuted() throws {
        for isMuted in [true, false] {
            let before = try F()
            before.session.notificationsMuted = true
            try before.send([F.prompt(terminal: "t0")])
            #expect(before.entry() != nil && before.notifier.count == 0, "precondition")
            before.tearDown()
            let f = try F()
            defer { f.tearDown() }
            f.session.notificationsMuted = isMuted
            try f.send([F.prompt(terminal: "t0")])
            try f.send([F.prompt("p-1", .contacts, terminal: "t0")])
            #expect(f.entry()?.seen == false && f.notifier.count == (isMuted ? 0 : 1))
        }
    }

    /// Its details are still missing, and the Session is unmuted before they come.
    @Test func aMoveToAMutedSessionEndsTheWait() async throws {
        let f = try F()
        defer { f.tearDown() }
        let muted = f.addSession()
        muted.notificationsMuted = true
        try f.openTab("t1", in: muted.tree.allPanes[0])
        try f.send([F.bare()])
        #expect(await f.clock.waitForSleepers(1))
        let task = f.store.promptBatches.first?.task
        try f.send([F.bare(terminal: "t1")])
        #expect(f.entry()?.sessionID == muted.id && f.store.promptBatches.isEmpty)
        muted.notificationsMuted = false
        await awaitTaskBounded(task)
        await f.clock.advance(by: .seconds(4))
        try f.send([F.prompt(terminal: "t1")])
        #expect(f.entry() != nil && f.notifier.count == 0 && f.store.promptBatches.isEmpty)
    }

    @Test func aSilentPromptIsNotInTheNotificationOfAnother() throws {
        let f = try F()
        defer { f.tearDown() }
        f.session.notificationsMuted = true
        try f.send([F.prompt(terminal: "t0"), F.prompt("p-2")])
        #expect(f.feed.entries.count == 2 && f.notifier.count == 1)
        #expect(f.notifier.withoutTab.first?.identifier == f.entry("p-2")?.id.uuidString)
    }

    @Test func severalInOneSnapshotSendOne() async throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt(age: 20), F.bare("p-2", terminal: "t0")])
        #expect(f.feed.entries.count == 2 && f.notifier.count == 0, "one still has no details")
        await f.wait(.seconds(4))
        let post = try #require(f.notifier.summaries.first)
        #expect(f.notifier.count == 1 && post.newest == f.entry("p-2"))
        #expect(post.body.contains("2") && post.body.contains("gordon"))
    }

    @Test func theOneForSeveralGoesWithTheLast() throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt(), F.prompt("p-2"), F.prompt("p-3")])
        let id = try #require(f.notifier.summaries.first?.id)
        try f.send([F.prompt(), F.prompt("p-2")])
        f.store.markBellSeen(id: try #require(f.entry()?.id))
        #expect(!f.notifier.withdrawn.contains(id))
        try f.send([F.prompt()])
        #expect(f.notifier.withdrawn.contains(id))
    }

    @Test func anEvictedEntrysNotificationGoesWithItsPrompt() throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt()])
        let id = try #require(f.entry()?.id)
        #expect(f.notifier.withoutTab.map(\.identifier) == [id.uuidString], "precondition")
        for _ in 0..<BellFeedStore.cap {
            f.feed.record(BellFeedEntry(timestamp: F.time, windowID: UUID(), sessionID: UUID(), paneID: UUID(), tabID: UUID(), surfaceID: UUID()))
        }
        #expect(f.entry() == nil && !f.notifier.withdrawn.contains(id), "precondition")
        try f.send([])
        #expect(f.notifier.withdrawn.contains(id))
    }

    /// An id is never used again, so it is the same prompt.
    @Test func aPromptThatComesBackDoesNotRingAgain() throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt()])
        try f.send([])
        #expect(f.entry() == nil && f.notifier.count == 1, "precondition")
        try f.send([F.prompt()])
        #expect(f.entry()?.seen == false && f.notifier.count == 1 && f.store.promptBatches.isEmpty)
        // Nor does it after the switch was off.
        f.base.defaults.set(false, forKey: SettingsPreference.promptAlertsKey)
        f.store.updatePromptAlerts()
        #expect(f.entry() == nil, "precondition")
        f.base.defaults.set(true, forKey: SettingsPreference.promptAlertsKey)
        f.store.updatePromptAlerts()
        try f.send([F.prompt(), F.prompt("p-2")])
        #expect(f.feed.entries.count == 2)
        #expect(f.notifier.withoutTab.map(\.identifier) == ["p-1", "p-2"].map { PromptRef(pin: "aa11", id: $0).entryID.uuidString })
    }

    /// It went, or Batty stopped following the server, before its notification was due.
    @Test(arguments: [true, false])
    func aPromptThatComesBackStillRingsIfItHasNot(isGone: Bool) throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.bare()])
        if isGone {
            try f.send([])
        } else {
            f.store.closeTab(id: try #require(f.firstTab?.id))
            f.store.updatePromptAlerts()
            try f.openTab("t0")
        }
        #expect(f.feed.entries.isEmpty && f.notifier.count == 0 && f.store.promptBatches.isEmpty, "precondition")
        try f.send([F.prompt()])
        #expect(f.entry() != nil && f.notifier.count == 1)
    }

    @Test func aLaterChangeSendsNoSecondOne() async throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt()])
        try f.send([F.prompt(terminal: "t0")])
        try f.send([F.prompt(program: "other"), F.bare("p-2")])
        #expect(f.notifier.count == 1)
        await f.wait(.seconds(4))
        #expect(f.notifier.withoutTab.map(\.identifier) == ["p-1", "p-2"].map { PromptRef(pin: "aa11", id: $0).entryID.uuidString })
    }

    // MARK: - Clicks

    /// Its Tab was closed meanwhile. The notification still names that Tab and its Session.
    @Test(arguments: [true, false])
    func aClickGoesWhereTheEntryIsNow(hasOtherTab: Bool) throws {
        let f = try F()
        defer { f.tearDown() }
        let pane = f.addSession().tree.allPanes[0], home = f.session.id, window = f.store.windows[0]
        let other = hasOtherTab ? try f.openTab("t1", controls: false) : nil
        let closing = try f.openTab("t1", in: pane)
        try f.openTab("t2")
        try f.send([F.prompt(terminal: "t1")])
        let click = try #require(f.notifier.clicks.first), id = try #require(f.entry()?.id)
        #expect(click.tabID == closing.id, "precondition")
        f.store.closeTab(id: closing.id)
        #expect(f.store.notificationTapRoute(for: click) == .jumpToEntry(id))
        f.store.handleNotificationTap(click)
        #expect(window.selectedSessionID == home && f.entry()?.seen == true && f.feed.unseenCount == 0)
        #expect(f.entry()?.tabID == other?.id ?? BellFeedEntry.systemID)
        if let other { #expect(window.locate(tabID: other.id)?.isFocused == true) }
    }

    @Test func aClickOnTheOneForTwoGoesToTheNewest() throws {
        let f = try F()
        defer { f.tearDown() }
        let older = try f.openTab("t2"), newest = try f.openTab("t1", in: f.addSession().tree.allPanes[0])
        try f.send([F.prompt("p-2", terminal: "t2", age: 20), F.prompt(terminal: "t1")])
        let summary = try #require(f.notifier.summaries.first?.id)
        f.store.handleNotificationTap(try #require(f.notifier.clicks.first))
        #expect(f.store.windows[0].locate(tabID: newest.id)?.isFocused == true)
        #expect(f.entry()?.seen == true && f.entry("p-2")?.seen == false && f.counts(older) == [1, 1, 1])
        #expect(!f.notifier.withdrawn.contains(summary))
        f.store.markBellSeen(id: try #require(f.entry("p-2")?.id))
        #expect(f.notifier.withdrawn.contains(summary) && f.feed.entries.count == 2)
    }

    @Test func aClickOnTheOneForTwoOnOneTabReadsBoth() throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1", in: f.addSession().tree.allPanes[0])
        try f.send([F.prompt(terminal: "t1"), F.prompt("p-2", terminal: "t1")])
        let summary = try #require(f.notifier.summaries.first?.id)
        f.store.handleNotificationTap(try #require(f.notifier.clicks.first))
        #expect(f.store.windows[0].locate(tabID: tab.id)?.isFocused == true && f.counts(tab) == [0, 0, 0])
        #expect(f.feed.entries.count == 2 && f.feed.unseenCount == 0 && f.notifier.withdrawn.contains(summary))
    }

    @Test func aClickOnTheOneForTwoWithoutATabReadsTheNewest() throws {
        let f = try F()
        defer { f.tearDown() }
        let front = try #require(f.firstTab)
        try f.send([F.prompt("p-2", age: 20), F.prompt()])
        let summary = try #require(f.notifier.summaries.first?.id)
        f.store.handleNotificationTap(try #require(f.notifier.clicks.first))
        #expect(f.entry()?.seen == true && f.entry("p-2")?.seen == false && f.feed.entries.count == 2)
        #expect(f.store.windows[0].locate(tabID: front.id)?.isFocused == true && !f.notifier.withdrawn.contains(summary))
    }

    /// The other one still waits.
    @Test(arguments: [true, false])
    func aClickOnTheOneForTwoAfterTheNewestIsGone(onTabs: Bool) throws {
        let f = try F()
        defer { f.tearDown() }
        let newest = try f.openTab("t1", in: f.addSession().tree.allPanes[0]), front = try f.openTab("t2"), window = f.store.windows[0]
        let other = F.prompt("p-2", terminal: onTabs ? "t2" : nil, age: 20)
        try f.send([other, F.prompt(terminal: onTabs ? "t1" : nil)])
        #expect(f.notifier.summaries.count == 1 && window.locate(tabID: front.id)?.isFocused == true, "precondition")
        try f.send([other])
        let click = try #require(f.notifier.clicks.first)
        #expect(f.store.notificationTapRoute(for: click) == (onTabs ? .openTab(newest.id) : .activateOnly))
        f.store.handleNotificationTap(click)
        #expect(window.locate(tabID: (onTabs ? newest : front).id)?.isFocused == true)
        #expect(f.feed.entries.map(\.prompt?.id) == ["p-2"] && f.entry("p-2")?.seen == false)
    }

    nonisolated enum OldPlace: CaseIterable, Sendable {
        case tabOpen, tabClosed, sessionClosed, neverOnTab
    }

    @Test(arguments: OldPlace.allCases)
    func aClickOnAnOldNotificationAfterItsPromptIsGone(place: OldPlace) throws {
        let f = try F()
        defer { f.tearDown() }
        let session = f.addSession(), other = try #require(f.firstTab)
        let tab = try f.openTab("t1", in: session.tree.allPanes[0])
        try f.send([F.prompt(terminal: place == .neverOnTab ? nil : "t1")])
        try f.send([F.prompt("p-2", terminal: "t0")])
        #expect(f.feed.entries.map(\.prompt?.id) == ["p-2"], "precondition")
        let route: NotificationTapRoute
        switch place {
        case .tabOpen: route = .openTab(tab.id)
        case .tabClosed:
            f.store.closeTab(id: tab.id)
            route = .openSession(session.id)
        case .sessionClosed:
            f.store.removeSession(id: session.id)
            route = .activateOnly
        case .neverOnTab: route = .activateOnly
        }
        let click = try #require(f.notifier.clicks.first)
        #expect(f.store.notificationTapRoute(for: click) == route)
        f.store.handleNotificationTap(click)
        #expect(f.store.windows[0].selectedSessionID == (route == .activateOnly ? f.session.id : session.id))
        #expect(f.feed.entries.map(\.prompt?.id) == ["p-2"] && f.entry("p-2")?.seen == false && f.counts(other) == [1, 1, 1])
    }
}
