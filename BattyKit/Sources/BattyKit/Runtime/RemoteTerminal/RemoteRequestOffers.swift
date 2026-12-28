// RemoteRequestOffers.swift

import BattyChannelCore
import Foundation
import Observation

/// What the user agrees to. Compared again on Allow.
struct RemoteRequestQuestion: Equatable {
    enum Action { case allow, review }

    enum Kind: Equatable {
        /// Every row is a change.
        case change
        /// Every row is a fact about the terminals that would be shown. The ids are all that the
        /// program named, also those that can't be shown.
        case show(terminalIDs: [String])
    }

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

    /// The rows about one of several terminals. Batty numbers them, so that two with one name can
    /// be told apart.
    struct Group: Equatable {
        /// From the server or the program, so it stands by itself.
        let title: String
        let rows: [Row]
    }

    let sessionID: UUID
    /// The Tab that will change, when it isn't the whole Session: two Tabs can have one title.
    var tabID: UUID?
    /// That Tab's title, when neither the bubble nor a row says which one it is. Not compared on
    /// Allow, since it can change by itself.
    var tabTitle: String?
    /// Batty's words only: text from the request appears nowhere but as a row's value.
    let title: String
    /// Every value that will be set, in full. With `groups`, what holds for all of them.
    let rows: [Row]
    var groups: [Group] = []
    /// What Allow also means, in Batty's words. Never text from the request.
    var note: String?
    let action: Action
    var kind = Kind.change

    /// The same question, safe to draw.
    var cleaned: RemoteRequestQuestion {
        func clean(_ rows: [Row]) -> [Row] {
            rows.map { row in
                Row(label: ChannelText.clean(row.label), before: row.before.map(ChannelText.clean),
                    after: ChannelText.clean(row.after), isAutomatic: row.isAutomatic, isLive: row.isLive)
            }
        }
        return RemoteRequestQuestion(
            sessionID: sessionID,
            tabID: tabID,
            tabTitle: tabTitle.map(ChannelText.clean),
            title: ChannelText.clean(title),
            rows: clean(rows),
            groups: groups.map { Group(title: ChannelText.clean($0.title), rows: clean($0.rows)) },
            note: note.map(ChannelText.clean),
            action: action,
            kind: kind)
    }

