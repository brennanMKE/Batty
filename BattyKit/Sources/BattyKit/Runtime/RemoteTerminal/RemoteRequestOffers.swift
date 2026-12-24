// RemoteRequestOffers.swift

import BattyChannelCore
import Foundation
import Observation

/// What the user agrees to. Compared again on Allow.
struct RemoteRequestQuestion: Equatable {
    enum Action { case allow, review }

    struct Row: Equatable {
        /// Batty's words.
        let label: String
        let before: String?
        let after: String
        /// The new value is one that Batty chooses; `after` is empty.
        var isAutomatic = false
        /// The old value is a title that changes by itself while the terminal runs.
        var isLive = false
    }

    let sessionID: UUID
    /// The Tab that will change, when it isn't the whole Session: two Tabs can have one title.
    var tabID: UUID?
    /// That Tab's title, when neither the bubble nor a row says which one it is. Not compared on
    /// Allow, since it can change by itself.
    var tabTitle: String?
    /// Batty's words only: text from the request appears nowhere but as a row's value.
    let title: String
    /// Every value that will be set, in full.
    let rows: [Row]
    /// What Allow also means, in Batty's words. Never text from the request.
    var note: String?
    let action: Action

    /// The same question, safe to draw.
    var cleaned: RemoteRequestQuestion {
        RemoteRequestQuestion(
            sessionID: sessionID,
            tabID: tabID,
            tabTitle: tabTitle.map(ChannelText.clean),
            title: ChannelText.clean(title),
            rows: rows.map { row in
                Row(label: ChannelText.clean(row.label), before: row.before.map(ChannelText.clean),
                    after: ChannelText.clean(row.after), isAutomatic: row.isAutomatic, isLive: row.isLive)
            },
            note: note.map(ChannelText.clean),
            action: action)
    }

    /// Whether allowing either does the same. An old value counts, except a title that was live
    /// both times: a program that animates its title would otherwise make every Allow come too late.
    func asksTheSame(as other: RemoteRequestQuestion) -> Bool {
        guard rows.count == other.rows.count else { return false }
        func compared(_ row: Row, isLive: Bool) -> Row {
            isLive ? Row(label: row.label, before: nil, after: row.after, isAutomatic: row.isAutomatic, isLive: true) : row
        }
        return sessionID == other.sessionID && tabID == other.tabID && title == other.title
            && note == other.note && action == other.action
            && zip(rows, other.rows).allSatisfy { mine, theirs in
                let isLive = mine.isLive && theirs.isLive
                return compared(mine, isLive: isLive) == compared(theirs, isLive: isLive)
            }
    }
}

enum RemoteRequestOutcome {
    case ok(ChannelJSON?, message: String?), declined
    /// Why, in Batty's words, for the program.
    case failed(String?)
}

/// What the program is told. Each request gets at most one.
enum RemoteRequestReply {
    case outcome(RemoteRequestOutcome), waiting, busy, off
}

struct PreparedProgramChange {
    let question: RemoteRequestQuestion
    /// Calls back once: at once for a plain change, when the editor closes for Review….
    let perform: @MainActor (@escaping @MainActor (RemoteRequestOutcome) -> Void) -> Void
}

/// The change made again on Allow.
enum RemoteRequestPreparation {
    case change(PreparedProgramChange)
    /// The user made the same change by hand meanwhile. The answer's result.
    case done(ChannelJSON?)
    /// It can't be done any more. Why, in Batty's words, for the program.
    case gone(String?)
}

struct RemoteRequestOffer: Equatable, Identifiable {
    /// Made here, never the request's: a server can repeat a request's id.
    let id: UUID
    let serverName: String
    /// The program's name as it gives it: a claim.
    let requester: String?
    let question: RemoteRequestQuestion
}

/// The one request from a remote Tab's program that waits for the user. Every write comes from a
/// request's arrival, a click, the timer, a connection change or the Settings picker.
@MainActor
@Observable
final class RemoteRequestOffers {
    /// The program is told `waiting` after this long: inside Belfry's 120 s.
    static let answerLimit: Duration = .seconds(100)
    static let requesterLimit = 40
    /// How long the next question waits after the program withdrew one the user hadn't answered.
    /// Without it a program could try value after value and learn which one is set.
    static let withdrawalPause: Duration = .seconds(30)
    /// Batty's own command line, which says nothing about who is asking.
    private static let ownNames: Set<String> = ["batty", "batty-beta"]

    private(set) var offer: RemoteRequestOffer?
    private(set) var isQuestionOpen = false

    /// The request being asked about or, after Allow, performed.
    private final class Pending {
        let requestID: UUID
        var change: PreparedProgramChange
        let prepare: @MainActor () -> RemoteRequestPreparation
        /// Nil once used, or once nobody is waiting for it.
        var answer: (@MainActor (RemoteRequestReply) -> Void)?
        let onEnd: @MainActor () -> Void
        var isPerforming = false

        init(requestID: UUID, change: PreparedProgramChange, prepare: @escaping @MainActor () -> RemoteRequestPreparation,
             answer: @escaping @MainActor (RemoteRequestReply) -> Void, onEnd: @escaping @MainActor () -> Void) {
            self.requestID = requestID
            self.change = change
            self.prepare = prepare
            self.answer = answer
            self.onEnd = onEnd
        }
    }

