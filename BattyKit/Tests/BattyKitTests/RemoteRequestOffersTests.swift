// RemoteRequestOffersTests.swift

import BattyChannelCore
@testable import BattyKit
import Foundation
import Testing

@MainActor
struct RemoteRequestOffersTests {
    /// Stands in for the Session a request changes, and for the Project Editor.
    @MainActor
    private final class Target {
        var name = "Client work"
        var newName = "Help Desk"
        var canPrepare = true
        var fails = false
        var performed = 0
        var ended = 0
        var replies: [String] = []
        /// Set while a Review… is open.
        var finishEditing: (@MainActor (RemoteRequestOutcome) -> Void)?
        let sessionID = UUID()

        func prepare(_ action: RemoteRequestQuestion.Action) -> PreparedProgramChange? {
            guard canPrepare else { return nil }
            let newName = newName
            return PreparedProgramChange(
                question: RemoteRequestQuestion(sessionID: sessionID, title: "A program on cameron wants to change this Session",
                                                rows: [.init(label: "Name", before: name, after: newName)], note: note, action: action),
                perform: { finish in
                    self.performed += 1
                    if action == .review {
                        self.finishEditing = finish
                    } else if self.fails {
                        finish(.failed(nil))
                    } else {
                        self.name = newName
                        finish(.ok(nil, message: nil))
                    }
                })
        }

        /// What Allow finds. `isDone`: the user made the change by hand meanwhile.
        var isDone = false
        var goneReason: String?
        var note: String?
        var reasons: [String] = []

        func again(_ action: RemoteRequestQuestion.Action) -> RemoteRequestPreparation {
            if isDone { return .done(.object(["changed": .bool(false)])) }
            return prepare(action).map { .change($0) } ?? .gone(goneReason)
        }

        var results: [ChannelJSON?] = []

        func record(_ reply: RemoteRequestReply) {
            if case .outcome(.ok(let result, _)) = reply { results.append(result) }
            if case .outcome(.failed(let why?)) = reply { reasons.append(why) }
            let text = switch reply {
            case .outcome(.ok): "ok"
            case .outcome(.failed): "failed"
            case .outcome(.declined): "declined"
            case .waiting: "waiting"
            case .busy: "busy"
            case .off: "off"
            }
            replies.append(text)
        }
    }

    private let clock = TestClock()
    private let offers: RemoteRequestOffers
    private let target = Target()

    init() {
        offers = RemoteRequestOffers(clock: clock)
    }

    @discardableResult
    private func ask(_ requestID: UUID = UUID(), action: RemoteRequestQuestion.Action = .allow, requester: String? = "claude") throws -> UUID? {
        let target = target
        offers.ask(requestID: requestID, serverName: "cameron", requester: requester, change: try #require(target.prepare(action)),
                   prepare: { target.again(action) }, onEnd: { target.ended += 1 }, answer: { target.record($0) })
        return offers.offer?.id
    }

