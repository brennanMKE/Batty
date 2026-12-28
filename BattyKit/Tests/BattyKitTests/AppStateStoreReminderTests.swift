// AppStateStoreReminderTests.swift

import Foundation
import Testing
@testable import BattyKit

@MainActor
final class SpyReminderNotifier: BellNotifying {
    struct Posted: Equatable {
        let fired: FiredReminder
        let sessionTitle: String
    }

    private(set) var reminders: [Posted] = []
    private(set) var postedIdentifiers: [String] = []
    private(set) var bells: [BellFeedEntry] = []
    /// Pending system requests by identifier, with UN semantics: scheduling
    /// replaces, and an in-app post under the same identifier replaces too.
    private(set) var scheduled: [String: ScheduledReminderNotification] = [:]

    func post(for entry: BellFeedEntry, banner: BellBannerText, playSound: Bool) {
        bells.append(entry)
    }

    func postReminder(_ fired: FiredReminder, projectID: UUID?, sessionTitle: String) {
        let id = ScheduledReminderNotification.identifier(for: fired.id)
        scheduled[id] = nil
        postedIdentifiers.append(id)
        reminders.append(Posted(fired: fired, sessionTitle: sessionTitle))
    }

    func scheduleReminder(_ notification: ScheduledReminderNotification) {
        scheduled[notification.identifier] = notification
    }

    func removeScheduledReminders(ids: [UUID]) {
        for id in ids { scheduled[ScheduledReminderNotification.identifier(for: id)] = nil }
    }

    func removeAllScheduledReminders() {
        scheduled.removeAll()
    }
}

/// Fire path, jump, seen-ness and close behavior of Session Reminders against
/// a real `AppStateStore`, with a `TestClock` standing in for time. The store's
/// own `onFire` is wrapped so each firing is an event the test awaits.
@MainActor
final class AppStateStoreReminderTests {
    private let testDefaults = TestDefaults()
    private let clock = TestClock(now: ReminderFixture.anchor)
    private let notifier = SpyReminderNotifier()
    private let recorder = FiringRecorder()
    private let store: AppStateStore

    init() {
        store = AppStateStore(
            notifier: notifier,
            preferences: testDefaults.defaults,
            reminderClock: clock,
            reminderCalendar: { ReminderFixture.calendar() }
        )
        store.isBattyActiveProvider = { false }
        let original = store.reminderScheduler.onFire
        store.reminderScheduler.onFire = { [recorder] firing in
            original(firing)
            recorder.record(firing)
        }
    }

    @MainActor deinit { testDefaults.tearDown() }

