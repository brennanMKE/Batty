// RemoteCreateQueue.swift

import BelfryProtocol
import Foundation

/// Why a remote Tab that needs a new terminal hasn't got one yet.
public nonisolated struct RemoteCreateWait: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        /// The server starts only so many new terminals at a time.
        case rate
        /// The server is replacing itself with a new version.
        case restarting
    }

    public var reason: Reason
    /// About how long until this Tab's turn, as of when it was reported.
    public var seconds: Int

    public init(reason: Reason, seconds: Int) {
        self.reason = reason
        self.seconds = seconds
    }
}

/// The app's remote Tabs that need a new terminal, in one line for each
/// server. One create runs at a time, and none before the server allows the
/// next: it says so with each terminal it makes, and with each refusal.
///
/// Lock order is bridge, then queue. A bridge asks, finishes and leaves
/// without its lock, but may cancel the task that asks while holding it, and
/// that reaches the queue at once. So the queue calls no bridge while it holds
/// its lock, nor while it handles a cancellation.
nonisolated final class RemoteCreateQueue: @unchecked Sendable {
    /// Whose turn comes first; within one kind, first come, first served.
    enum Kind: Int, Sendable {
        /// A terminal the user just asked for.
        case byHand
        /// A Project's Tab.
        case projectSlot
    }

    /// The right to look for or create one terminal. Every turn is finished.
    struct Turn: Sendable, Equatable {
        fileprivate var id: UInt64
        fileprivate var pin: String
        fileprivate var tabID: UUID
        /// It wasn't given at once, so what the Tab knew of the server's
        /// terminals may be out of date.
        var waited: Bool
        /// `finishedTurns` when it was given.
        var finishedTurns: Int
    }

    enum Outcome: Sendable, Equatable {
        /// `usage` says when the server allows the next create; nil from one
        /// that doesn't say.
        case created(TerminalUsage?)
        case refusedForNow(RemoteCreateFailure.Hold)
        /// No create was sent, or its failure says nothing about the next.
        case other
    }

    /// A pause's estimate for each Tab in front: Belfry's rate is 6 a minute.
    static let secondsPerTab = 10

    private struct Ask {
        var id: UInt64
        var told: RemoteCreateWait?
        var onWait: @Sendable (RemoteCreateWait, _ order: UInt64) -> Void
        var resume: @Sendable (Turn?) -> Void
    }

    private struct Place {
        var tabID: UUID
        var kind: Kind
        var arrival: UInt64
        /// Nil while the Tab isn't asking: it creates, looks for its
        /// terminal, or waits for the network. It keeps its place.
        var ask: Ask?
    }

    private struct Pause {
        var id: UInt64
        var reason: RemoteCreateWait.Reason
        var ends: Date
        var task: Task<Void, Never>?
    }

    private struct Line {
        var places: [Place] = []
        var holder: Turn?
        var pause: Pause?
        /// "Server restarting" answers since the last terminal made.
        var restarts = 0
        var finishedTurns = 0
    }

    /// What is left to do once the lock is released.
    private enum Effect: Sendable {
        /// Resumes an `ask`; calls nobody.
        case resume(@Sendable () -> Void)
        /// Calls a bridge, which takes its lock.
        case tell(@Sendable () -> Void)
    }

    private let clock: any SchedulingClock
    private let lock = NSLock()
    private var lines: [String: Line] = [:]
    private var offScreen: Set<UUID> = []
    private var counter: UInt64 = 0

    init(clock: any SchedulingClock = SystemClock()) {
        self.clock = clock
    }

    deinit {
        for line in lines.values { line.pause?.task?.cancel() }
    }

    /// Waits for this Tab's turn on the server with `pin`. Nil when the task
    /// was cancelled or the Tab left. `onWait` tells how long it may take,
    /// again whenever the line moves; a call with a lower `order` than an
    /// earlier one is out of date.
    func turn(pin: String, tabID: UUID, kind: Kind, onWait: @escaping @Sendable (RemoteCreateWait, _ order: UInt64) -> Void) async -> Turn? {
        let id = lock.withLock { nextLocked() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Turn?, Never>) in
                let ask = Ask(id: id, onWait: onWait) { continuation.resume(returning: $0) }
                run(lock.withLock { () -> [Effect] in
                    guard !Task.isCancelled else { return [.resume { ask.resume(nil) }] }
                    var effects: [Effect] = []
                    var line = lines[pin] ?? Line()
                    if let index = line.places.firstIndex(where: { $0.tabID == tabID }) {
                        if let old = line.places[index].ask { effects.append(.resume { old.resume(nil) }) }
                        line.places[index].ask = ask
                    } else {
                        line.places.append(Place(tabID: tabID, kind: kind, arrival: id, ask: ask))
                    }
                    lines[pin] = line
                    return effects + advanceLocked(pin, newAsk: id)
                })
            }
        } onCancel: {
            runCancelled(lock.withLock {
                guard let index = lines[pin]?.places.firstIndex(where: { $0.ask?.id == id }),
                      let ask = lines[pin]?.places[index].ask else { return [] }
                lines[pin]?.places[index].ask = nil
                return [.resume { ask.resume(nil) }] + advanceLocked(pin)
            })
        }
    }

    /// Ends `turn`. The Tab keeps its place until it leaves.
    func finish(_ turn: Turn, _ outcome: Outcome) {
        run(lock.withLock {
            guard lines[turn.pin]?.holder?.id == turn.id else { return [] }
            lines[turn.pin]?.holder = nil
            lines[turn.pin]?.finishedTurns += 1
            switch outcome {
            case .created(let usage):
                lines[turn.pin]?.restarts = 0
                if let usage, usage.createsRemaining <= 0 { pauseLocked(turn.pin, .rate, seconds: usage.refillSeconds) }
            case .refusedForNow(.rate(let seconds)):
                pauseLocked(turn.pin, .rate, seconds: seconds)
            case .refusedForNow(.restarting):
                let restarts = lines[turn.pin]?.restarts ?? 0
                lines[turn.pin]?.restarts = restarts + 1
                pauseLocked(turn.pin, .restarting, seconds: Int(RemoteRetryPolicy.backoffDelay(attempt: restarts)))
            case .other:
                break
            }
            return advanceLocked(turn.pin)
        })
    }

    /// Ends the turn that this Tab holds, if any, while its create may still be
    /// on its way. `finish` then does nothing for that turn.
    func endTurn(pin: String, tabID: UUID) {
        guard let turn = lock.withLock({ lines[pin]?.holder }), turn.tabID == tabID else { return }
        finish(turn, .other)
    }

    /// The Tab needs no new terminal any more: it has one, stopped or closed.
    /// A turn it holds still has to be finished.
    func leave(pin: String, tabID: UUID) {
        run(lock.withLock {
            guard let index = lines[pin]?.places.firstIndex(where: { $0.tabID == tabID }),
                  let place = lines[pin]?.places.remove(at: index) else { return [] }
            let effects: [Effect] = place.ask.map { ask in [.resume { ask.resume(nil) }] } ?? []
            return effects + advanceLocked(pin)
        })
    }

    /// How many turns on this server have ended. A Tab that looks for its
    /// terminal reads it first: if it is higher when the Tab gets its turn, a
    /// terminal may have been made that the lookup didn't see.
    func finishedTurns(pin: String) -> Int {
        lock.withLock { lines[pin]?.finishedTurns ?? 0 }
    }

    /// Only the order of later turns changes. A Tab counts as on screen until
    /// this says otherwise.
    func setOnScreen(_ onScreen: Bool, tabID: UUID) {
        lock.withLock {
            if onScreen { offScreen.remove(tabID) } else { offScreen.insert(tabID) }
        }
    }

    /// The Tab closed: `leave`, and nothing more is remembered of it.
    func forget(pin: String, tabID: UUID) {
        lock.withLock { _ = offScreen.remove(tabID) }
        leave(pin: pin, tabID: tabID)
    }

    /// The Tabs that ask for a turn, in the order they get it.
    func waitingForTesting(pin: String) -> [UUID] {
        lock.withLock { waitingLocked(pin).map { lines[pin]!.places[$0].tabID } }
    }

    func holderForTesting(pin: String) -> UUID? {
        lock.withLock { lines[pin]?.holder?.tabID }
    }

    private func run(_ effects: [Effect]) {
        for effect in effects {
            switch effect {
            case .resume(let body), .tell(let body): body()
            }
        }
    }

    /// The canceller may hold its bridge's lock, and another bridge's Tab may
    /// be cancelled at the same time: telling them here could deadlock. A Tab
    /// told late drops it by its `order`.
    private func runCancelled(_ effects: [Effect]) {
        var later: [@Sendable () -> Void] = []
        for effect in effects {
            switch effect {
            case .resume(let body): body()
            case .tell(let body): later.append(body)
            }
        }
        guard !later.isEmpty else { return }
        Task { [later] in for body in later { body() } }
    }

    private func nextLocked() -> UInt64 {
        counter += 1
        return counter
    }

    private func waitingLocked(_ pin: String) -> [Int] {
        guard let places = lines[pin]?.places else { return [] }
        func rank(_ place: Place) -> (Int, Int, UInt64) {
            (place.kind.rawValue, place.kind == .projectSlot && offScreen.contains(place.tabID) ? 1 : 0, place.arrival)
        }
        return places.indices.filter { places[$0].ask != nil }.sorted { rank(places[$0]) < rank(places[$1]) }
    }

    private func pauseLocked(_ pin: String, _ reason: RemoteCreateWait.Reason, seconds: Int) {
        let clamped = if case .notBefore(let clamped) = RemoteRetryPolicy.rateLimit(retryAfter: seconds) { clamped } else { seconds }
        let wait = max(1, clamped)
        let id = nextLocked()
        lines[pin]?.pause?.task?.cancel()
        let clock = clock
        lines[pin]?.pause = Pause(id: id, reason: reason, ends: clock.now.addingTimeInterval(TimeInterval(wait)), task: Task { [weak self] in
            await clock.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.endPause(pin, id: id)
        })
    }

    private func endPause(_ pin: String, id: UInt64) {
        run(lock.withLock {
            guard lines[pin]?.pause?.id == id else { return [] }
            lines[pin]?.pause = nil
            return advanceLocked(pin)
        })
    }

    /// Gives the next turn if there is one to give, else tells the waiting
    /// Tabs what changed for them. `newAsk` hasn't waited yet.
    private func advanceLocked(_ pin: String, newAsk: UInt64? = nil) -> [Effect] {
        guard var line = lines[pin] else { return [] }
        defer { lines[pin] = line }
        let waiting = waitingLocked(pin)
        var effects: [Effect] = []
        if line.holder == nil, line.pause == nil, let next = waiting.first, let ask = line.places[next].ask {
            let turn = Turn(id: nextLocked(), pin: pin, tabID: line.places[next].tabID, waited: ask.id != newAsk, finishedTurns: line.finishedTurns)
            line.places[next].ask = nil
            line.holder = turn
            effects.append(.resume { ask.resume(turn) })
        } else if let pause = line.pause {
            let rest = max(1, Int(pause.ends.timeIntervalSince(clock.now).rounded(.up)))
            for (ahead, index) in waiting.enumerated() {
                guard let ask = line.places[index].ask else { continue }
                let wait = RemoteCreateWait(reason: pause.reason, seconds: rest + ahead * Self.secondsPerTab)
                guard ask.told != wait else { continue }
                line.places[index].ask?.told = wait
                let order = nextLocked()
                effects.append(.tell { ask.onWait(wait, order) })
            }
        }
        return effects
    }
}