    /// Whether allowing either does the same. An old value counts, except a title that was live
    /// both times: a program that animates its title would otherwise make every Allow come too late.
    /// What shows a terminal beside the Tab does so in whichever Session the Tab is by then.
    func asksTheSame(as other: RemoteRequestQuestion) -> Bool {
        guard rows.count == other.rows.count else { return false }
        func compared(_ row: Row, isLive: Bool) -> Row {
            isLive ? Row(label: row.label, before: nil, after: row.after, isAutomatic: row.isAutomatic, isLive: true) : row
        }
        return kind == other.kind && (kind != .change || sessionID == other.sessionID) && tabID == other.tabID && title == other.title
            && groups == other.groups && note == other.note && action == other.action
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

/// What the program is told. Each request gets at most one. `waiting` isn't here: the bridge sends
/// it, and this can come too late then.
enum RemoteRequestReply {
    case outcome(RemoteRequestOutcome), busy, off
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
/// request's arrival, a click, a connection change or the Settings picker, never from a clock.
@MainActor
@Observable
final class RemoteRequestOffers {
    static let requesterLimit = 40
    /// How long the next question waits after the program withdrew one the user hadn't answered.
    /// Without it a program could try value after value and learn which one is set.
    static let withdrawalPause: Duration = .seconds(30)
    /// After Don't Allow for a terminal: how long the Tab's programs may ask to show no terminal at
    /// all, and not that one.
    static let showDeclinePause: Duration = .seconds(60)
    static let sameTerminalDeclinePause: Duration = .seconds(600)
    /// Questions of one Tab ring at most once in this long.
    static let bellInterval: Duration = .seconds(120)
    /// Batty's own command line, which says nothing about who is asking.
    private static let ownNames: Set<String> = ["batty", "batty-beta"]

    private(set) var offer: RemoteRequestOffer?
    private(set) var isQuestionOpen = false

    /// The request being looked up, asked about or, after Allow, performed.
    fileprivate final class Pending {
        let requestID: UUID
        /// Both nil until the question is asked.
        var change: PreparedProgramChange?
        var prepare: (@MainActor () -> RemoteRequestPreparation)?
        /// Nil once used, or once nobody is waiting for it.
        var answer: (@MainActor (RemoteRequestReply) -> Void)?
        let onEnd: @MainActor () -> Void
        var isPerforming = false

        init(requestID: UUID, answer: @escaping @MainActor (RemoteRequestReply) -> Void, onEnd: @escaping @MainActor () -> Void) {
            self.requestID = requestID
            self.answer = answer
            self.onEnd = onEnd
        }
    }

    /// The Tab's one place for a request, held while the server is asked about it.
    struct Reservation {
        fileprivate let pending: Pending
    }

    @ObservationIgnored private var pending: Pending?
    /// Requests to show terminals, which need no question and so not the Tab's one place.
    @ObservationIgnored private var splits: [UUID: Split] = [:]
    /// On the clock's uptime. Kept with the Tab, so a reconnect doesn't end it.
    @ObservationIgnored private var pausedUntil: Duration?
    /// When each terminal's question was declined. Kept as `pausedUntil` is.
    @ObservationIgnored private var showDeclines: [String: Duration] = [:]
    @ObservationIgnored private var lastBell: Duration?
    @ObservationIgnored let clock: any SchedulingClock
    /// The last one started for a question or an Allow; tests await it.
    @ObservationIgnored var latestLookup: RemoteTerminalLookup?

    /// Whether a request is looked up, open or being performed, so that another one would be `busy`.
    var isBusy: Bool { pending != nil }

    init(clock: any SchedulingClock) {
        self.clock = clock
    }

    /// The seconds until a program may ask the user again, or nil when it may now.
    var pauseSeconds: Int? {
        guard let left = pausedUntil.map({ $0 - clock.uptime }), left > .zero else { return nil }
        return Int(left.components.seconds) + (left.components.attoseconds > 0 ? 1 : 0)
    }

    /// Why a program may not ask the user anything now, or nil.
    var refusalToAsk: RemoteRequestReply? {
        if let seconds = pauseSeconds {
            return .outcome(.failed("the last question was withdrawn; try again in \(seconds) s"))
        }
        return isBusy ? .busy : nil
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
        guard let reservation = reserve(requestID: requestID, onEnd: onEnd, answer: answer) else {
            answer(.busy)
            return false
        }
        return ask(reservation, serverName: serverName, requester: requester, change: change, prepare: prepare)
    }

    /// Takes the Tab's one place for a request whose question needs something from the server
    /// first, or nil while it is taken. Everything that ends a question ends this too, so what was
    /// looked up is worth nothing once `ask` says no.
    func reserve(
        requestID: UUID, onEnd: @escaping @MainActor () -> Void = {}, answer: @escaping @MainActor (RemoteRequestReply) -> Void
    ) -> Reservation? {
        guard pending == nil else { return nil }
        let pending = Pending(requestID: requestID, answer: answer, onEnd: onEnd)
        self.pending = pending
        return Reservation(pending: pending)
    }

    private func isLookingUp(_ reservation: Reservation) -> Bool {
        pending === reservation.pending && reservation.pending.change == nil
    }

    /// Ends a reservation without a question; nothing when it has ended or was asked. A nil `reply`
    /// tells the program nothing.
    func finish(_ reservation: Reservation, _ reply: RemoteRequestReply?) {
        guard isLookingUp(reservation) else { return }
        end(reservation.pending, reply: reply)
    }

    /// Asks the question of a reservation, or returns false when that has ended.
    @discardableResult
    func ask(
        _ reservation: Reservation, serverName: String, requester: String?, change: PreparedProgramChange,
        prepare: @escaping @MainActor () -> RemoteRequestPreparation
    ) -> Bool {
        guard isLookingUp(reservation) else { return false }
        reservation.pending.change = change
        reservation.pending.prepare = prepare
        let requester = requester.map { ChannelText.clip(ChannelText.clean($0), to: Self.requesterLimit) }
        offer = RemoteRequestOffer(id: UUID(), serverName: serverName,
                                   requester: requester.flatMap { $0.isEmpty || Self.ownNames.contains($0) ? nil : $0 },
                                   question: change.question.cleaned)
        return true
    }

    /// As many as Belfry passes on for a terminal at once.
    static let splitLimit = 4

    private struct Split {
        let answer: @MainActor (RemoteRequestReply) -> Void
        var lookup: RemoteTerminalLookup?
    }

    /// Starts looking up a request to show terminals, or returns false when there are too many.
    /// Whatever ends the request ends the lookup.
    func beginSplit(_ requestID: UUID, answer: @escaping @MainActor (RemoteRequestReply) -> Void, lookUp: () -> RemoteTerminalLookup) -> Bool {
        guard splits.count < Self.splitLimit, splits[requestID] == nil else { return false }
        splits[requestID] = Split(answer: answer, lookup: lookUp())
        return true
    }

    func isLookingUp(_ requestID: UUID) -> Bool { splits[requestID] != nil }

    /// Asks the server once more for the same request, unless that ended.
    func lookUpAgain(_ requestID: UUID, lookUp: () -> RemoteTerminalLookup) {
        guard splits[requestID] != nil else { return }
        splits[requestID]?.lookup = lookUp()
    }

    /// False when the request ended meanwhile, so that nothing may happen for it.
    func endSplit(_ requestID: UUID) -> Bool { splits.removeValue(forKey: requestID) != nil }

    private func dropSplits(reply: RemoteRequestReply? = nil) {
        let dropped = splits.values
        splits = [:]
        for split in dropped {
            split.lookup?.cancel()
            if let reply { split.answer(reply) }
        }
    }

    /// Whether every request to show a terminal is declined without a question.
    var isShowPaused: Bool {
        showDeclines.values.contains { clock.uptime - $0 < Self.showDeclinePause }
    }

    /// Whether the user declined to show `terminalID` lately.
    func wasShowDeclined(_ terminalID: String) -> Bool {
        showDeclines[terminalID].map { clock.uptime - $0 < Self.sameTerminalDeclinePause } ?? false
    }

    /// Whether a question may ring now. `noteRang` starts the time over.
    var mayRing: Bool { lastBell.map { clock.uptime - $0 >= Self.bellInterval } ?? true }

    func noteRang() {
        lastBell = clock.uptime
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
        guard let offer, offer.id == id, let pending, !pending.isPerforming, let shown = pending.change, let prepare = pending.prepare else { return }
        let change: PreparedProgramChange
        switch prepare() {
        case .change(let prepared): change = prepared
        case .done(let result): return end(pending, reply: .outcome(.ok(result, message: nil)))
        case .gone(let why): return end(pending, reply: .outcome(.failed(why)))
        }
        guard change.question.asksTheSame(as: shown.question) else {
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
        if case .show(let terminalIDs) = offer.question.kind {
            let now = clock.uptime
            showDeclines = showDeclines.filter { now - $0.value < Self.sameTerminalDeclinePause }
            for id in terminalIDs { showDeclines[id] = now }
        }
        end(pending, reply: .outcome(.declined))
    }

    /// Nobody can be answered any more. A change being performed goes on, since by now it is the
    /// user's own action, but its outcome isn't sent.
    func withdraw() {
        dropSplits()
        withdrawQuestion()
    }

    private func withdrawQuestion() {
        guard let pending else { return }
        if pending.isPerforming {
            pending.answer = nil
        } else {
            end(pending, reply: nil)
        }
    }

    /// The request was withdrawn, `byProgram` or because control moved. Ignored once the request
    /// has its answer.
    func cancel(requestID: UUID, byProgram: Bool = true) {
        if let split = splits.removeValue(forKey: requestID) { return split.lookup?.cancel() ?? () }
        guard let pending, pending.requestID == requestID, pending.answer != nil else { return }
        // Without a question there was nothing to learn.
        if byProgram, !pending.isPerforming, pending.change != nil { pausedUntil = clock.uptime + Self.withdrawalPause }
        withdrawQuestion()
    }

    /// The server gave up on the request, not the program or the user. The question stays, or
    /// still comes when the server was being asked, with nobody to answer.
    func forgetProgram(requestID: UUID) {
        if let split = splits.removeValue(forKey: requestID) { return split.lookup?.cancel() ?? () }
        guard let pending, pending.requestID == requestID else { return }
        pending.answer = nil
    }

    /// The server's setting became Never.
    func turnOff() {
        dropSplits(reply: .off)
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
            pending.answer = nil
        }
    }

    private func reply(_ reply: RemoteRequestReply, to pending: Pending) {
        let answer = pending.answer
        pending.answer = nil
        answer?(reply)
    }
}