    /// Sets a Reminder and drives the clock to its due time.
    @discardableResult
    private func fire(
        _ minutes: Int,
        note: String? = nil,
        on sessionID: UUID
    ) async throws -> ReminderFiring {
        _ = try #require(store.setReminder(.after(minutes: minutes), note: note, forSessionID: sessionID))
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(minutes * 60))
        return try #require(await recorder.next())
    }

    /// A Session whose focus is not the default one: a second Pane, focused,
    /// holding a second Tab, active.
    private func sessionWithNonDefaultFocus(title: String) -> (session: SessionRuntime, firstPane: PaneRuntime, secondPane: PaneRuntime, secondTab: TabRuntime) {
        let session = store.addSession(title: title)!
        let firstPane = session.focusedPaneAnyKind
        let secondPane = session.tree.splitFocusedPane(direction: .horizontal, inheritingFrom: firstPane)
        let secondTab = secondPane.addTab()
        session.tree.focusedPaneID = secondPane.id
        return (session, firstPane, secondPane, secondTab)
    }

    // MARK: - Setting

    @Test func settingAReminderRecordsNoEntryAndPostsNothing() throws {
        let session = store.sessions[0]
        let made = try #require(store.setReminder(.after(minutes: 15), note: " call back ", forSessionID: session.id))

        #expect(session.reminder == made)
        #expect(made.note == "call back")
        #expect(store.bellFeed.entries.isEmpty)
        #expect(notifier.reminders.isEmpty)
        #expect(store.pendingReminderCount == 1)
    }

    @Test func anOutOfBoundsRequestSetsNothing() {
        let session = store.sessions[0]
        #expect(store.setReminder(.after(minutes: 0), forSessionID: session.id) == nil)
        #expect(session.reminder == nil)
        #expect(store.reminderScheduler.pendingCount == 0)
    }

    @Test func aSecondReminderReplacesTheFirstOnTheSession() throws {
        let session = store.sessions[0]
        _ = try #require(store.setReminder(.after(minutes: 10), note: "one", forSessionID: session.id))
        let second = try #require(store.setReminder(.after(minutes: 20), note: "two", forSessionID: session.id))
        #expect(session.reminder == second)
        #expect(store.reminderScheduler.pendingCount == 1)
        #expect(store.pendingReminderCount == 1)
    }

    @Test func cancellingClearsTheSessionAndTheScheduler() async throws {
        let session = store.sessions[0]
        _ = try #require(store.setReminder(.after(minutes: 10), forSessionID: session.id))
        #expect(await clock.waitForSleepers(1))
        store.cancelReminder(forSessionID: session.id)
        #expect(session.reminder == nil)
        #expect(clock.pendingCount == 0)
        #expect(store.pendingReminderCount == 0)
    }

    // MARK: - Fire effects

    @Test func aMutedSessionStillPostsItsReminder() async throws {
        let target = store.addSession(title: "quiet")!
        target.notificationsMuted = true
        store.selectedSessionID = store.sessions[0].id
        try await fire(5, on: target.id)
        #expect(notifier.reminders.count == 1)
        #expect(store.firedReminders.items.count == 1)
        #expect(store.firedReminders.items.first?.seen == false)

        store.recordCLINotification(tabID: target.focusedPaneAnyKind.activeTabID, title: "Done", body: nil, playSound: false)
        #expect(store.bellFeed.entries.isEmpty, "the mute still drops bells")
        #expect(store.firedReminders.items.count == 1)
    }

    @Test func aReminderOnTheFrontmostSessionIsStillUnseenAndPosted() async throws {
        let frontmost = store.sessions[0]
        #expect(store.selectedSessionID == frontmost.id)
        try await fire(5, note: "now", on: frontmost.id)

        #expect(store.firedReminders.items.first?.seen == false)
        #expect(notifier.reminders.count == 1)
    }

    @Test func reminderFiredOnTheSelectedSessionWhileActiveStillAddsAnUnreadItem() async throws {
        store.isBattyActiveProvider = { true }
        let selected = store.sessions[0]
        #expect(store.selectedSessionID == selected.id)
        try await fire(5, note: "now", on: selected.id)

        #expect(store.firedReminders.items.count == 1)
        #expect(store.firedReminders.items.first?.seen == false)
        #expect(store.bellFeed.entries.isEmpty)
    }

    @Test func turningSystemNotificationsOffSuppressesThePostButNotTheItem() async throws {
        testDefaults.defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let target = store.addSession(title: "silent")!
        try await fire(5, on: target.id)

        #expect(store.firedReminders.items.count == 1)
        #expect(notifier.reminders.isEmpty)
    }

    @Test func aFiringForASessionThatIsGoneRecordsNothing() {
        store.fireReminder(ReminderFiring(
            sessionID: UUID(),
            reminder: SessionReminder(createdAt: ReminderFixture.anchor, target: .instant(ReminderFixture.anchor)),
            dueDate: ReminderFixture.anchor))
        #expect(store.firedReminders.items.isEmpty)
        #expect(store.bellFeed.entries.isEmpty)
        #expect(notifier.reminders.isEmpty)
    }

    // MARK: - Jump

    @Test func openingTheReminderSessionLeavesFocusExactlyWhereItWas() async throws {
        let fixture = sessionWithNonDefaultFocus(title: "build")
        store.selectedSessionID = store.sessions[0].id
        try await fire(5, note: "back to it", on: fixture.session.id)

        // The user moves focus after the Reminder fired.
        fixture.session.tree.focusedPaneID = fixture.firstPane.id
        let firstTabID = fixture.firstPane.activeTabID

        store.openReminderSession(sessionID: fixture.session.id)

        #expect(store.selectedSessionID == fixture.session.id)
        #expect(fixture.session.tree.focusedPaneID == fixture.firstPane.id, "opening must not move to the Pane focused at fire time")
        #expect(fixture.firstPane.activeTabID == firstTabID)
        #expect(fixture.secondPane.activeTabID == fixture.secondTab.id)
        #expect(store.firedReminders.items.isEmpty, "opening is a visit, which removes the fired Reminder")
    }

    @Test func openingTheAlreadySelectedReminderSessionRemovesItsItem() async throws {
        let target = store.addSession(title: "selected")!
        try await fire(5, on: target.id)
        #expect(store.selectedSessionID == target.id, "precondition: no selection change will happen")
        #expect(store.firedReminders.items.first?.seen == false)

        store.openReminderSession(sessionID: target.id)

        #expect(store.firedReminders.items.isEmpty)
        #expect(store.firedReminders.unseenSessionIDs.isEmpty)
    }

    // MARK: - Seen

    // MARK: - Closing the Session

    @Test func closingTheSessionCancelsItsPendingReminderSilently() async throws {
        let doomed = store.addSession(title: "doomed")!
        let survivor = store.addSession(title: "survivor")!
        _ = try #require(store.setReminder(.after(minutes: 10), forSessionID: doomed.id))
        _ = try #require(store.setReminder(.after(minutes: 20), note: "still here", forSessionID: survivor.id))
        #expect(await clock.waitForSleepers(1))

        store.removeSession(id: doomed.id)

        #expect(store.reminderScheduler.pendingCount == 1)
        #expect(store.pendingReminderCount == 1)
        #expect(store.firedReminders.items.isEmpty)
        #expect(store.bellFeed.entries.isEmpty)
        #expect(notifier.reminders.isEmpty)

        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(20 * 60))
        let firing = try #require(await recorder.next())
        #expect(firing.sessionID == survivor.id)
    }

    @Test func closingATabOfTheSessionKeepsItsFiredReminderUnread() async throws {
        let fixture = sessionWithNonDefaultFocus(title: "two tabs")
        store.selectedSessionID = store.sessions[0].id
        let firing = try await fire(5, note: "still due", on: fixture.session.id)

        store.windows[0].closeTab(id: fixture.secondTab.id)

        #expect(store.firedReminders.items.map(\.id) == [firing.reminder.id])
        #expect(store.firedReminders.items.first?.seen == false)
        #expect(store.firedReminders.unseenSessionIDs == [fixture.session.id])
    }

    @Test func editingOnlyTheNoteOfATomorrowReminderKeepsItsResolvedDate() async throws {
        let session = store.sessions[0]
        let original = try #require(store.setReminder(ReminderTime.defaultTomorrow.tomorrowSpec, note: "a", forSessionID: session.id))
        #expect(await clock.waitForSleepers(1))
        // 01:00 the next day: "tomorrow" would now mean a day later.
        await clock.advance(by: .seconds(10 * 3600))
        let edited = try #require(store.updateReminderNote("b", reminderID: original.id, forSessionID: session.id))
        #expect(edited.target == original.target)
        #expect(edited.id == original.id)
        #expect(edited.note == "b")
        #expect(session.reminder == edited)
    }

    @Test func aSessionCloseConfirmationMentionsItsPendingReminder() throws {
        let busy = store.addSession(title: "busy")!
        _ = try #require(store.setReminder(.after(minutes: 10), forSessionID: busy.id))
        busy.focusedPaneAnyKind.activeTab?.needsConfirmCloseOverride = true

        store.windows[0].requestRemoveSession(id: busy.id, endsRemote: true)

        let message = try #require(store.windows[0].pendingCloseRequest?.message)
        #expect(message.contains("reminder"))
    }

    // MARK: - Scheduled system requests (#0566)

    @Test func settingAReminderSchedulesOneSystemRequest() throws {
        let session = store.addSession(title: "prs")!
        let reminder = try #require(store.setReminder(.after(minutes: 15), note: "check on PRs", forSessionID: session.id))
        #expect(notifier.scheduled.count == 1)
        let request = try #require(notifier.scheduled[ScheduledReminderNotification.identifier(for: reminder.id)])
        #expect(request.title == "check on PRs")
        #expect(request.subtitle == "prs")
        #expect(notifier.reminders.isEmpty)
    }

    @Test func editingAReminderReplacesItsScheduledRequest() throws {
        let session = store.addSession(title: "edit")!
        let first = try #require(store.setReminder(.after(minutes: 15), forSessionID: session.id))
        let second = try #require(store.setReminder(.after(minutes: 30), forSessionID: session.id))
        #expect(first.id != second.id)
        #expect(Array(notifier.scheduled.keys) == [ScheduledReminderNotification.identifier(for: second.id)])
    }

    @Test func editingOnlyTheNoteOfATomorrowReminderReschedulesUnderTheSameIdentifier() throws {
        let session = store.addSession(title: "tomorrow")!
        let first = try #require(store.setReminder(.tomorrow(hour: 9, minute: 0), note: "old", forSessionID: session.id))
        let edited = try #require(store.updateReminderNote("new", reminderID: first.id, forSessionID: session.id))
        #expect(edited.id == first.id)
        #expect(notifier.scheduled.count == 1)
        #expect(notifier.scheduled[ScheduledReminderNotification.identifier(for: first.id)]?.title == "new")
    }

    @Test func aBarCommitSchedulesAndReplacesTheSystemRequestAndRemembersAPickedTomorrowTime() throws {
        let session = store.addSession(title: "bar")!
        let first = try #require(store.commitReminderBar(.set(.after(minutes: 20), note: "a"), forSessionID: session.id).reminder)
        #expect(Array(notifier.scheduled.keys) == [ScheduledReminderNotification.identifier(for: first.id)])
        let picked = ReminderFixture.date(2026, 10, 15, 8, 30)
        let second = try #require(store.commitReminderBar(.set(.at(picked), note: "b"), forSessionID: session.id).reminder)
        #expect(second.id != first.id)
        #expect(second.target == .instant(picked))
        #expect(Array(notifier.scheduled.keys) == [ScheduledReminderNotification.identifier(for: second.id)])
        #expect(notifier.scheduled.values.first?.title == "b")
        #expect(store.tomorrowReminderTime == ReminderTime(hour: 8, minute: 30))
    }

    @Test func editingOnlyTheTextKeepsTheDueInstantAndTheIdentifier() async throws {
        let session = store.addSession(title: "keep")!
        let original = try #require(store.setReminder(.after(minutes: 15), note: "a", forSessionID: session.id))
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(20))
        let edited = try #require(store.commitReminderBar(.keep(reminderID: original.id, note: "b"), forSessionID: session.id).reminder)
        #expect(edited.id == original.id)
        #expect(edited.target == original.target)
        #expect(edited.createdAt == original.createdAt)
        #expect(edited.note == "b")
        #expect(session.reminder == edited)
        #expect(store.reminderScheduler.pendingCount == 1)
        #expect(Array(notifier.scheduled.keys) == [ScheduledReminderNotification.identifier(for: original.id)])
        #expect(notifier.scheduled.values.first?.title == "b")
    }

    private func editBar(for session: SessionRuntime, text: String) -> ReminderBarModel {
        var model = ReminderBarModel(
            editing: session.reminder,
            suggestion: nil,
            tomorrow: store.tomorrowReminderTime,
            now: store.reminderScheduler.now,
            calendar: store.reminderScheduler.calendar)
        model.text = text
        return model
    }

    @discardableResult
    private func commitBar(_ model: inout ReminderBarModel, row: ReminderBarRow, on session: SessionRuntime) throws -> ReminderBarOutcome {
        let commit = model.commit(row: row, now: store.reminderScheduler.now, calendar: store.reminderScheduler.calendar)
        return store.commitReminderBar(try #require(commit), forSessionID: session.id)
    }

    private func keepRow(_ model: ReminderBarModel) throws -> ReminderBarRow {
        try #require(model.rows.first { if case .keep = $0 { true } else { false } })
    }

    @Test func keepFromABarOpenedOnAnEarlierReminderNeverRewritesTheReplacement() throws {
        let session = store.addSession(title: "api")!
        _ = try #require(store.setReminder(.after(minutes: 15), note: "a", forSessionID: session.id))
        var model = editBar(for: session, text: "edited")
        let b = try #require(store.setReminder(.after(minutes: 30), note: "b", forSessionID: session.id))
        let keep = try keepRow(model)
        #expect(try commitBar(&model, row: keep, on: session) == .reminderGone(fired: false))
        #expect(session.reminder?.id == b.id)
        #expect(session.reminder?.note == "b")
        #expect(notifier.scheduled[ScheduledReminderNotification.identifier(for: b.id)]?.title == "b")
        #expect(notifier.scheduled.count == 1)
    }

    @Test func removeFromABarOpenedOnAnEarlierReminderLeavesTheReplacementPending() throws {
        let session = store.addSession(title: "api")!
        _ = try #require(store.setReminder(.after(minutes: 15), note: "a", forSessionID: session.id))
        var model = editBar(for: session, text: "edited")
        let b = try #require(store.setReminder(.after(minutes: 30), note: "b", forSessionID: session.id))
        #expect(try commitBar(&model, row: .remove, on: session) == .reminderGone(fired: false))
        #expect(session.reminder == b)
        #expect(store.reminderScheduler.pendingCount == 1)
        #expect(notifier.scheduled.count == 1)
    }

    @Test func keepAfterTheBarsReminderFiredReportsItGoneAndChangesNothing() async throws {
        let session = store.addSession(title: "api")!
        _ = try #require(store.setReminder(.after(minutes: 5), note: "a", forSessionID: session.id))
        var model = editBar(for: session, text: "edited")
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(300))
        _ = try #require(await recorder.next())
        let keep = try keepRow(model)
        #expect(try commitBar(&model, row: keep, on: session) == .reminderGone(fired: true))
        #expect(session.reminder == nil)
        #expect(store.reminderScheduler.pendingCount == 0)
        #expect(notifier.scheduled.isEmpty)
        #expect(store.firedReminders.items.first?.note == "a")
    }

    @Test func removeAfterTheBarsReminderFiredCancelsNothing() async throws {
        let session = store.addSession(title: "api")!
        _ = try #require(store.setReminder(.after(minutes: 5), note: "a", forSessionID: session.id))
        var model = editBar(for: session, text: "edited")
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(300))
        _ = try #require(await recorder.next())
        #expect(try commitBar(&model, row: .remove, on: session) == .reminderGone(fired: true))
        #expect(session.reminder == nil)
        #expect(store.firedReminders.items.count == 1)
    }

    @Test func keepWithTheBarsReminderStillPendingChangesOnlyItsText() throws {
        let session = store.addSession(title: "api")!
        let a = try #require(store.setReminder(.after(minutes: 15), note: "a", forSessionID: session.id))
        var model = editBar(for: session, text: "edited")
        let keep = try keepRow(model)
        guard case .saved(let r) = try commitBar(&model, row: keep, on: session) else {
            Issue.record("expected .saved"); return
        }
        #expect(r.id == a.id)
        #expect(r.target == a.target)
        #expect(r.createdAt == a.createdAt)
        #expect(r.note == "edited")
        #expect(session.reminder == r)
    }

    @Test func keepingWithNoReminderPendingDoesNothing() {
        let session = store.addSession(title: "none")!
        #expect(store.commitReminderBar(.keep(reminderID: UUID(), note: "x"), forSessionID: session.id) == .reminderGone(fired: false))
        #expect(session.reminder == nil)
        #expect(store.reminderScheduler.pendingCount == 0)
        #expect(notifier.scheduled.isEmpty)
    }

    @Test func removingFromTheBarCancelsTheReminder() throws {
        let session = store.addSession(title: "remove")!
        let a = try #require(store.setReminder(.after(minutes: 15), note: "a", forSessionID: session.id))
        #expect(store.commitReminderBar(.remove(reminderID: a.id), forSessionID: session.id) == .removed)
        #expect(session.reminder == nil)
        #expect(notifier.scheduled.isEmpty)
    }

    // MARK: - Notification actions

    @Test func remindAgainSetsAFifteenMinuteReminderWithTheSameText() async throws {
        try await remindAgainFromTheBanner(15)
    }

    @Test func remindAgainSetsAOneHourReminderWithTheSameText() async throws {
        try await remindAgainFromTheBanner(60)
    }

    @Test func remindAgainForAGoneSessionDoesNothing() {
        store.handleNotificationTap(NotificationTapPayload(
            reminderID: UUID(), sessionID: UUID(), note: "x", action: .remindAgain(minutes: 15)))
        #expect(store.pendingReminderCount == 0)
        #expect(notifier.scheduled.isEmpty)
    }

    @Test func remindAgainWithNoReminderIDLeavesAPendingReminderAlone() async throws {
        let session = store.addSession(title: "api")!
        store.selectedSessionID = store.sessions[0].id
        _ = try await fire(5, note: "check the deploy", on: session.id)
        let newer = try #require(store.setReminder(.after(minutes: 60), note: "review PR 412", forSessionID: session.id))
        store.handleNotificationTap(NotificationTapPayload(
            reminderID: nil,
            sessionID: session.id,
            note: "check the deploy",
            action: .remindAgain(minutes: 15)))
        #expect(session.reminder == newer)
        #expect(store.reminderScheduler.pendingCount == 1)
        #expect(Array(notifier.scheduled.keys) == [ScheduledReminderNotification.identifier(for: newer.id)])
        #expect(store.firedReminders.items.count == 1)
        #expect(store.firedReminders.items.first?.seen == true)
    }

    @Test func pressingRemindAgainTwiceOnTheSameBannerKeepsTheFirstNewReminder() async throws {
        let target = store.addSession(title: "again")!
        let firing = try await fire(5, note: "check the deploy", on: target.id)
        let payload = NotificationTapPayload(
            reminderID: firing.reminder.id,
            sessionID: target.id,
            note: "check the deploy",
            action: .remindAgain(minutes: 15))
        store.handleNotificationTap(payload)
        let first = try #require(target.reminder)
        store.handleNotificationTap(payload)
        #expect(target.reminder?.id == first.id)
        #expect(target.reminder?.target == first.target)
        #expect(store.reminderScheduler.pendingCount == 1)
    }

    @Test func openActionRoutesToTheReminderSession() async throws {
        let target = store.addSession(title: "open")!
        store.selectedSessionID = store.sessions[0].id
        let firing = try await fire(5, note: "n", on: target.id)
        let payload = NotificationTapPayload(
            reminderID: firing.reminder.id, sessionID: target.id, note: "n", action: .open)
        #expect(store.notificationTapRoute(for: payload) == .openReminderSession(target.id))
        store.handleNotificationTap(payload)
        #expect(store.selectedSessionID == target.id)
        #expect(target.reminder == nil, "Open Session sets no new Reminder")
        #expect(store.firedReminders.items.isEmpty)
    }

    @Test func inAppPostCarriesTheInAppCategoryAndSessionAndNote() async throws {
        let target = store.addSession(title: "api")!
        store.selectedSessionID = store.sessions[0].id
        let firing = try await fire(5, note: "deploy", on: target.id)
        let posted = try #require(notifier.reminders.first)
        #expect(posted.fired.id == firing.reminder.id)
        let content = BellNotifier.reminderContent(
            fired: posted.fired, projectID: nil, sessionTitle: posted.sessionTitle)
        #expect(content.categoryIdentifier == ReminderNotification.inAppCategory)
        #expect(content.title == "deploy")
        #expect(content.subtitle == "api")
        #expect(content.body.hasPrefix("Set at "))
        let payload = NotificationTapPayload(userInfo: content.userInfo)
        #expect(payload.sessionID == target.id)
        #expect(payload.reminderID == firing.reminder.id)
        #expect(payload.note == "deploy")
        #expect(payload.entryID == nil)
    }

    @Test func cancellingTheReminderRemovesTheScheduledRequest() throws {
        let session = store.addSession(title: "cancel")!
        _ = try #require(store.setReminder(.after(minutes: 15), forSessionID: session.id))
        #expect(notifier.scheduled.count == 1)
        store.cancelReminder(forSessionID: session.id)
        #expect(notifier.scheduled.isEmpty)
    }

    @Test func closingTheSessionRemovesTheScheduledRequest() throws {
        let doomed = store.addSession(title: "doomed")!
        let survivor = store.addSession(title: "survivor")!
        _ = try #require(store.setReminder(.after(minutes: 15), forSessionID: doomed.id))
        let kept = try #require(store.setReminder(.after(minutes: 20), forSessionID: survivor.id))
        store.removeSession(id: doomed.id)
        #expect(Array(notifier.scheduled.keys) == [ScheduledReminderNotification.identifier(for: kept.id)])
    }

    @Test func closingANonLastWindowRemovesItsScheduledRequests() throws {
        let extra = store.openWindowRuntime(for: WindowID())
        let session = extra.addSession(title: "extra")
        _ = try #require(store.setReminder(.after(minutes: 15), forSessionID: session.id))
        #expect(notifier.scheduled.count == 1)
        store.removeWindow(id: extra.id)
        #expect(notifier.scheduled.isEmpty)
    }

    @Test func closingTheLastWindowKeepsScheduledRequestsLikeAQuit() throws {
        let session = store.addSession(title: "last")!
        let reminder = try #require(store.setReminder(.after(minutes: 15), forSessionID: session.id))
        let before = notifier.scheduled
        #expect(store.windows.count == 1)
        store.terminateHandler = {}
        store.removeWindow(id: store.windows[0].id)
        #expect(store.reminderScheduler.pendingCount == 0)
        #expect(notifier.scheduled == before)
        #expect(notifier.scheduled[ScheduledReminderNotification.identifier(for: reminder.id)] != nil)
    }

    @Test func inAppFireRemovesTheScheduledRequestAndPostsOnce() async throws {
        let session = store.addSession(title: "fire")!
        let firing = try await fire(5, note: "due", on: session.id)
        #expect(notifier.scheduled.isEmpty)
        #expect(notifier.reminders.count == 1)
        #expect(notifier.postedIdentifiers == [ScheduledReminderNotification.identifier(for: firing.reminder.id)])
    }

    @Test func systemNotificationsOffSchedulesNothing() throws {
        testDefaults.defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let session = store.addSession(title: "off")!
        _ = try #require(store.setReminder(.after(minutes: 15), forSessionID: session.id))
        #expect(notifier.scheduled.isEmpty)
        #expect(store.remindersStillNotifyAfterQuit == false)
    }

    @Test func turningSystemNotificationsOffRemovesPendingRequests() throws {
        testDefaults.defaults.set(true, forKey: SettingsPreference.systemNotificationsKey)
        let session = store.addSession(title: "toggle")!
        _ = try #require(store.setReminder(.after(minutes: 15), forSessionID: session.id))
        #expect(notifier.scheduled.count == 1)
        testDefaults.defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        store.systemNotificationsSettingChanged()
        #expect(notifier.scheduled.isEmpty)
    }

    @Test func turningSystemNotificationsOnSchedulesPendingReminders() throws {
        testDefaults.defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let session = store.addSession(title: "toggle")!
        let reminder = try #require(store.setReminder(.after(minutes: 15), forSessionID: session.id))
        #expect(notifier.scheduled.isEmpty)
        testDefaults.defaults.set(true, forKey: SettingsPreference.systemNotificationsKey)
        store.systemNotificationsSettingChanged()
        #expect(Array(notifier.scheduled.keys) == [ScheduledReminderNotification.identifier(for: reminder.id)])
        #expect(store.remindersStillNotifyAfterQuit)
    }

    @Test func theManualUITestClockSchedulesNothing() throws {
        let spy = SpyReminderNotifier()
        let manual = AppStateStore(
            notifier: spy,
            preferences: testDefaults.defaults,
            reminderClock: ManualSchedulingClock(start: ReminderFixture.anchor),
            reminderCalendar: { ReminderFixture.calendar() }
        )
        let session = manual.addSession(title: "ui")!
        _ = try #require(manual.setReminder(.after(minutes: 15), forSessionID: session.id))
        #expect(spy.scheduled.isEmpty)
        #expect(manual.remindersStillNotifyAfterQuit == false)
    }

    @Test func tapOnUnknownReminderWithProjectIDOpensTheProject() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-0566-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let projectStore = AppStateStore(
            localFolders: .unhurried(),
            notifier: SpyReminderNotifier(),
            preferences: testDefaults.defaults,
            projectsFileURL: base.appendingPathComponent("projects.json")
        )
        let project = Project(name: "P", rootPath: base.path, layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab()]))))
        try projectStore.projectStore.upsert(project)
        let payload = NotificationTapPayload(reminderID: UUID(), projectID: project.id)
        #expect(projectStore.notificationTapRoute(for: payload) == .openProject(project.id))
        projectStore.handleNotificationTap(payload)
        await awaitTaskBounded(projectStore.projectOpenTask)
        #expect(projectStore.windows.flatMap(\.sessions).contains { $0.projectID == project.id })
    }

    @Test func tapOnUnknownReminderWithADeletedProjectOnlyActivates() {
        let before = store.windows.flatMap(\.sessions).map(\.id)
        let payload = NotificationTapPayload(reminderID: UUID(), projectID: UUID())
        #expect(store.notificationTapRoute(for: payload) == .activateOnly)
        store.handleNotificationTap(payload)
        #expect(store.windows.flatMap(\.sessions).map(\.id) == before)
    }

    @Test func tapOnUnknownReminderWithoutProjectIDOnlyActivates() {
        let before = store.windows.flatMap(\.sessions).map(\.id)
        let payload = NotificationTapPayload(reminderID: UUID())
        #expect(store.notificationTapRoute(for: payload) == .activateOnly)
        store.handleNotificationTap(payload)
        #expect(store.windows.flatMap(\.sessions).map(\.id) == before)
    }

    @Test func aLiveReminderIsReportedLiveUntilItFires() async throws {
        let session = store.addSession(title: "live")!
        let reminder = try #require(store.setReminder(.after(minutes: 5), forSessionID: session.id))
        #expect(store.isLiveReminder(id: reminder.id))
        #expect(store.isLiveReminder(id: UUID()) == false)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(5 * 60))
        _ = try #require(await recorder.next())
        #expect(store.isLiveReminder(id: reminder.id) == false)
    }

    @Test func aScheduledDeliveryAfterTheInAppFireIsSuppressed() async throws {
        let session = store.addSession(title: "race")!
        let firing = try await fire(5, note: "once", on: session.id)
        #expect(store.isLiveReminder(id: firing.reminder.id) == false)
        #expect(store.presentNotification(NotificationTapPayload(reminderID: firing.reminder.id)) == false)
        #expect(notifier.reminders.count == 1)
    }

    @Test func aScheduledDeliveryForAReminderNeverSeenThisLaunchIsPresented() async throws {
        let session = store.addSession(title: "orphan")!
        try await fire(5, on: session.id)
        #expect(store.presentNotification(NotificationTapPayload(reminderID: UUID())))
    }

    // MARK: - Remembered Tomorrow time

    private func seededStore(_ time: ReminderTime, defaults: TestDefaults) -> AppStateStore {
        SettingsPreference.storeReminderTomorrowTime(time, defaults: defaults.defaults)
        return AppStateStore(
            preferences: defaults.defaults,
            reminderClock: TestClock(now: ReminderFixture.anchor),
            reminderCalendar: { ReminderFixture.calendar() })
    }

    private func storedMinutes(_ store: AppStateStore) -> Int? {
        store.preferences.object(forKey: SettingsPreference.reminderTomorrowTimeKey) as? Int
    }

    @Test func aFreshStoreOffersTomorrowAtNine() {
        #expect(store.tomorrowReminderTime == .defaultTomorrow)
        #expect(store.tomorrowReminderSpec == .tomorrow(hour: 9, minute: 0))
    }

    @Test func aStoreSeedsTheRememberedTomorrowTimeFromPreferences() {
        let testDefaults = TestDefaults()
        let seeded = seededStore(ReminderTime(hour: 7, minute: 15), defaults: testDefaults)
        #expect(seeded.tomorrowReminderTime == ReminderTime(hour: 7, minute: 15))
        #expect(seeded.tomorrowReminderSpec == .tomorrow(hour: 7, minute: 15))
    }

    @Test func aPickedTimeTomorrowRemembersItsTime() throws {
        let session = store.sessions[0]
        _ = try #require(store.commitReminderBar(
            .set(.at(ReminderFixture.date(2026, 10, 15, 8, 30)), note: nil), forSessionID: session.id).reminder)
        #expect(store.tomorrowReminderTime == ReminderTime(hour: 8, minute: 30))
        #expect(storedMinutes(store) == 510)
    }

    @Test func aPickedTimeTodayRemembersNothing() throws {
        let testDefaults = TestDefaults()
        let seeded = seededStore(ReminderTime(hour: 7, minute: 15), defaults: testDefaults)
        _ = try #require(seeded.commitReminderBar(
            .set(.at(ReminderFixture.date(2026, 10, 14, 17, 30)), note: nil), forSessionID: seeded.sessions[0].id).reminder)
        _ = try #require(seeded.commitReminderBar(
            .set(.at(ReminderFixture.date(2026, 10, 17, 10, 0)), note: nil), forSessionID: seeded.sessions[0].id).reminder)
        #expect(seeded.tomorrowReminderTime == ReminderTime(hour: 7, minute: 15))
        #expect(storedMinutes(seeded) == 435)
    }

    @Test func presetAndCustomDurationRemindersDoNotChangeTheRememberedTime() throws {
        let testDefaults = TestDefaults()
        let seeded = seededStore(ReminderTime(hour: 7, minute: 15), defaults: testDefaults)
        let session = seeded.sessions[0]
        _ = try #require(seeded.setReminder(.after(minutes: 15), forSessionID: session.id))
        _ = try #require(seeded.commitReminderBar(.set(.after(minutes: 95), note: nil), forSessionID: session.id).reminder)
        _ = try #require(seeded.commitReminderBar(.set(.tomorrow(hour: 10, minute: 0), note: nil), forSessionID: session.id).reminder)
        _ = try #require(seeded.setReminder(.tomorrow(hour: 10, minute: 0), forSessionID: session.id))
        #expect(seeded.tomorrowReminderTime == ReminderTime(hour: 7, minute: 15))
        #expect(storedMinutes(seeded) == 435)
    }

    @Test func anOutOfBoundsBarCommitRemembersNothing() {
        let testDefaults = TestDefaults()
        let seeded = seededStore(ReminderTime(hour: 7, minute: 15), defaults: testDefaults)
        #expect(seeded.commitReminderBar(.set(.tomorrow(hour: 24, minute: 0), note: nil), forSessionID: seeded.sessions[0].id).reminder == nil)
        #expect(seeded.commitReminderBar(
            .set(.at(ReminderFixture.anchor.addingTimeInterval(30)), note: nil), forSessionID: seeded.sessions[0].id).reminder == nil)
        #expect(seeded.tomorrowReminderTime == ReminderTime(hour: 7, minute: 15))
        #expect(storedMinutes(seeded) == 435)
    }

    @Test func theTomorrowRowUsesTheRememberedTime() throws {
        let testDefaults = TestDefaults()
        let seeded = seededStore(ReminderTime(hour: 7, minute: 15), defaults: testDefaults)
        let session = seeded.sessions[0]
        let calendar = ReminderFixture.calendar()
        var model = ReminderBarModel(
            editing: nil, suggestion: nil, tomorrow: seeded.tomorrowReminderTime,
            now: ReminderFixture.anchor, calendar: calendar)
        let row = try #require(model.row(forCommandDigit: 5))
        #expect(row == .tomorrow(ReminderTime(hour: 7, minute: 15)))
        model.text = "standup"
        let made = model.commit(row: row, now: ReminderFixture.anchor, calendar: calendar)
        let commit = try #require(made)
        ReminderActions.commit(commit, session: session, store: seeded)
        let reminder = try #require(session.reminder)
        #expect(reminder.target == .wallClock(DateComponents(year: 2026, month: 10, day: 15, hour: 7, minute: 15)))
    }

    // MARK: - Fired Reminders list

    @Test func firedReminderRecordsNoBellFeedEntry() async throws {
        let target = store.addSession(title: "api-server")!
        store.selectedSessionID = store.sessions[0].id
        try await fire(15, note: "check the deploy", on: target.id)
        #expect(store.bellFeed.entries.isEmpty)
    }

    @Test func firedReminderDoesNotLightTheBell() async throws {
        let target = store.addSession(title: "api-server")!
        store.selectedSessionID = store.sessions[0].id
        target.unseenBellCount = 2
        try await fire(15, note: "check the deploy", on: target.id)
        #expect(store.bellFeed.unseenCount == 0)
        #expect(target.unseenBellCount == 2, "a Reminder is not a bell and leaves the bell counter alone")
    }

    @Test func firedReminderIsUnreadInTheFiredList() async throws {
        let target = store.addSession(title: "api-server")!
        store.selectedSessionID = store.sessions[0].id
        let firing = try await fire(15, note: "check the deploy", on: target.id)

        #expect(target.reminder == nil)
        let fired = try #require(store.firedReminders.items.first)
        #expect(store.firedReminders.items.count == 1)
        #expect(fired.id == firing.reminder.id)
        #expect(fired.sessionID == target.id)
        #expect(fired.windowID == store.windows[0].id.value)
        #expect(fired.note == "check the deploy")
        #expect(fired.createdAt == ReminderFixture.anchor)
        #expect(fired.dueAt == firing.dueDate)
        #expect(fired.firedAt == clock.now)
        #expect(fired.seen == false)
        #expect(store.firedReminders.unseenCount == 1)
        #expect(store.firedReminders.unseenSessionIDs == [target.id])
        #expect(notifier.reminders == [.init(fired: fired, sessionTitle: "api-server")])
        #expect(notifier.bells.isEmpty)
    }

    @Test func aSecondFiringOnTheSameSessionReplacesTheFiredItem() async throws {
        let target = store.addSession(title: "twice")!
        let first = try await fire(5, note: "first", on: target.id)
        let second = try await fire(5, note: "second", on: target.id)
        #expect(store.firedReminders.items.map(\.id) == [second.reminder.id])
        #expect(!store.firedReminders.items.contains { $0.id == first.reminder.id })
        #expect(store.firedReminders.items.first?.note == "second")
    }

    @Test func visitingTheSessionRemovesItsFiredReminder() async throws {
        let target = store.addSession(title: "visit")!
        let other = store.addSession(title: "other")!
        store.selectedSessionID = store.sessions[0].id
        try await fire(5, on: target.id)
        try await fire(5, on: other.id)

        store.windows[0].selectedSessionID = target.id
        store.windows[0].visitFocusedTab()

        #expect(store.firedReminders.items.map(\.sessionID) == [other.id])
        #expect(store.firedReminders.items.first?.seen == false)
    }

    @Test func fallbackSelectionMarksTheFiredReminderRead() async throws {
        // Only while the user is looking: Batty active, its Window in use.
        store.isBattyActiveProvider = { true }
        store.keyWindowProvider = { nil }
        let fixture = sessionWithNonDefaultFocus(title: "later")
        let other = store.addSession(title: "other")!
        store.selectedSessionID = store.sessions[0].id
        try await fire(5, on: fixture.session.id)
        try await fire(5, on: other.id)
        #expect(store.firedReminders.unseenCount == 2)

        // A passive selection, as when closing the selected Session falls
        // back onto this one: selection effects run, but no visit.
        store.windows[0].selectedSessionID = fixture.session.id

        let byID = Dictionary(uniqueKeysWithValues: store.firedReminders.items.map { ($0.sessionID, $0.seen) })
        #expect(byID[fixture.session.id] == true, "read, and still in the list")
        #expect(byID[other.id] == false, "only the selected Session's Reminder is acknowledged")
        #expect(store.firedReminders.unseenSessionIDs == [other.id])
    }

    @Test func remindAgainRemovesTheFiredReminderAndSetsAPendingOne() async throws {
        try await remindAgainFromTheBanner(15)
    }

    @Test func remindAgainFromTheListRemovesTheFiredReminderAndSetsAPendingOne() async throws {
        let target = store.addSession(title: "again")!
        let other = store.addSession(title: "other")!
        store.selectedSessionID = store.sessions[0].id
        let firing = try await fire(5, note: "check the deploy", on: target.id)
        try await fire(5, on: other.id)
        let selectedBefore = store.selectedSessionID

        store.remindFiredReminderAgain(id: firing.reminder.id, minutes: 15)

        let again = try #require(target.reminder)
        #expect(again.id != firing.reminder.id)
        #expect(again.note == "check the deploy")
        #expect(again.target == .instant(clock.now.addingTimeInterval(15 * 60)))
        #expect(store.firedReminders.items.map(\.sessionID) == [other.id])
        #expect(store.selectedSessionID == selectedBefore, "Remind Again does not jump")
    }

    @Test func remindAgainIgnoredForANewerPendingReminderMarksItRead() async throws {
        let session = store.addSession(title: "api")!
        store.selectedSessionID = store.sessions[0].id
        let firing = try await fire(5, note: "check the deploy", on: session.id)
        let newer = try #require(store.setReminder(.after(minutes: 60), note: "review PR 412", forSessionID: session.id))
        store.handleNotificationTap(NotificationTapPayload(
            reminderID: firing.reminder.id,
            sessionID: session.id,
            note: "check the deploy",
            action: .remindAgain(minutes: 15)))
        #expect(session.reminder == newer)
        #expect(session.reminder?.note == "review PR 412")
        #expect(store.reminderScheduler.pendingCount == 1)
        #expect(Array(notifier.scheduled.keys) == [ScheduledReminderNotification.identifier(for: newer.id)])
        #expect(store.firedReminders.items.map(\.id) == [firing.reminder.id])
        #expect(store.firedReminders.items.first?.seen == true)
    }

    @Test func doneRemovesOnlyThatFiredReminder() async throws {
        let a = store.addSession(title: "a")!
        let b = store.addSession(title: "b")!
        store.selectedSessionID = store.sessions[0].id
        let firingA = try await fire(5, on: a.id)
        try await fire(5, on: b.id)
        let pending = try #require(store.setReminder(.after(minutes: 30), forSessionID: a.id))

        store.markFiredReminderDone(id: firingA.reminder.id)

        #expect(store.firedReminders.items.map(\.sessionID) == [b.id])
        #expect(a.reminder == pending, "Done leaves the pending Reminder alone")
    }

    @Test func markAllRemindersReadKeepsEveryItem() async throws {
        let a = store.addSession(title: "a")!
        let b = store.addSession(title: "b")!
        store.selectedSessionID = store.sessions[0].id
        try await fire(5, on: a.id)
        try await fire(5, on: b.id)

        store.markAllRemindersRead()

        #expect(store.firedReminders.items.count == 2)
        #expect(store.firedReminders.items.allSatisfy { $0.seen })
        #expect(store.firedReminders.unseenCount == 0)
        #expect(store.firedReminders.unseenSessionIDs.isEmpty)
    }

    @Test func markAllBellsReadLeavesFiredRemindersUnread() async throws {
        let target = store.addSession(title: "counted")!
        store.selectedSessionID = store.sessions[0].id
        target.unseenBellCount = 3
        try await fire(5, on: target.id)

        store.markAllBellsSeen()

        #expect(store.firedReminders.unseenCount == 1)
        #expect(store.firedReminders.items.first?.seen == false)
        #expect(target.unseenBellCount == 0, "a bell count goes even with no row behind it")
    }

    @Test func clearReadRemindersRemovesOnlyReadItemsAndNoPending() async throws {
        let a = store.addSession(title: "a")!
        let b = store.addSession(title: "b")!
        store.selectedSessionID = store.sessions[0].id
        try await fire(5, on: a.id)
        try await fire(5, on: b.id)
        _ = store.firedReminders.markSeen(sessionID: a.id)
        let pending = try #require(store.setReminder(.after(minutes: 30), forSessionID: a.id))

        store.clearReadReminders()

        #expect(store.firedReminders.items.map(\.sessionID) == [b.id])
        #expect(a.reminder == pending)
        #expect(store.reminderScheduler.pendingCount == 1)
    }

    @Test func clearReadRemindersLeavesTheBellFeedAlone() async throws {
        let target = store.addSession(title: "bells")!
        store.selectedSessionID = store.sessions[0].id
        store.recordCLINotification(tabID: target.focusedPaneAnyKind.activeTabID, title: "Done", body: nil, playSound: false)
        store.markAllBellsSeen()
        #expect(store.bellFeed.readCount == 1)
        try await fire(5, on: target.id)
        store.markAllRemindersRead()

        store.clearReadReminders()

        #expect(store.firedReminders.items.isEmpty)
        #expect(store.bellFeed.entries.count == 1, "the read bell row stays")
        #expect(store.bellFeed.readCount == 1)
    }

    @Test func closingTheSessionRemovesItsFiredReminder() async throws {
        let doomed = store.addSession(title: "closing")!
        let keeper = store.addSession(title: "keeper")!
        try await fire(5, note: "mine", on: doomed.id)
        try await fire(5, note: "theirs", on: keeper.id)

        store.removeSession(id: doomed.id)

        #expect(store.firedReminders.items.map(\.note) == ["theirs"])
    }

    @Test func closingTheWindowRemovesItsFiredReminders() async throws {
        let extra = store.openWindowRuntime(for: WindowID())
        let fired = extra.addSession(title: "fired")
        let pending = extra.addSession(title: "pending")
        let keeper = store.sessions[0]
        try await fire(5, note: "gone with the window", on: fired.id)
        try await fire(5, note: "stays", on: keeper.id)
        _ = try #require(store.setReminder(.after(minutes: 10), forSessionID: pending.id))
        #expect(await clock.waitForSleepers(1))
        #expect(store.firedReminders.items.count == 2)

        store.removeWindow(id: extra.id)

        #expect(store.reminderScheduler.pendingCount == 0)
        #expect(clock.pendingCount == 0)
        #expect(store.firedReminders.items.map(\.note) == ["stays"], "a closed Window's fired Reminders must not linger")
    }

    @Test func reminderTapRoutesToTheSessionAndKeepsItsFocusedPane() async throws {
        let fixture = sessionWithNonDefaultFocus(title: "build")
        store.selectedSessionID = store.sessions[0].id
        let firing = try await fire(5, note: "back to it", on: fixture.session.id)

        // The user moves focus after the Reminder fired.
        fixture.session.tree.focusedPaneID = fixture.firstPane.id
        let firstTabID = fixture.firstPane.activeTabID

        let payload = NotificationTapPayload(reminderID: firing.reminder.id, sessionID: fixture.session.id, note: "back to it")
        #expect(store.notificationTapRoute(for: payload) == .openReminderSession(fixture.session.id))
        store.handleNotificationTap(payload)

        #expect(store.selectedSessionID == fixture.session.id)
        #expect(fixture.session.tree.focusedPaneID == fixture.firstPane.id, "the tap must not move to the Pane focused at fire time")
        #expect(fixture.firstPane.activeTabID == firstTabID)
        #expect(fixture.secondPane.activeTabID == fixture.secondTab.id)
        #expect(store.firedReminders.items.isEmpty, "the tap is a visit, which removes the fired Reminder")
    }

    @Test func reminderTapForAGoneSessionOpensTheProjectOrActivates() async throws {
        let doomed = store.addSession(title: "doomed")!
        let firing = try await fire(5, on: doomed.id)
        store.removeSession(id: doomed.id)
        let before = store.windows.flatMap(\.sessions).map(\.id)

        let payload = NotificationTapPayload(reminderID: firing.reminder.id, sessionID: doomed.id)
        #expect(store.notificationTapRoute(for: payload) == .activateOnly)
        store.handleNotificationTap(payload)
        #expect(store.windows.flatMap(\.sessions).map(\.id) == before)

        let withGoneProject = NotificationTapPayload(reminderID: firing.reminder.id, projectID: UUID(), sessionID: doomed.id)
        #expect(store.notificationTapRoute(for: withGoneProject) == .activateOnly)

        let base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-0639-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let projectStore = AppStateStore(
            notifier: SpyReminderNotifier(),
            preferences: testDefaults.defaults,
            projectsFileURL: base.appendingPathComponent("projects.json")
        )
        let project = Project(name: "P", rootPath: base.path, layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab()]))))
        try projectStore.projectStore.upsert(project)
        let withProject = NotificationTapPayload(reminderID: firing.reminder.id, projectID: project.id, sessionID: doomed.id)
        #expect(projectStore.notificationTapRoute(for: withProject) == .openProject(project.id))
    }

    private func remindAgainFromTheBanner(_ minutes: Int) async throws {
        let target = store.addSession(title: "again")!
        store.selectedSessionID = store.sessions[0].id
        let firing = try await fire(5, note: "check the deploy", on: target.id)
        let selectedBefore = store.selectedSessionID
        store.handleNotificationTap(NotificationTapPayload(
            reminderID: firing.reminder.id,
            sessionID: target.id,
            note: "check the deploy",
            action: .remindAgain(minutes: minutes)))
        let again = try #require(target.reminder)
        #expect(again.id != firing.reminder.id)
        #expect(again.note == "check the deploy")
        #expect(again.target == .instant(clock.now.addingTimeInterval(TimeInterval(minutes) * 60)))
        #expect(store.firedReminders.items.isEmpty, "the new pending Reminder replaces the fired one")
        #expect(store.bellFeed.entries.isEmpty)
        #expect(store.selectedSessionID == selectedBefore, "Remind Again does not jump")
    }

    @Test func tapOnABellNotificationWhoseTabClosedOnlyActivates() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        store.isBattyActiveProvider = { false }
        let selected = store.sessions[0]
        let background = try #require(store.addSession(title: "Background"))
        store.selectedSessionID = selected.id
        let pane = background.tree.allPanes[0]
        let closing = pane.addTab()
        pane.activeTabID = pane.tabs[0].id
        store.ringBell(in: closing)
        let entryID = try #require(store.bellFeed.entries.first { $0.tabID == closing.id }?.id)
        let kept = store.seedBellRow(tabID: pane.tabs[0].id)
        store.closeTab(id: closing.id)
        let payload = NotificationTapPayload(entryID: entryID)

        #expect(store.notificationTapRoute(for: payload) == .activateOnly)
        store.handleNotificationTap(payload)
        #expect(store.selectedSessionID == selected.id)
        #expect(store.bellFeed.entries.map(\.id) == [kept.id])
        #expect(store.bellFeed.entries.first?.seen == false)
    }
}