    private func pass100Seconds() async {
        let task = offers.answerTask
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(99)) == 0)
        #expect(target.replies.isEmpty)
        #expect(await clock.advance(by: .seconds(1)) == 1)
        await task?.value
    }

    private func expectEnded(_ replies: [String], performed: Int, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(target.replies == replies, sourceLocation: sourceLocation)
        #expect(target.performed == performed, sourceLocation: sourceLocation)
        #expect(offers.offer == nil, sourceLocation: sourceLocation)
        #expect(!offers.isQuestionOpen, sourceLocation: sourceLocation)
        #expect(target.ended == 1, sourceLocation: sourceLocation)
        #expect(clock.pendingCount == 0, sourceLocation: sourceLocation)
    }

    // MARK: Answers

    @Test func allowPerformsOnceAndAnswersOK() throws {
        let id = try #require(try ask())
        offers.openQuestion()
        offers.allow(id)
        offers.allow(id)
        #expect(target.name == "Help Desk")
        expectEnded(["ok"], performed: 1)
    }

    @Test func aFailedChangeAnswersFailed() throws {
        target.fails = true
        offers.allow(try #require(try ask()))
        #expect(target.name == "Client work")
        expectEnded(["failed"], performed: 1)
    }

    @Test func aChangeThatCanNoLongerBePreparedAnswersFailed() throws {
        let id = try #require(try ask())
        target.canPrepare = false
        offers.allow(id)
        expectEnded(["failed"], performed: 0)
    }

    @Test func aFailureCanSayWhy() throws {
        let id = try #require(try ask())
        target.canPrepare = false
        target.goneReason = "that time has already passed"
        offers.allow(id)
        expectEnded(["failed"], performed: 0)
        #expect(target.reasons == ["that time has already passed"])
    }

    @Test func aChangedNoteAsksAgain() throws {
        target.note = "Bells will stop."
        let id = try #require(try ask())
        #expect(offers.offer?.question.note == "Bells will stop.")
        target.note = "Bells and Reminders will stop."
        offers.allow(id)
        #expect(target.performed == 0 && target.replies.isEmpty)
        #expect(offers.offer?.question.note == "Bells and Reminders will stop.")
        offers.allow(try #require(offers.offer).id)
        expectEnded(["ok"], performed: 1)
    }

    @Test func aChangeMadeByHandMeanwhileAnswersOKWithoutPerforming() throws {
        let id = try #require(try ask())
        target.isDone = true
        offers.allow(id)
        #expect(target.results == [.object(["changed": .bool(false)])])
        expectEnded(["ok"], performed: 0)
    }

    @Test func itIsBusyUntilTheOfferEnds() throws {
        #expect(!offers.isBusy)
        let id = try #require(try ask(action: .review))
        #expect(offers.isBusy)
        offers.allow(id)
        #expect(offers.isBusy)
        target.finishEditing?(.declined)
        #expect(!offers.isBusy)
    }

    @Test func aLiveTitleAloneIsNotAnotherQuestion() {
        func question(before: String, after: String = "deploy", isLive: Bool, tab: UUID = ChannelFixture.tab) -> RemoteRequestQuestion {
            RemoteRequestQuestion(sessionID: ChannelFixture.session, tabID: tab, title: "A program on cameron wants to rename this Tab",
                                  rows: [.init(label: "Name", before: before, after: after, isLive: isLive)], action: .allow)
        }
        let shown = question(before: "one", isLive: true)
        #expect(shown.asksTheSame(as: question(before: "two", isLive: true)))
        #expect(!shown.asksTheSame(as: question(before: "one", isLive: false)))
        #expect(!shown.asksTheSame(as: question(before: "one", after: "other", isLive: true)))
        #expect(!shown.asksTheSame(as: question(before: "one", isLive: true, tab: UUID())))
        #expect(!question(before: "one", isLive: false).asksTheSame(as: question(before: "two", isLive: false)))
    }

    @Test func dontAllowAnswersDeclinedAndChangesNothing() throws {
        let id = try #require(try ask())
        offers.openQuestion()
        offers.decline(id)
        offers.decline(id)
        #expect(target.name == "Client work")
        expectEnded(["declined"], performed: 0)
    }

    @Test func closingTheQuestionIsNotAnAnswer() throws {
        let id = try ask()
        #expect(!offers.isQuestionOpen)
        offers.openQuestion()
        #expect(offers.isQuestionOpen)
        offers.closeQuestion()
        #expect(!offers.isQuestionOpen)
        #expect(offers.offer?.id == id)
        #expect(target.replies.isEmpty)
        #expect(target.ended == 0)
    }

    // MARK: After 100 seconds

    @Test func noDecisionAt100SecondsAnswersWaitingAndStaysOpen() async throws {
        let id = try ask()
        offers.openQuestion()
        await pass100Seconds()
        #expect(target.replies == ["waiting"])
        #expect(offers.offer?.id == id)
        #expect(offers.isQuestionOpen)
        #expect(target.ended == 0)
    }

    @Test func allowAfterWaitingPerformsOnceAndSendsNothing() async throws {
        let id = try #require(try ask())
        await pass100Seconds()
        offers.allow(id)
        offers.allow(id)
        #expect(target.name == "Help Desk")
        expectEnded(["waiting"], performed: 1)
    }

    @Test func dontAllowAfterWaitingSendsNothing() async throws {
        let id = try #require(try ask())
        await pass100Seconds()
        offers.decline(id)
        #expect(target.name == "Client work")
        expectEnded(["waiting"], performed: 0)
    }

    // MARK: One at a time

    @Test func aSecondRequestIsBusy() async throws {
        let id = try ask()
        #expect(await clock.waitForSleepers(1))
        try ask()
        #expect(target.replies == ["busy"])
        #expect(offers.offer?.id == id)
        await clock.advance(by: .seconds(100))
        await offers.answerTask?.value
        try ask()
        #expect(target.replies == ["busy", "waiting", "busy"])
        #expect(offers.offer?.id == id)
        #expect(target.ended == 0)
    }

    @Test func aRequestAfterTheOfferEndsIsShown() throws {
        let first = try #require(try ask())
        offers.decline(first)
        let second = try #require(try ask())
        #expect(second != first)
        offers.allow(second)
        #expect(target.replies == ["declined", "ok"])
    }

    // MARK: Ended by something else

    @Test func withdrawSendsNothing() async throws {
        try ask()
        offers.openQuestion()
        offers.withdraw()
        expectEnded([], performed: 0)

        try ask()
        await pass100Seconds()
        offers.withdraw()
        #expect(target.replies == ["waiting"])
        #expect(offers.offer == nil)
        #expect(target.ended == 2)
    }

    @Test func cancelWithdrawsOnlyItsOwnUnansweredRequest() async throws {
        let request = UUID()
        let id = try ask(request)
        offers.cancel(requestID: UUID())
        #expect(offers.offer?.id == id)
        offers.cancel(requestID: request)
        expectEnded([], performed: 0)

        let again = try ask(request)
        await pass100Seconds()
        offers.cancel(requestID: request)
        #expect(offers.offer?.id == again)
        #expect(target.replies == ["waiting"])
    }

    @Test func neverAnswersOffOnceAndWithdraws() async throws {
        try ask()
        offers.openQuestion()
        offers.turnOff()
        offers.turnOff()
        expectEnded(["off"], performed: 0)

        target.replies = []
        try ask()
        await pass100Seconds()
        offers.turnOff()
        #expect(target.replies == ["waiting"])
        #expect(offers.offer == nil)
    }

    // MARK: No accidental Allow

    @Test func aStaleOfferIDDoesNothing() throws {
        let first = try #require(try ask())
        offers.withdraw()
        let second = try ask()
        offers.allow(first)
        offers.decline(first)
        #expect(offers.offer?.id == second)
        #expect(target.performed == 0)
        #expect(target.replies.isEmpty)
    }

    @Test func aRepeatedRequestIDGetsANewOfferID() throws {
        let request = UUID()
        let first = try #require(try ask(request))
        offers.withdraw()
        let second = try #require(try ask(request))
        #expect(first != second)
        #expect(first != request && second != request)
    }

    @Test func aNewOfferNeedsANewClick() throws {
        try ask()
        offers.openQuestion()
        offers.withdraw()
        try ask()
        #expect(offers.offer != nil)
        #expect(!offers.isQuestionOpen)
    }

    @Test func allowDoesNothingWhenTheChangeIsNoLongerWhatWasShown() async throws {
        let first = try #require(try ask())
        offers.openQuestion()
        target.name = "Renamed by the user"
        offers.allow(first)
        #expect(target.performed == 0)
        #expect(target.name == "Renamed by the user")
        #expect(target.replies.isEmpty)
        #expect(!offers.isQuestionOpen)
        let second = try #require(offers.offer)
        #expect(second.id != first)
        #expect(second.question.rows.map(\.before) == ["Renamed by the user"])

        await pass100Seconds()
        offers.allow(second.id)
        #expect(target.name == "Help Desk")
        expectEnded(["waiting"], performed: 1)
    }

    // MARK: Review…

    @Test func reviewStaysBusyUntilTheEditorEnds() throws {
        offers.allow(try #require(try ask(action: .review)))
        #expect(offers.offer == nil)
        #expect(target.replies.isEmpty)
        try ask()
        #expect(target.replies == ["busy"])
        #expect(target.ended == 0)
        let finish = try #require(target.finishEditing)
        finish(.declined)
        finish(.ok(nil, message: nil))
        expectEnded(["busy", "declined"], performed: 1)
        try ask()
        #expect(offers.offer != nil)
    }

    @Test func reviewSurvivesADisconnect() throws {
        offers.allow(try #require(try ask(action: .review)))
        offers.withdraw()
        #expect(target.ended == 0)
        try ask()
        #expect(target.replies == ["busy"])
        target.finishEditing?(.ok(nil, message: nil))
        expectEnded(["busy"], performed: 1)
    }

    @Test func reviewAnswersWaitingAt100Seconds() async throws {
        offers.allow(try #require(try ask(action: .review)))
        await pass100Seconds()
        #expect(target.replies == ["waiting"])
        #expect(target.ended == 0)
        target.finishEditing?(.ok(nil, message: nil))
        expectEnded(["waiting"], performed: 1)
    }

    @Test func neverDuringReviewAnswersOffAndLeavesTheEditor() throws {
        offers.allow(try #require(try ask(action: .review)))
        offers.turnOff()
        #expect(target.replies == ["off"])
        #expect(target.ended == 0)
        target.finishEditing?(.ok(nil, message: nil))
        expectEnded(["off"], performed: 1)
    }

    // MARK: The program's name

    @Test func theProgramsNameIsCleanedAndCut() throws {
        try ask(requester: "cla\u{202E}ude\n" + String(repeating: "x", count: 60))
        #expect(offers.offer?.requester == "claude " + String(repeating: "x", count: 33))
        offers.withdraw()
        try ask(requester: "\u{200B}")
        #expect(offers.offer != nil)
        #expect(offers.offer?.requester == nil)
    }

    // MARK: Looking up first

    private func reserve(_ requestID: UUID = UUID()) -> RemoteRequestOffers.Reservation? {
        let target = target
        return offers.reserve(requestID: requestID, onEnd: { target.ended += 1 }, answer: { target.record($0) })
    }

    @discardableResult
    private func ask(_ reservation: RemoteRequestOffers.Reservation) throws -> Bool {
        let target = target
        return offers.ask(reservation, serverName: "cameron", requester: "claude", change: try #require(target.prepare(.allow)),
                          prepare: { target.again(.allow) })
    }

    @Test func aReservationMakesTheTabBusy() throws {
        let reservation = try #require(reserve())
        #expect(offers.isBusy)
        #expect(offers.offer == nil)
        #expect(reserve() == nil)
        try ask()
        #expect(target.replies == ["busy"])
        #expect(offers.offer == nil)
        #expect(try ask(reservation))
        // Only once.
        #expect(try !ask(reservation))
        offers.finish(reservation, .off)
        offers.allow(try #require(offers.offer).id)
        #expect(target.name == "Help Desk")
        expectEnded(["busy", "ok"], performed: 1)
    }

    @Test func aReservationCanEndWithoutAQuestion() throws {
        let reservation = try #require(reserve())
        offers.finish(reservation, .outcome(.failed("why")))
        offers.finish(reservation, .outcome(.failed("again")))
        #expect(target.reasons == ["why"])
        expectEnded(["failed"], performed: 0)
    }

    @Test func aCancelDuringTheLookupEndsIt() throws {
        let id = UUID()
        let reservation = try #require(reserve(id))
        offers.cancel(requestID: UUID())
        #expect(offers.isBusy)
        offers.cancel(requestID: id)
        #expect(offers.pauseSeconds == nil)
        #expect(try !ask(reservation))
        expectEnded([], performed: 0)
    }

    /// Its place belongs to another request by then.
    @Test func aLateLookupAsksNothing() throws {
        let first = try #require(reserve())
        offers.withdraw()
        let second = try #require(reserve())
        #expect(try !ask(first))
        offers.finish(first, .off)
        #expect(offers.offer == nil)
        #expect(offers.isBusy)
        #expect(target.replies.isEmpty)
        #expect(target.ended == 1)
        #expect(try ask(second))
        #expect(offers.offer != nil)
    }

    @Test func theTimeUntilWaitingCountsTheLookup() async throws {
        let reservation = try #require(reserve())
        let timer = offers.answerTask
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(8))
        try ask(reservation)
        #expect(await clock.advance(by: .seconds(91)) == 0)
        #expect(await clock.advance(by: .seconds(1)) == 1)
        await timer?.value
        #expect(target.replies == ["waiting"])
        #expect(offers.offer != nil)
    }
}
