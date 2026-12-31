// RemindersViewTests.swift

@testable import BattyHostTestSupport
import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// The real Reminders list and Quick Reminder bar, hosted in a window that is
/// never shown: what they show at first and what their buttons do. Texts are
/// told apart by their number of characters.
@MainActor
struct RemindersViewTests {
    private static let markAllRead = "Mark All Read"
    private static let clearRead = "Clear Read"
    private static let again = "Remind Again in 15 Minutes"
    private static let listTop: CGFloat = 32

    private let testDefaults = TestDefaults()
    private let store: AppStateStore
    private var window: WindowRuntime { store.windows[0] }

    init() {
        store = AppStateStore(
            preferences: testDefaults.defaults, reminderClock: TestClock(now: ReminderFixture.anchor),
            reminderCalendar: { ReminderFixture.calendar() })
    }

    @discardableResult
    private func addFired(on session: SessionRuntime, note: String) -> FiredReminder {
        let anchor = ReminderFixture.anchor
        let fired = FiredReminder(
            id: UUID(), sessionID: session.id, windowID: window.id.value, note: note, createdAt: anchor, dueAt: anchor, firedAt: anchor)
        store.firedReminders.record(fired)
        return fired
    }

    private final class Dismissals { var count = 0 }

    private func withList(_ body: @MainActor (HeaderSnapshot, Dismissals) async throws -> Void) async throws {
        let dismissals = Dismissals()
        let list = HeaderSnapshot(
            RemindersView(store: store, windowRuntime: window, onDismiss: { dismissals.count += 1 }), size: CGSize(width: 360, height: 420))
        defer { list.probe.tearDown() }
        await list.probe.settleConverged()
        try await body(list, dismissals)
    }

    // MARK: - The list

    @Test func openingTheListMarksNothingRead() async throws {
        addFired(on: store.sessions[0], note: "due")
        try await withList { list, _ in
            await list.wait { list.text(Self.markAllRead, below: Self.listTop) != nil }
            #expect(list.text(Self.clearRead) == nil)
            #expect(store.firedReminders.unseenCount == 1)
        }
    }

    @Test func markAllReadThenClearReadLeavesUpcoming() async throws {
        let later = try #require(store.addSession(title: "Later"))
        addFired(on: store.sessions[0], note: "due")
        let pending = try #require(store.setReminder(.after(minutes: 60), note: "later today", forSessionID: later.id))
        try await withList { list, _ in
            try await list.press(Self.markAllRead, below: Self.listTop)
            #expect(store.firedReminders.items.map(\.seen) == [true])
            await list.wait { list.text(Self.markAllRead, below: Self.listTop) == nil }

            try await list.press(Self.clearRead)
            #expect(store.firedReminders.items.isEmpty)
            await list.wait { list.text("later today") != nil }
            #expect(later.reminder == pending)
        }
    }

    @Test func remindAgainOnADueRowSetsFifteenMinutes() async throws {
        let session = store.sessions[0]
        addFired(on: session, note: "check the build")
        try await withList { list, dismissals in
            try await list.press(Self.again)
            #expect(session.reminder?.target == .instant(ReminderFixture.anchor.addingTimeInterval(15 * 60)))
            #expect(session.reminder?.note == "check the build")
            #expect(store.firedReminders.items.isEmpty)
            await list.wait { list.text(Self.again) == nil && list.text("check the build") != nil }
            #expect(dismissals.count == 0)
        }
    }

    /// The only row is selected, so its two buttons show: Edit, then Cancel.
    private func upcomingButtons(_ list: HeaderSnapshot) async throws -> (edit: NSControl, cancel: NSControl) {
        func buttons() -> [HeaderSnapshot.ControlItem] { list.buttons.filter { $0.frame.minY > Self.listTop } }
        await list.wait { buttons().count == 2 }
        let row = buttons()
        try #require(row.count == 2, "\(list.buttons)")
        return (row[0].control, row[1].control)
    }

    @Test func editOnAnUpcomingRowOpensTheBarForItsSession() async throws {
        let edited = store.sessions[0]
        let selected = try #require(store.addSession(title: "Selected"))
        store.selectedSessionID = selected.id
        let pending = try #require(store.setReminder(.after(minutes: 5), note: "check CI", forSessionID: edited.id))
        try await withList { list, dismissals in
            await list.press(try await upcomingButtons(list).edit)
            #expect(dismissals.count == 1)
            #expect(window.reminderBarSessionID == edited.id)
            #expect(store.selectedSessionID == selected.id)
            #expect(edited.reminder == pending)
        }
    }

    @Test func cancelOnAnUpcomingRowRemovesIt() async throws {
        let session = store.sessions[0]
        try #require(store.setReminder(.after(minutes: 5), note: "cancel me", forSessionID: session.id) != nil)
        try await withList { list, dismissals in
            await list.press(try await upcomingButtons(list).cancel)
            #expect(session.reminder == nil)
            await list.wait { list.text("No Reminders") != nil }
            #expect(dismissals.count == 0)
        }
    }

    // MARK: - The bar

    /// Types into the bar on a pending Reminder and returns how often it closed.
    private func typeInBar(_ keys: [(String, UInt16)]) throws -> Int {
        let sheet = SessionPickerViewFixtures.KeyWindow(
            contentRect: CGRect(x: 0, y: 0, width: 560, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        var closed = 0
        let content = NSHostingView(rootView: ReminderBarSheetHost(store: store, session: store.sessions[0], onClose: { closed += 1 }))
        sheet.contentView = content
        content.layoutSubtreeIfNeeded()
        let field = try #require(SessionPickerViewFixtures.textField(in: content))
        #expect(sheet.makeFirstResponder(field))
        for (key, code) in keys {
            sheet.sendEvent(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: sheet.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)))
        }
        sheet.contentView = nil
        return closed
    }

    @Test func returnInTheBarOfAPendingReminderChangesOnlyItsText() throws {
        let session = store.sessions[0]
        let before = try #require(store.setReminder(.after(minutes: 5), note: "a", forSessionID: session.id))
        #expect(try typeInBar([("b", 11), ("\r", 36)]) == 1)
        #expect(session.reminder?.id == before.id)
        #expect(session.reminder?.target == before.target)
        #expect(session.reminder?.note == "b", "the text is selected at first")
    }

    /// Up from Keep, the first row, goes to the last.
    @Test func theLastRowOfTheBarRemovesTheReminder() throws {
        let session = store.sessions[0]
        try #require(store.setReminder(.after(minutes: 5), note: "a", forSessionID: session.id) != nil)
        let up = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        #expect(try typeInBar([(up, 126), ("\r", 36)]) == 1)
        #expect(session.reminder == nil)
    }

    @Test func thePickerPutsSetRightOfBack() async throws {
        let bar = HeaderSnapshot(
            ReminderBarSheetHost(store: store, session: store.sessions[0], onClose: {}), size: CGSize(width: 560, height: 460))
        defer { bar.probe.tearDown() }
        await bar.probe.settleConverged()
        let commandSix = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: bar.probe.window.windowNumber,
            context: nil, characters: "6", charactersIgnoringModifiers: "6", isARepeat: false, keyCode: 22))
        #expect(bar.probe.root.performKeyEquivalent(with: commandSix))
        await bar.wait { bar.text("Back") != nil && bar.text("Set") != nil }
        let set = try #require(bar.text("Set"), "\(bar.texts)")
        let back = try #require(bar.text("Back"), "\(bar.texts)")
        #expect(back.frame.maxX < set.frame.minX, "Set \(set), Back \(back)")
    }
}
