// RunningProjects.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RunningProjects")

/// Which Projects run on the paired servers, as each server last said
/// (`GET /v1/runs`). It has no timer and sends nothing by itself: a server is
/// asked while the Open Project picker is open (`refreshWhileOpen`), when its
/// terminal list, which Batty gets anyway, names another run than before
/// (`noteListed`), and when a Session's run is checked (`ask`). All of it is
/// behind `FeatureFlags.projectRuns`.
@MainActor
@Observable
final class RunningProjects {
    typealias Answer = Result<GatewayReply, GatewayCallError>

    enum Status: Equatable {
        /// What the server lists is all that runs there, also when that is nothing.
        case answered
        /// Its Belfry doesn't keep Projects running.
        case noRuns
        /// It didn't say. What it said last can still be right.
        case unknown
        case signInRequired
    }

    struct Server: Equatable {
        var status: Status
        /// From the last answer; kept while the server can't be asked.
        var rows: [RunningProjectRow] = []
    }

    /// What the terminal list says about a server's runs, and what was asked for it.
    private struct Listing {
        /// The runs that its running terminals name.
        var runs: Set<String> = []
        /// Those that were named when the server was last asked: asking again
        /// would say nothing new.
        var asked: Set<String> = []
        /// Those about which the server said something, or twice nothing.
        var concluded: Set<String> = []
        /// Those that a question without an answer was about.
        var unanswered: Set<String> = []
        /// Counts the lists.
        var number = 0
        /// Something changed, or a question had no answer, since then.
        var isDue = false
    }

    private struct Question {
        var id: Int
        /// `Listing.number` when it was sent.
        var list: Int
        var task: Task<Answer, Never>
    }

    /// Pin → its last answer; none for a server that wasn't asked.
    private var answers: [String: Server] = [:]
    @ObservationIgnored private var listings: [String: Listing] = [:]
    /// The servers where something ran since Batty was opened. It changes only
    /// with `answers`, or before the question that a new list causes.
    @ObservationIgnored private var pinsWithRuns: Set<String> = []
    /// The questions that are on their way, for tests to await.
    @ObservationIgnored private var questions: [String: Question] = [:]
    @ObservationIgnored private var lastQuestion = 0

    @ObservationIgnored private let calls: @MainActor () -> any GatewayCalling
    @ObservationIgnored private let clock: any SchedulingClock
    @ObservationIgnored private let isOpen: @MainActor () -> Bool
    /// The paired servers, this Mac's own Belfry left out: its Projects open here.
    @ObservationIgnored private let servers: @MainActor () -> [RemoteServerRef]
    /// Pin → the server's capabilities, as last learned.
    @ObservationIgnored private let capabilities: @MainActor (String) -> [String]?
    /// Called when a question about a server is over.
    @ObservationIgnored var onAnswer: (@MainActor (String) -> Void)?

    static let openInterval = RemoteTerminalRegistry.openInterval

    init(
        calls: @escaping @MainActor () -> any GatewayCalling, clock: any SchedulingClock, isOpen: @escaping @MainActor () -> Bool,
        servers: @escaping @MainActor () -> [RemoteServerRef], capabilities: @escaping @MainActor (String) -> [String]? = { _ in nil }
    ) {
        self.calls = calls
        self.clock = clock
        self.isOpen = isOpen
        self.servers = servers
        self.capabilities = capabilities
    }

    // MARK: - What is known

    /// What `pin` last said. Nil for a server that wasn't asked, isn't paired
    /// any more, or is this Mac's own.
    func server(_ pin: String) -> Server? {
        guard isOpen(), lists(pin) else { return nil }
        return answers[pin]
    }

    /// Whether something ran on `pin` since Batty was opened, by its own word or
    /// by its terminals' labels.
    func hadRuns(_ pin: String) -> Bool { pinsWithRuns.contains(pin) }

    /// Whether one of this app's own terminals, running without a Tab, is no
    /// surprise: its server lists the Project it runs in, or hasn't said yet.
    /// A new list always asks about a run it is the first to name, and one lost
    /// answer is asked for again with the next list, so that ends. `labels` are
    /// the terminal's `placementLabels`.
    func accounts(for labels: [String: String], pin: String) -> Bool {
        guard isOpen(), lists(pin), let runID = labels[ProjectRuns.runLabel] else { return false }
        if let row = answers[pin]?.rows.first(where: { $0.runID == runID }) { return ProjectRuns.isLabelled(labels, for: row.id.projectID.uuidString) }
        return listings[pin]?.concluded.contains(runID) != true
    }

    /// The question about `pin` that is on its way, for tests to await.
    func question(_ pin: String) -> Task<Answer, Never>? { questions[pin]?.task }

    private func lists(_ pin: String) -> Bool { servers().contains { $0.pin == pin } }

    // MARK: - Asking

    /// For the picker's `.task`: each paired server now, then every 15 seconds
    /// until cancelled.
    func refreshWhileOpen() async {
        var isFirst = true
        while !Task.isCancelled {
            guard isOpen() else { return }
            let asked = servers().map(\.pin).filter { mayHaveRuns($0, isFirst: isFirst) }.map { ask($0) }
            for question in asked { _ = await question.value }
            guard !Task.isCancelled else { return }
            await clock.sleep(for: Self.openInterval)
            isFirst = false
        }
    }

    private func mayHaveRuns(_ pin: String, isFirst: Bool) -> Bool {
        switch answers[pin]?.status {
        case .answered: true
        case .noRuns where !isFirst: false
        case .noRuns, .unknown, .signInRequired, nil: capabilities(pin)?.contains(ServerCapability.projectsRuns) != false
        }
    }

