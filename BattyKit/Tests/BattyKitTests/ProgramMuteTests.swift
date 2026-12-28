// ProgramMuteTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import Foundation
import GatewayProtocol
import Testing

/// `session.mute` and `session.unmute` from a program in a remote terminal.
@MainActor
struct ProgramMuteTests {
    private let f = ProgramChangeFixture()
    private let tab: TabRuntime
    private let mine: SessionRuntime
    private let other: SessionRuntime
    private let store: AppStateStore

    init() {
        tab = f.remoteTab()
        mine = f.session([f.localTab(), tab])
        other = f.session([f.localTab()], title: "Other")
        store = f.store([other, mine], notifies: true)
        store.windows[0].selectedSessionID = other.id
    }

    @Test func mutesTheRequestingSessionOnly() throws {
        _ = try f.answer(.sessionMute, [:], from: tab, to: store)
        #expect(mine.notificationsMuted && !other.notificationsMuted)
        #expect(f.answers.map(\.result) == [.object(["sessionID": .string(mine.id.uuidString), "muted": .bool(true), "changed": .bool(true)])])
        let foreign = try f.answer(.sessionMute, ["session": .string(other.id.uuidString)], from: tab, to: store)
        #expect(foreign.status == .invalid && foreign.field == "session")
        #expect(!other.notificationsMuted)
    }

    @Test func alreadyMutedChangesNothing() throws {
        #expect(try f.answer(.sessionUnmute, [:], from: tab, to: store).result(as: ChannelMuteEdit.self)
            == ChannelMuteEdit(sessionID: mine.id, muted: false, changed: false))
        mine.notificationsMuted = true
        #expect(try f.answer(.sessionMute, [:], from: tab, to: store).result(as: ChannelMuteEdit.self)
            == ChannelMuteEdit(sessionID: mine.id, muted: true, changed: false))
        #expect(mine.notificationsMuted)
    }

    @Test func unmutesTheRequestingSessionOnly() throws {
        mine.notificationsMuted = true
        other.notificationsMuted = true
        let answer = try f.answer(.sessionUnmute, [:], from: tab, to: store)
        #expect(answer.result(as: ChannelMuteEdit.self) == ChannelMuteEdit(sessionID: mine.id, muted: false, changed: true))
        #expect(!mine.notificationsMuted && other.notificationsMuted)
    }

    @Test func aMutedSessionStillShowsRequests() throws {
        store.windows[0].selectedSessionID = mine.id
        mine.tree.allPanes[0].activeTabID = tab.id
        mine.notificationsMuted = true
        store.programChangePreparer = ProgramChangeFixture.renaming(store)
        try f.send(.projectCreate, ProgramChangeFixture.asking(), from: tab, to: store)
        #expect(try f.offers(tab).offer != nil)
        #expect(tab.remote?.notice != nil)
    }

    @Test func aMutedSessionStillFiresReminders() throws {
        mine.notificationsMuted = true
        _ = try f.answer(.sessionRemind, ["text": .string("check the build"), "in": .string("30m")], from: tab, to: store)
        let reminder = try #require(mine.reminder)
        store.fireReminder(ReminderFiring(sessionID: mine.id, reminder: reminder, dueDate: ReminderFixture.anchor.addingTimeInterval(1800)))
        #expect(f.notifier.reminders.map(\.fired.note) == ["check the build"])
    }
}
