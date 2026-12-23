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
        try f.send(.sessionMute, [:], from: tab, to: store)
        #expect(!mine.notificationsMuted)
        try f.allow(tab)
        #expect(mine.notificationsMuted && !other.notificationsMuted)
        #expect(f.answers.map(\.result) == [.object(["sessionID": .string(mine.id.uuidString), "muted": .bool(true), "changed": .bool(true)])])
        let foreign = try f.answer(.sessionMute, ["session": .string(other.id.uuidString)], from: tab, to: store)
        #expect(foreign.status == .invalid && foreign.field == "session")
        #expect(!other.notificationsMuted)
    }

    @Test func theQuestionSaysWhatStops() throws {
        try f.send(.sessionMute, [:], from: tab, to: store)
        let question = try #require(try f.question(tab))
        #expect(question.title == "A program on cameron wants to mute this Session")
        #expect(question.rows == [.init(label: "Notifications", before: "On", after: "Muted")])
        #expect(question.note == "Bells and notifications from every Tab in this Session will stop, including agents that need you. Batty doesn't show that a Session is muted. To undo this, right-click the Session and choose Unmute Notifications.")
    }

    @Test func dontAllowMutesNothing() throws {
        try f.send(.sessionMute, [:], from: tab, to: store)
        let offers = try f.offers(tab)
        offers.decline(try #require(offers.offer).id)
        #expect(!mine.notificationsMuted && f.answers.map(\.status) == [.declined])
    }

    @Test func alreadyMutedIsNotAsked() throws {
        #expect(try f.answer(.sessionUnmute, [:], from: tab, to: store).result(as: ChannelMuteEdit.self)
            == ChannelMuteEdit(sessionID: mine.id, muted: false, changed: false))
        mine.notificationsMuted = true
        #expect(try f.answer(.sessionMute, [:], from: tab, to: store).result(as: ChannelMuteEdit.self)
            == ChannelMuteEdit(sessionID: mine.id, muted: true, changed: false))
        #expect(mine.notificationsMuted)
    }

    @Test func unmuteAsks() throws {
        mine.notificationsMuted = true
        other.notificationsMuted = true
        try f.send(.sessionUnmute, [:], from: tab, to: store)
        let question = try #require(try f.question(tab))
        #expect(question.title == "A program on cameron wants to unmute this Session")
        #expect(question.rows == [.init(label: "Notifications", before: "Muted", after: "On")])
        #expect(question.note == nil)
        #expect(mine.notificationsMuted)
        try f.allow(tab)
        #expect(!mine.notificationsMuted && other.notificationsMuted)
    }

    @Test func aMutedSessionStillShowsRequests() throws {
        store.windows[0].selectedSessionID = mine.id
        mine.tree.allPanes[0].activeTabID = tab.id
        mine.notificationsMuted = true
        try f.send(.sessionRename, ["name": .string("Help Desk")], from: tab, to: store)
        #expect(try f.offers(tab).offer != nil)
        #expect(tab.remote?.notice != nil)
    }

    @Test func aMutedSessionStillFiresReminders() throws {
        mine.notificationsMuted = true
        try f.send(.sessionRemind, ["text": .string("check the build"), "in": .string("30m")], from: tab, to: store)
        try f.allow(tab)
        let reminder = try #require(mine.reminder)
        store.fireReminder(ReminderFiring(sessionID: mine.id, reminder: reminder, dueDate: ReminderFixture.anchor.addingTimeInterval(1800)))
        #expect(f.notifier.reminders.map(\.fired.note) == ["check the build"])
    }
}