    /// The runs that the running terminals of `pin` name, by its new list. It
    /// is asked once for each change: a run that isn't known, or one that is
    /// gone. A label that never gets into an answer is asked about once.
    /// `repeatsUnanswered`: also ask again what got no answer. Not for a list
    /// that can come every few seconds.
    func noteListed(pin: String, runs: Set<String>, repeatsUnanswered: Bool = true) {
        guard isOpen(), lists(pin) else { return }
        if !runs.isEmpty { pinsWithRuns.insert(pin) }
        var listing = listings[pin] ?? Listing()
        listing.number += 1
        // The answer on its way can still have a run that is gone by now.
        let known = questions[pin] == nil ? knownRuns(pin) : knownRuns(pin).union(listing.asked)
        let isOneGone = !known.intersection(listing.runs).isSubset(of: runs)
        if isOneGone { listing.isDue = true }
        listing.runs = runs
        listing.asked.formIntersection(runs)
        listing.concluded.formIntersection(runs)
        listing.unanswered.formIntersection(runs)
        listings[pin] = listing
        guard repeatsUnanswered || isOneGone || !runs.subtracting(known).isSubset(of: listing.asked) else { return }
        askIfDue(pin)
    }

    private func knownRuns(_ pin: String) -> Set<String> { Set(answers[pin]?.rows.map(\.runID) ?? []) }

    private func askIfDue(_ pin: String) {
        guard questions[pin] == nil, let listing = listings[pin] else { return }
        guard listing.isDue || !listing.runs.subtracting(knownRuns(pin)).isSubset(of: listing.asked) else { return }
        ask(pin)
    }

    /// Asks `pin` what runs there, or joins the question that is on its way.
    /// The caller decides whether it may be asked. `sinceLastList`: an answer to
    /// a question from before the last terminal list won't do, for example one
    /// from before this Mac slept.
    @discardableResult
    func ask(_ pin: String, sinceLastList: Bool = false) -> Task<Answer, Never> {
        if let question = questions[pin], !sinceLastList || question.list == listings[pin]?.number { return question.task }
        lastQuestion += 1
        let (id, calls, clock) = (lastQuestion, calls(), clock)
        let runs = listings[pin]?.runs ?? []
        listings[pin, default: Listing()].asked = runs
        listings[pin]?.isDue = false
        let task = Task { [weak self] () -> Answer in
            let answer = await RemoteServerDirectory.answer(within: ProjectRunOpener.answerLimit, clock: clock) { () -> Answer? in
                do throws(GatewayCallError) {
                    return .success(try await calls.call(.runs(GatewayServerTarget(pin: pin))))
                } catch {
                    return .failure(error)
                }
            } ?? .failure(ProjectRunOpenState.noAnswer)
            self?.take(answer, to: id, about: runs, pin: pin)
            return answer
        }
        questions[pin] = Question(id: id, list: listings[pin]?.number ?? 0, task: task)
        return task
    }

    private func take(_ answer: Answer, to id: Int, about runs: Set<String>, pin: String) {
        // Another one after a newer list, or none after `clear()` or an unpairing.
        guard questions[pin]?.id == id else { return }
        questions[pin] = nil
        guard isOpen(), lists(pin) else {
            if answers[pin] != nil { answers[pin] = nil }
            listings[pin] = nil
            return
        }
        var server = answers[pin] ?? Server(status: .unknown)
        var isSettled = true
        switch answer {
        case .success(.runs(let list)): server = Server(status: .answered, rows: RunningProjectRow.rows(from: list, pin: pin))
        case .failure(let error) where error.meansNoRuns: server = Server(status: .noRuns)
        case .failure(let error) where RemoteTerminalError(error, operation: .list, serverName: "").category == .needsSignIn:
            server.status = .signInRequired
            isSettled = false
        case .success, .failure:
            server.status = .unknown
            isSettled = false
        }
        if !server.rows.isEmpty { pinsWithRuns.insert(pin) }
        if answers[pin] != server { answers[pin] = server }
        var listing = listings[pin] ?? Listing()
        let about = runs.intersection(listing.runs)
        if isSettled {
            (listing.concluded, listing.unanswered) = (about, [])
        } else {
            listing.concluded.formUnion(about.intersection(listing.unanswered))
            listing.unanswered.formUnion(about)
            listing.isDue = true
        }
        listings[pin] = listing
        logger.notice("\(pin.prefix(8), privacy: .public): \(server.rows.count, privacy: .public) running projects, \(String(describing: server.status), privacy: .public)")
        onAnswer?(pin)
        // One without an answer waits for the server's next list.
        if isSettled { askIfDue(pin) }
    }

    // MARK: - Forgetting

    /// The server just said that `key` doesn't run.
    func remove(_ key: ProjectRunKey) {
        guard answers[key.pin]?.rows.contains(where: { $0.id == key }) == true else { return }
        answers[key.pin]?.rows.removeAll { $0.id == key }
    }

    /// Forgets the servers that aren't paired any more.
    func dropUnpaired() {
        let pins = Set(servers().map(\.pin))
        questions = questions.filter { pins.contains($0.key) }
        listings = listings.filter { pins.contains($0.key) }
        pinsWithRuns.formIntersection(pins)
        if !answers.keys.allSatisfy(pins.contains) { answers = answers.filter { pins.contains($0.key) } }
    }

    /// The gate closed.
    func clear() {
        questions = [:]
        listings = [:]
        pinsWithRuns = []
        if !answers.isEmpty { answers = [:] }
    }
}