    @ObservationIgnored private var pending: Pending?
    /// On the clock's uptime. Kept with the Tab, so a reconnect doesn't end it.
    @ObservationIgnored private var pausedUntil: Duration?
    @ObservationIgnored private let clock: any SchedulingClock
    /// Answers `waiting`; tests await it.
    @ObservationIgnored private(set) var answerTask: Task<Void, Never>?

    /// Whether a request is open or being performed, so that another one would be `busy`.
    var isBusy: Bool { pending != nil }

    init(clock: any SchedulingClock) {
        self.clock = clock
    }

    /// The seconds until a program may ask the user again, or nil when it may now.
    var pauseSeconds: Int? {
        guard let left = pausedUntil.map({ $0 - clock.uptime }), left > .zero else { return nil }
        return Int(left.components.seconds) + (left.components.attoseconds > 0 ? 1 : 0)
    }

    /// Offers `change`, or answers `busy` and returns false while another request is open or being
    /// performed. `prepare` makes the change again on Allow. `onEnd` runs once,
    /// when the offer has ended for good.
    @discardableResult
    func ask(
        requestID: UUID, serverName: String, requester: String?, change: PreparedProgramChange,
        prepare: @escaping @MainActor () -> RemoteRequestPreparation,
        onEnd: @escaping @MainActor () -> Void = {},
        answer: @escaping @MainActor (RemoteRequestReply) -> Void
    ) -> Bool {
        guard pending == nil else {
            answer(.busy)
            return false
        }
        let pending = Pending(requestID: requestID, change: change, prepare: prepare, answer: answer, onEnd: onEnd)
        self.pending = pending
        let requester = requester.map { ChannelText.clip(ChannelText.clean($0), to: Self.requesterLimit) }
        offer = RemoteRequestOffer(id: UUID(), serverName: serverName,
                                   requester: requester.flatMap { $0.isEmpty || Self.ownNames.contains($0) ? nil : $0 },
                                   question: change.question.cleaned)
        let clock = clock
        answerTask = Task { [weak self, weak pending] in
            await clock.sleep(for: Self.answerLimit)
            guard !Task.isCancelled, let self, let pending, self.pending === pending else { return }
            reply(.waiting, to: pending)
        }
        return true
    }

    func openQuestion() {
        guard offer != nil, !isQuestionOpen else { return }
        isQuestionOpen = true
    }

    /// Not an answer: the offer stays.
    func closeQuestion() {
        guard isQuestionOpen else { return }
        isQuestionOpen = false
    }

    /// Does what was shown, or nothing: a change that differs by now is offered again instead.
    func allow(_ id: UUID) {
        guard let offer, offer.id == id, let pending, !pending.isPerforming else { return }
        let change: PreparedProgramChange
        switch pending.prepare() {
        case .change(let prepared): change = prepared
        case .done(let result): return end(pending, reply: .outcome(.ok(result, message: nil)))
        case .gone(let why): return end(pending, reply: .outcome(.failed(why)))
        }
        guard change.question.asksTheSame(as: pending.change.question) else {
            pending.change = change
            closeQuestion()
            self.offer = RemoteRequestOffer(id: UUID(), serverName: offer.serverName, requester: offer.requester,
                                            question: change.question.cleaned)
            return
        }
        pending.isPerforming = true
        closeQuestion()
        self.offer = nil
        change.perform { [weak self, weak pending] outcome in
            guard let self, let pending, self.pending === pending else { return }
            end(pending, reply: .outcome(outcome))
        }
    }

    func decline(_ id: UUID) {
        guard let offer, offer.id == id, let pending, !pending.isPerforming else { return }
        end(pending, reply: .outcome(.declined))
    }

    /// Nobody can be answered any more. A change being performed goes on, since by now it is the
    /// user's own action, but its outcome isn't sent.
    func withdraw() {
        guard let pending else { return }
        if pending.isPerforming {
            forgetAnswer(of: pending)
        } else {
            end(pending, reply: nil)
        }
    }

    /// The request was withdrawn, `byProgram` or because control moved. Ignored once the request
    /// has its answer.
    func cancel(requestID: UUID, byProgram: Bool = true) {
        guard let pending, pending.requestID == requestID, pending.answer != nil else { return }
        if byProgram, !pending.isPerforming { pausedUntil = clock.uptime + Self.withdrawalPause }
        withdraw()
    }

    /// The server's setting became Never.
    func turnOff() {
        guard let pending else { return }
        if pending.isPerforming {
            reply(.off, to: pending)
        } else {
            end(pending, reply: .off)
        }
    }

    private func end(_ pending: Pending, reply: RemoteRequestReply?) {
        self.pending = nil
        closeQuestion()
        if offer != nil { offer = nil }
        pending.onEnd()
        if let reply {
            self.reply(reply, to: pending)
        } else {
            forgetAnswer(of: pending)
        }
    }

    private func reply(_ reply: RemoteRequestReply, to pending: Pending) {
        let answer = pending.answer
        forgetAnswer(of: pending)
        answer?(reply)
    }

    private func forgetAnswer(of pending: Pending) {
        pending.answer = nil
        answerTask?.cancel()
    }
}
