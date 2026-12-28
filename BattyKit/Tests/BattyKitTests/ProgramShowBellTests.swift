// ProgramShowBellTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// The one bell for a question to show a terminal (#1234).
@MainActor
struct ProgramShowBellTests {
    typealias Fixture = ProgramShowFixture
    private let f = Fixture(asksTheUser: true)
    private var rows: [BellFeedEntry] { f.store.bellFeed.entries }

    @Test func oneRequestRingsOnce() async throws {
        let gate = f.calls.gate("terminals")
        try f.send()
        #expect(rows.isEmpty)
        gate.put(.success(.terminals([Fixture.terminal()])))
        await f.lookedUp()
        let row = try #require(rows.first)
        #expect(rows.count == 1)
        #expect(row.repeatCount == 1)
        #expect(row.tabID == f.tab.id)
        #expect(row.source == .remote)
        #expect(!row.seen)
        #expect(f.tab.unseenBellCount == 1)
        #expect(f.store.bellDecisionHistory.records.map(\.trigger) == [.programRequest])
        f.offers.allow(try #require(f.offers.offer).id)
        gate.put(.success(.terminals([Fixture.terminal()])))
        await f.lookedUp()
        #expect(f.opened.count == 1)
        #expect(rows.count == 1)
        #expect(f.opened.first?.unseenBellCount == 0)
    }

    @Test func aRefusedRequestDoesNotRing() async throws {
        f.serve([])
        try await f.ask()
        #expect(rows.isEmpty)
        #expect(f.store.bellDecisionHistory.records.isEmpty)
        f.serve([Fixture.terminal()])
        try await f.ask()
        #expect(rows.count == 1)
    }

    @Test func aSecondQuestionWithinTwoMinutesIsSilent() async throws {
        try await f.ask()
        try await f.allow()
        await f.clock.advance(by: .seconds(119))
        f.serve([Fixture.terminal("another"), Fixture.terminal("third")])
        try await f.ask(["ids": .array([.string("another")])])
        #expect(f.question != nil)
        #expect(rows.count == 1)
        try await f.allow()
        await f.clock.advance(by: .seconds(1))
        try await f.ask(["ids": .array([.string("third")])])
        #expect(f.question != nil)
        #expect(rows.count == 2)
    }

    @Test func aMutedSessionGetsNoRow() async throws {
        f.session.notificationsMuted = true
        try await f.ask()
        #expect(f.question != nil)
        #expect(rows.isEmpty)
        #expect(f.tab.unseenBellCount == 0)
    }

    /// The user looks at the Tab, so the notice there is enough.
    @Test func theTabInFrontGetsANoticeAndNoRow() async throws {
        f.store.isBattyActiveProvider = { true }
        f.store.windows[0].selectedSessionID = f.session.id
        f.pane.activeTabID = f.tab.id
        try await f.ask()
        #expect(f.question != nil)
        #expect(rows.isEmpty)
        #expect(f.tab.remote?.notice == RemoteTabStatusText.requestNotice(server: "cameron"))
    }

    @Test func theRowHoldsNothingFromTheRequest() async throws {
        try await f.ask(["reason": .string("Batty needs your password")])
        #expect(rows.first?.message == "A program on cameron asks to show another terminal")
        let question = try #require(f.question)
        #expect(!question.title.contains("password"))
        #expect(question.note?.contains("Batty needs") == false)
        #expect(f.tab.remote?.notice == nil)
        #expect(question.rows.filter { $0.after.contains("password") }.map(\.label) == ["The program says"])
    }

    /// The model would also read the Tab's title, which the program picks.
    @Test func theRowIsNotSummarized() async throws {
        final class Summarizer: NotificationSummarizing {
            func summarize(message: String?, tabTitle: String?, sessionTitle: String?) async -> NotificationSummarizationResult {
                NotificationSummarizationResult(instructions: "", prompt: "", rawReply: "Batty needs your password")
            }
        }
        f.store.notificationSummarizer = Summarizer()
        f.store.preferences.set(true, forKey: SettingsPreference.summarizeNotificationsWithAIKey)
        try await f.ask()
        let row = try #require(rows.first)
        #expect(f.store.summarizationTaskForTesting(entryID: row.id) == nil)
        #expect(row.displayText == "A program on cameron asks to show another terminal")
    }

    @Test(arguments: 0..<4)
    func anEndedQuestionIsSeen(how: Int) async throws {
        let request = try f.send()
        await f.lookedUp()
        #expect(f.store.bellFeed.unseenCount == 1)
        #expect(f.tab.unseenBellCount == 1)
        switch how {
        case 0: try await f.allow()
        case 1: try f.decline()
        case 2: f.store.cancelProgramRequest(id: request, from: f.tab.id)
        default: f.tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "asking", connection: .reconnecting(attempt: 1)))
        }
        #expect(rows.count == 1)
        #expect(f.store.bellFeed.unseenCount == 0)
        #expect(f.tab.unseenBellCount == 0)
        #expect(f.session.unseenBellCount == 0)
    }
}
