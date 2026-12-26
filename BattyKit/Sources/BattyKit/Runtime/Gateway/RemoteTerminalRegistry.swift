// RemoteTerminalRegistry.swift

import AppKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteTerminalRegistry")

/// The app's view of every paired server's terminals, for the Remote
/// Terminals toolbar item and its popover. Remembers the terminals this Mac
/// started as device state, so the item can show at launch before any
/// server answers. Every write happens in a refresh completion, a gateway or
/// system event, or a user action; never from a view body.
@MainActor
@Observable
final class RemoteTerminalRegistry {
    enum ServerStatus: Equatable {
        case checking
        case connected
        case unreachable(lastSeen: Date?)
        case signInRequired
    }

    struct ServerSnapshot: Equatable {
        var status: ServerStatus = .checking
        /// The last list the server gave; kept while it can't be reached.
        var terminals: [TerminalInfo] = []
        var access: RemoteServerAccess?
        var lastSeen: Date?
        /// Terminals of ours that the last list leaves out, until the server
        /// says what became of them.
        var held: [Held] = []
        var order = RemoteTerminalOrder()
        /// The server's clock minus this Mac's, in seconds.
        var clockOffset: TimeInterval = 0

        struct Held: Equatable {
            /// As last known.
            var terminal: TerminalInfo
            /// Its server wasn't connected then.
            var isStale: Bool
        }

        var shown: [TerminalInfo] { terminals + held.map(\.terminal) }
    }

    /// A terminal this Mac started, as remembered across launches.
    struct OwnRemoteTerminal: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var wasRunning: Bool
        var exitCode: Int32?
        var endedUnseen: Bool
        var lastOutputAt: Date?
        /// When the server found it lost: it was running when the server
        /// restarted without keeping it. Final; only Forget removes it.
        var lostAt: Date? = nil
        /// The Pane a Tab here last showed it in, written when that Tab
        /// closed. Device state; never sent to the server.
        var lastPaneID: UUID? = nil
    }

    /// One terminal as the toolbar item and popover see it.
    struct Listed: Equatable {
        var server: RemoteServerRef
        var terminal: TerminalInfo
        var group: RemoteTerminalGroup
        var openTab: OpenRemoteTab?
        var access: RemoteServerAccess?
        /// Not confirmed by the server since launch, or it isn't reachable.
        var isStale: Bool
        /// Set for a terminal of ours the server lost in a restart.
        var lostAt: Date? = nil
        /// `RemoteTerminalOwnership.listsAsDisconnected`, judged only once
        /// its server has answered with this Mac's key.
        var isDisconnected = false
        /// `RemoteNamedAgent.name`.
        var agentName: String? = nil
        /// Such an agent that ended and still stands under Agents: it has a Tab
        /// here, or it ended lately and no newer one has its name.
        var isListedEndedAgent = false
        /// `ServerSnapshot.clockOffset`.
        var clockOffset: TimeInterval = 0
    }

    private(set) var snapshots: [String: ServerSnapshot] = [:]
    /// Pin → this Mac's terminals there.
    private(set) var own: [String: [OwnRemoteTerminal]] = [:]
    /// Pin → why the last End confirmed in the End sheet failed there. The
    /// next End that succeeds there, the popover's next action, or a
    /// refresh of that server begun after the failure clears it.
    private(set) var endErrors: [String: String] = [:]
    /// Pin → the terminals sure to run there without a Tab here, for the
    /// toolbar item's color (`RemoteTerminalDrops`), without those that
    /// `isAccountedFor`.
    private(set) var dropped: [String: Set<String>] = [:]
    @ObservationIgnored private var drops = RemoteTerminalDrops()
    /// Pin → the wait before asking that server again whether its terminals
    /// are still without a Tab, for tests to await.
    @ObservationIgnored private(set) var dropTasks: [String: Task<Void, Never>] = [:]
    /// Pin → the uptime at which a create there last got no answer, while the
    /// server may run a terminal of ours that isn't in `own`.
    @ObservationIgnored private var unanswered: [String: TimeInterval] = [:]
    @ObservationIgnored private var endErrorSequence = 0
    @ObservationIgnored private var endErrorSetAt: [String: Int] = [:]

    @ObservationIgnored private let calls: @MainActor () -> any GatewayCalling
    @ObservationIgnored private let clock: any SchedulingClock
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let gateOpen: @MainActor () -> Bool
    @ObservationIgnored private let servers: @MainActor () -> [RemoteServerRef]
    @ObservationIgnored private let openTabs: @MainActor () -> [OpenRemoteTab]
    /// The servers some Tab gave up on and waits for (`onAnswered`).
    @ObservationIgnored private let waitingPins: @MainActor () -> Set<String>
    @ObservationIgnored private let noteAccess: @MainActor (String, RemoteServerAccess) -> Void
    /// Pin → the server's capabilities, as last learned.
    @ObservationIgnored private let capabilities: @MainActor (String) -> [String]?
    /// Whether a terminal without a Tab is where the user can find it, so it
    /// never colors the toolbar item (`RunningProjects`).
    @ObservationIgnored private let isAccountedFor: @MainActor (String, TerminalInfo) -> Bool
    @ObservationIgnored private let now: () -> Date
    /// Seconds that don't pass while the Mac sleeps or when its date changes.
    @ObservationIgnored private let uptime: () -> TimeInterval
    @ObservationIgnored private let wakeCenter: NotificationCenter?

    /// The 60-second poll; tests await its ticks through the clock.
    @ObservationIgnored private(set) var pollTask: Task<Void, Never>?
    /// The refresh `start()` began, for tests to await.
    @ObservationIgnored private(set) var launchTask: Task<Void, Never>?
    /// The refresh the last event hook began, for tests to await.
    @ObservationIgnored private(set) var eventTask: Task<Void, Never>?
    @ObservationIgnored private var loadedOwn = false
    /// Uptimes, by pin: when the Tabs that wait and the open questions last had
    /// their turn, when the order by activity was last looked at, and when each
    /// missing terminal of ours was last asked about.
    @ObservationIgnored private var turns: [String: TimeInterval] = [:]
    @ObservationIgnored private var orderedAt: [String: TimeInterval] = [:]
    @ObservationIgnored private var missingAskedAt: [String: [String: TimeInterval]] = [:]
    /// Pin → the question about missing terminals that a list nobody asked for
    /// caused, for tests to await.
    @ObservationIgnored private(set) var missingTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var savedAt: TimeInterval?
    /// `own` has newer times and titles than the saved one.
    @ObservationIgnored private var hasUnsaved = false
    /// Called after each refresh lands, with the pins it asked about, and at
    /// most once a minute (`pace`) for lists nobody asked for. Whatever got no
    /// answer may ask again.
    @ObservationIgnored var onRefreshed: (@MainActor ([String]) -> Void)?
    /// Called for the other lists: only what is new in one may be asked about.
    @ObservationIgnored var onListed: (@MainActor (String) -> Void)?
    /// Called with a server's pin as soon as it answers a refresh, whatever it
    /// says, and before slower servers have; for lists nobody asked for with
    /// `onRefreshed`'s pace. Tabs that gave up on it try again.
    @ObservationIgnored var onAnswered: (@MainActor (String) -> Void)?
    /// Called when this Mac woke, before the servers are asked.
    @ObservationIgnored var onWake: (@MainActor () -> Void)?
    @ObservationIgnored private var wakeToken: NSObjectProtocol?
    /// What the last `icon:` log line said.
    @ObservationIgnored private var loggedSummary: Summary?

    /// This app's Belfry client name, for `RemoteTerminalOwnership.isOwn`.
    @ObservationIgnored private let clientName: String

    /// Also how soon a Tab that gave up on its server comes back (`onAnswered`).
    static let pollInterval: Duration = .seconds(60)
    static let openInterval: Duration = .seconds(15)
    /// How often lists that nobody asked for may cause what each poll does, in seconds.
    static let pace: TimeInterval = 60
    /// How long an ended agent stays under Agents, in seconds.
    static let endedAgentStays: TimeInterval = 24 * 60 * 60
    /// How long a server may take to make a terminal after the create's caller
    /// gave up, in seconds. A list asked for sooner can come too early to name it.
    static let createSettles: TimeInterval = 30

    init(
        calls: @escaping @MainActor () -> any GatewayCalling,
        clock: any SchedulingClock = SystemClock(),
        defaults: UserDefaults,
        gateOpen: @escaping @MainActor () -> Bool,
        servers: @escaping @MainActor () -> [RemoteServerRef],
        openTabs: @escaping @MainActor () -> [OpenRemoteTab],
        waitingPins: @escaping @MainActor () -> Set<String> = { [] },
        noteAccess: @escaping @MainActor (String, RemoteServerAccess) -> Void = { _, _ in },
        capabilities: @escaping @MainActor (String) -> [String]? = { _ in nil },
        isAccountedFor: @escaping @MainActor (String, TerminalInfo) -> Bool = { _, _ in false },
        now: @escaping () -> Date = Date.init,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        wakeCenter: NotificationCenter? = NSWorkspace.shared.notificationCenter,
        clientName: String = BelfryTerminalTags.currentClientName
    ) {
        self.clientName = clientName
        self.calls = calls
        self.clock = clock
        self.defaults = defaults
        self.gateOpen = gateOpen
        self.servers = servers
        self.openTabs = openTabs
        self.waitingPins = waitingPins
        self.noteAccess = noteAccess
        self.capabilities = capabilities
        self.isAccountedFor = isAccountedFor
        self.now = now
        self.uptime = uptime
        self.wakeCenter = wakeCenter
    }

    // MARK: - Schedule

    /// With the gate open: loads the remembered terminals, refreshes every
    /// paired server once, and starts the wake observer and the 60-second
    /// poll. Called when the server list loads; again is a fresh refresh.
    func start() {
        guard gateOpen() else { return }
        loadOwnIfNeeded()
        forgetUnpairedCreates()
        if wakeToken == nil, let wakeCenter {
            wakeToken = wakeCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.noteWake() }
            }
        }
        startPollIfNeeded()
        let pins = servers().map(\.pin)
        launchTask = Task { [weak self] in await self?.refresh(pins: pins) }
    }

    /// Starts the 60-second poll when the gate is open and some server has
    /// something of ours; the poll ends itself once nothing is left.
    func startPollIfNeeded() {
        guard pollTask == nil, gateOpen(), !pollablePins().isEmpty else { return }
        pollTask = Task { [weak self, clock] in
            while !Task.isCancelled {
                await clock.sleep(for: Self.pollInterval)
                guard !Task.isCancelled, let self else { return }
                guard self.gateOpen() else {
                    self.pollTask = nil
                    return
                }
                self.forgetUnpairedCreates()
                let pins = self.pollablePins()
                if !pins.isEmpty { await self.refresh(pins: pins) }
                guard !Task.isCancelled else { return }
                if self.pollablePins().isEmpty {
                    self.pollTask = nil
                    return
                }
            }
        }
    }

    /// The gate closed: stops every timer and forgets what servers said.
    /// The remembered terminals stay saved for when it opens again.
    func stop() {
        pollTask?.cancel()
        pollTask = nil
        launchTask?.cancel()
        launchTask = nil
        eventTask?.cancel()
        eventTask = nil
        if let wakeToken { wakeCenter?.removeObserver(wakeToken) }
        wakeToken = nil
        unanswered = [:]
        for task in missingTasks.values { task.cancel() }
        missingTasks = [:]
        (turns, orderedAt, missingAskedAt) = ([:], [:], [:])
        if hasUnsaved { save() }
        clearDrops()
        if !snapshots.isEmpty { snapshots = [:] }
        endErrorSetAt = [:]
        if !endErrors.isEmpty { endErrors = [:] }
    }

    func noteWake() {
        guard gateOpen() else { return }
        onWake?()
        clearDrops()
        let pins = servers().map(\.pin)
        eventTask = Task { [weak self] in await self?.refresh(pins: pins) }
    }

    /// Servers with an open remote Tab here, a running terminal of ours, one
    /// that may ask for the user (`mayBePromoted`): nothing else would
    /// notice that it asks, or that it no longer does, a create without an
    /// answer, or a Tab that waits for the server, with a terminal or without.
    /// Any other server is never polled.
    func pollablePins() -> [String] {
        let tabbed = Set(openTabs().map(\.pin)).union(waitingPins())
        return servers().map(\.pin).filter { pin in
            tabbed.contains(pin) || own[pin, default: []].contains(where: \.wasRunning) || mayAsk(pin: pin) || unanswered[pin] != nil
        }
    }

    private func mayAsk(pin: String) -> Bool {
        guard let snapshot = snapshots[pin] else { return false }
        return snapshot.terminals.contains { $0.isLive && Self.mayBePromoted($0, myKeyHash: snapshot.access?.deviceKeyHash) }
    }

    /// Whether this terminal is listed without Show All while it runs, though it
    /// isn't ours: it asks for the user, or it is an agent with a name.
    private static func isPromoted(_ terminal: TerminalInfo, agentName: String?, myKeyHash: String?) -> Bool {
        mayBePromoted(terminal, myKeyHash: myKeyHash) && (agentName != nil || RemoteTerminalGroups.needsYou(terminal))
    }

    /// A program in one of our terminals made it, and it can be opened here.
    private static func mayBePromoted(_ terminal: TerminalInfo, myKeyHash: String?) -> Bool {
        RemoteTerminalOwnership.isStartedFromMine(terminal, myKeyHash: myKeyHash) && terminal.isAttachable
    }

    /// For the popover's `.task`: every paired server now, then every 15
    /// seconds until cancelled.
    func refreshWhileOpen() async {
        while !Task.isCancelled {
            guard gateOpen() else { return }
            await refresh(pins: servers().map(\.pin))
            guard !Task.isCancelled else { return }
            await clock.sleep(for: Self.openInterval)
        }
    }

    // MARK: - Event hooks

    /// A create on this Mac learned its terminal id.
    func noteCreated(pin: String, terminalID: String, name: String = "") {
        guard gateOpen() else { return }
        loadOwnIfNeeded()
        var list = own[pin, default: []]
        if !list.contains(where: { $0.id == terminalID }) {
            list.append(OwnRemoteTerminal(id: terminalID, name: name, wasRunning: true, exitCode: nil, endedUnseen: false, lastOutputAt: nil))
            setOwn(pin, list)
        }
        startPollIfNeeded()
        noteChanged(pin: pin)
    }

    /// A create on `pin` got no answer, and nothing here waits for its
    /// terminal. The server is asked now and by the poll, until it gave a list
    /// that would name a terminal of ours (`createSettles`): from then on it
    /// is remembered, or there was none. In memory only, since a launch asks
    /// every server.
    func noteCreateUnanswered(pin: String) {
        guard gateOpen() else { return }
        logger.notice("a create got no answer on \(pin.prefix(8), privacy: .public)")
        unanswered[pin] = uptime()
        startPollIfNeeded()
        noteChanged(pin: pin)
    }

    private func forgetUnpairedCreates() {
        guard !unanswered.isEmpty else { return }
        let paired = Set(servers().map(\.pin))
        unanswered = unanswered.filter { paired.contains($0.key) }
    }

    /// `askedAt` is the uptime when the list was asked for. Without this Mac's
    /// key nothing tells which of its terminals are ours.
    private func settleCreate(pin: String, askedAt: TimeInterval) {
        guard let failedAt = unanswered[pin], askedAt >= failedAt + Self.createSettles,
              let snapshot = snapshots[pin], snapshot.status == .connected, snapshot.access?.deviceKeyHash != nil else { return }
        unanswered[pin] = nil
    }

    /// A Tab showing one of this Mac's terminals closed in `paneID`. Only
    /// own terminals are remembered; this never adds a record.
    func noteLastPane(pin: String, terminalID: String, paneID: UUID) {
        guard gateOpen() else { return }
        loadOwnIfNeeded()
        var list = own[pin, default: []]
        guard let index = list.firstIndex(where: { $0.id == terminalID }) else { return }
        list[index].lastPaneID = paneID
        setOwn(pin, list)
    }

    /// The Pane a Tab here last showed this terminal in, if it's ours.
    func lastPaneID(pin: String, terminalID: String) -> UUID? {
        own[pin]?.first { $0.id == terminalID }?.lastPaneID
    }

    /// The labels from the server's last listing of this terminal.
    func placementLabels(pin: String, terminalID: String) -> [String: String]? {
        snapshots[pin]?.shown.first { $0.id == terminalID }?.placementLabels
    }

    /// After a disconnect, close, End or Forget this Mac performed.
    func noteChanged(pin: String) {
        guard gateOpen() else { return }
        let requestedAt = endErrorSequence
        eventTask = Task { [weak self] in await self?.refresh(pins: [pin], endErrorsThrough: requestedAt) }
    }

    /// A confirmed End on `pin` failed; the popover shows `message` beside
    /// that server.
    func noteEndFailed(pin: String, message: String) {
        endErrorSequence += 1
        endErrorSetAt[pin] = endErrorSequence
        if endErrors[pin] != message { endErrors[pin] = message }
    }

    func clearEndError(pin: String) {
        endErrorSetAt[pin] = nil
        if endErrors[pin] != nil { endErrors[pin] = nil }
    }

    /// Show Output, or a Tab opened on the terminal.
    func noteShown(pin: String, terminalID: String) {
        drops.remove(pin: pin, terminalID: terminalID)
        publishDrops()
        guard var list = own[pin], let index = list.firstIndex(where: { $0.id == terminalID }), list[index].endedUnseen else { return }
        list[index].endedUnseen = false
        setOwn(pin, list)
    }

    /// Forget All Ended: forgets each ended terminal of ours this Mac may
    /// forget and has no Tab for, then refreshes those servers.
    func forgetAllEnded() async {
        let targets = listed().filter { entry in
            entry.group.isActive && entry.terminal.state != .running && entry.openTab == nil
                && (entry.lostAt != nil || entry.access?.offers(.forget, on: entry.terminal) == true)
        }
        guard !targets.isEmpty else { return }
        let calls = calls()
        for entry in targets {
            if entry.lostAt != nil {
                forgetLost(pin: entry.server.pin, terminalID: entry.terminal.id)
                continue
            }
            _ = try? await calls.call(.forget(GatewayServerTarget(pin: entry.server.pin), id: entry.terminal.id))
            noteShown(pin: entry.server.pin, terminalID: entry.terminal.id)
        }
        var pins: [String] = []
        for entry in targets where !pins.contains(entry.server.pin) { pins.append(entry.server.pin) }
        await refresh(pins: pins)
    }

    /// Forgets a terminal the server lost, on this Mac only: the server has
    /// nothing left to forget, and would answer not found.
    func forgetLost(pin: String, terminalID: String) {
        guard let list = own[pin], list.contains(where: { $0.id == terminalID }) else { return }
        setOwn(pin, list.filter { $0.id != terminalID })
    }

    // MARK: - Refresh

    private struct Loaded: Sendable {
        var pin: String
        var terminals: Result<[TerminalInfo], GatewayCallError>
        var device: DeviceInfo?
        /// The server was reached.
        var answered: Bool
    }

    private struct Missing: Sendable {
        var pin: String
        var ids: [String]
        /// By id; nil when the question failed.
        var statuses: [String: TerminalRecordStatus]?
    }

    /// Asks each server for its terminals and this Mac's access, then
    /// applies the answers. Returns once the writes have landed.
    func refresh(pins: [String]) async {
        await refresh(pins: pins, endErrorsThrough: endErrorSequence)
    }

    /// `endErrorsThrough`: the End errors noted by the time this refresh
    /// was asked for, which its answers clear; a later one stays.
    private func refresh(pins: [String], endErrorsThrough startedAt: Int) async {
        guard !pins.isEmpty, gateOpen() else { return }
        loadOwnIfNeeded()
        forgetUnpairedCreates()
        let askedAt = uptime()
        let calls = calls()
        let waiting = waitingPins()
        let results = await withTaskGroup(of: Loaded.self) { group in
            for pin in pins {
                let target = GatewayServerTarget(pin: pin)
                group.addTask {
                    async let terminals = RemoteTerminalQuery.terminals(calls, target)
                    async let device = try? RemoteTerminalQuery.device(calls, target).get()
                    let list = await terminals
                    var answered = RemoteTerminalQuery.isAnswer(list)
                    // Without a sign-in the list was never asked for. A Tab that
                    // waits can say so once its server is back.
                    if case .failure(.signInRequired(let needed)) = list, !needed.isTemporary, waiting.contains(pin) {
                        answered = await RemoteTerminalQuery.answersInfo(calls, target)
                    }
                    return Loaded(pin: pin, terminals: list, device: await device, answered: answered)
                }
            }
            var all: [Loaded] = []
            for await result in group {
                all.append(result)
                if result.answered, !Task.isCancelled, gateOpen() {
                    turns[result.pin] = uptime()
                    onAnswered?(result.pin)
                }
            }
            return all
        }
        guard !Task.isCancelled, gateOpen() else { return }
        let names = Dictionary(servers().map { ($0.pin, $0.name) }, uniquingKeysWith: { first, _ in first })
        let open = openTabs()
        for result in results {
            apply(result, serverName: names[result.pin] ?? "", open: open)
            settleCreate(pin: result.pin, askedAt: askedAt)
            if let setAt = endErrorSetAt[result.pin], setAt <= startedAt { clearEndError(pin: result.pin) }
        }
        noteDrops(answered: results.map(\.pin))
        // Before the question: closing the list cancels it, and the poll has to
        // watch an agent that these lists brought.
        startPollIfNeeded()
        let asks = results.compactMap { result -> Missing? in
            guard case .success = result.terminals else { return nil }
            let ids = missing(result.pin)
            return ids.isEmpty ? nil : Missing(pin: result.pin, ids: ids)
        }
        if !asks.isEmpty {
            for ask in asks { noteAskedAbout(ask) }
            let answers = await withTaskGroup(of: Missing.self) { group in
                for ask in asks { group.addTask { await Self.answer(ask, calls) } }
                var all: [Missing] = []
                for await answer in group { all.append(answer) }
                return all
            }
            guard !Task.isCancelled, gateOpen() else {
                for ask in asks { missingAskedAt[ask.pin] = nil }
                return
            }
            for answer in answers { settle(answer) }
        }
        logSummary()
        startPollIfNeeded()
        onRefreshed?(pins)
    }

    /// A list that `pin` sent by itself, whole, at any time and however often.
    /// It counts at once. What it leads to keeps the pace it has with the poll.
    func take(_ terminals: [TerminalInfo], pin: String) {
        guard gateOpen(), serverRef(pin: pin) != nil else { return }
        loadOwnIfNeeded()
        let time = uptime()
        let isTurn = snapshots[pin]?.status != .connected || Self.isDue(turns[pin], every: Self.pace, at: time)
        if isTurn {
            turns[pin] = time
            onAnswered?(pin)
        }
        var snapshot = snapshots[pin] ?? ServerSnapshot()
        land(terminals, in: &snapshot, pin: pin, open: openTabs(), isAsked: false)
        if snapshots[pin] != snapshot { snapshots[pin] = snapshot }
        noteDrops(answered: [pin])
        logSummary()
        startPollIfNeeded()
        if isTurn { onRefreshed?([pin]) } else { onListed?(pin) }
        askAboutMissing(pin)
    }

    private static func isDue(_ last: TimeInterval?, every pace: TimeInterval, at time: TimeInterval) -> Bool {
        last.map { time - $0 >= pace } ?? true
    }

    // MARK: - Terminals of ours that a list leaves out

    /// Those the last list of `pin` leaves out, if that server can say what
    /// became of them.
    private func missing(_ pin: String) -> [String] {
        guard let snapshot = snapshots[pin], snapshot.lastSeen != nil, saysWhatBecame(pin) else { return [] }
        let listed = Set(snapshot.terminals.map(\.id))
        return own[pin, default: []].filter { $0.lostAt == nil && !listed.contains($0.id) }.map(\.id)
    }

    private func saysWhatBecame(_ pin: String) -> Bool {
        capabilities(pin)?.contains(ServerCapability.terminalStatus) == true
    }

    private func noteAskedAbout(_ ask: Missing) {
        let time = uptime()
        missingAskedAt[ask.pin] = Dictionary(ask.ids.map { ($0, time) }, uniquingKeysWith: { first, _ in first })
    }

    private nonisolated static func answer(_ ask: Missing, _ calls: any GatewayCalling) async -> Missing {
        var answer = ask
        if case .success(let statuses) = await RemoteTerminalQuery.statuses(calls, GatewayServerTarget(pin: ask.pin), ids: ask.ids) {
            answer.statuses = Dictionary(statuses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        return answer
    }

    /// Asks when another one is missing, and about the same one once a minute.
    private func askAboutMissing(_ pin: String) {
        guard missingTasks[pin] == nil else { return }
        let ask = Missing(pin: pin, ids: missing(pin))
        let time = uptime()
        guard ask.ids.contains(where: { Self.isDue(missingAskedAt[pin]?[$0], every: Self.pace, at: time) }) else { return }
        noteAskedAbout(ask)
        let calls = calls()
        missingTasks[pin] = Task { [weak self] in
            let answer = await Self.answer(ask, calls)
            guard !Task.isCancelled, let self else { return }
            missingTasks[pin] = nil
            guard gateOpen(), serverRef(pin: pin) != nil else { return }
            settle(answer)
            logSummary()
            onListed?(pin)
            // A list that came meanwhile can leave out another one.
            askAboutMissing(pin)
        }
    }

    /// Only for those that the newest list still leaves out. One keeps its row
    /// without an answer, and also when it runs: a server lists all that it says
    /// runs, so the list was older. The next one, or the next question, tells.
    private func settle(_ answer: Missing) {
        guard let statuses = answer.statuses, var snapshot = snapshots[answer.pin], snapshot.lastSeen != nil else { return }
        let settled = Set(answer.ids.filter { statuses[$0]?.state != .running }).subtracting(snapshot.terminals.map(\.id))
        guard !settled.isEmpty else { return }
        setOwn(answer.pin, own[answer.pin, default: []].compactMap { record in
            guard settled.contains(record.id), record.lostAt == nil else { return record }
            guard let status = statuses[record.id], status.state == .lost else { return nil }
            var record = record
            record.wasRunning = false
            record.exitCode = nil
            record.endedUnseen = true
            record.lostAt = status.endedAt ?? now()
            return record
        })
        snapshot.held.removeAll { settled.contains($0.terminal.id) }
        if snapshots[answer.pin] != snapshot { snapshots[answer.pin] = snapshot }
        for id in settled { drops.remove(pin: answer.pin, terminalID: id) }
        askAgainAboutDrops(pin: answer.pin, at: uptime())
        publishDrops()
    }

    /// Numbers only. `tools/remote-loop-check.py` reads this line.
    private func logSummary() {
        let summary = summary()
        guard summary != loggedSummary else { return }
        loggedSummary = summary
        logger.notice("icon: active=\(summary.active, privacy: .public) needsYou=\(summary.needsYou, privacy: .public) disconnected=\(summary.disconnected, privacy: .public) tint=\(String(describing: summary.tint), privacy: .public)")
    }

    // MARK: - Dropped terminals

    private func noteDrops(answered pins: [String]) {
        let time = uptime()
        let listed = listed()
        drops.keepOnly(pins: Set(servers().map(\.pin)))
        for pin in pins {
            let isConnected = snapshots[pin]?.status == .connected
            let ids = listed.filter { $0.server.pin == pin && $0.isDisconnected }.map(\.terminal.id)
            drops.note(pin: pin, disconnected: isConnected ? Set(ids) : nil, at: time)
            askAgainAboutDrops(pin: pin, at: time)
        }
        publishDrops()
    }

    /// Asks `pin` again once its waiting terminals can count, rather than at
    /// the next poll. A wait that turns out too early starts another.
    private func askAgainAboutDrops(pin: String, at time: TimeInterval) {
        guard let delay = drops.askAgain(pin: pin, at: time) else {
            dropTasks.removeValue(forKey: pin)?.cancel()
            return
        }
        guard dropTasks[pin] == nil else { return }
        dropTasks[pin] = Task { [weak self, clock] in
            await clock.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.dropTasks[pin] = nil
            guard self.serverRef(pin: pin) != nil else {
                self.drops.keepOnly(pins: Set(self.servers().map(\.pin)))
                self.publishDrops()
                return
            }
            await self.refresh(pins: [pin])
        }
    }

    private func clearDrops() {
        for task in dropTasks.values { task.cancel() }
        dropTasks = [:]
        drops = RemoteTerminalDrops()
        publishDrops()
    }

    private func publishDrops() {
        var counted: [String: Set<String>] = [:]
        for (pin, ids) in drops.sure {
            let accounted = snapshots[pin]?.terminals.filter { ids.contains($0.id) && isAccountedFor(pin, $0) }.map(\.id) ?? []
            // One that the last list leaves out neither starts nor stops counting.
            let held = Set(snapshots[pin]?.held.map(\.terminal.id) ?? []).subtracting(dropped[pin] ?? [])
            let rest = ids.subtracting(accounted).subtracting(held)
            if !rest.isEmpty { counted[pin] = rest }
        }
        if dropped != counted { dropped = counted }
    }

    /// What `isAccountedFor` says may have changed. Asks nothing.
    func noteRunsAnswered() {
        guard gateOpen() else { return }
        publishDrops()
        logSummary()
    }

    private func apply(_ result: Loaded, serverName: String, open: [OpenRemoteTab]) {
        var snapshot = snapshots[result.pin] ?? ServerSnapshot()
        let access = result.device.map { RemoteServerAccess(server: nil, device: $0, clientName: clientName) }
        if let access {
            snapshot.access = access
            noteAccess(result.pin, access)
        }
        switch result.terminals {
        case .success(let terminals):
            land(terminals, in: &snapshot, pin: result.pin, open: open, isAsked: true)
        case .failure(let error):
            let mapped = RemoteTerminalError(error, operation: .list, serverName: serverName)
            logger.notice("terminals failed on \(result.pin.prefix(8), privacy: .public): \(mapped.kind.rawValue, privacy: .public)")
            snapshot.status = mapped.category == .needsSignIn ? .signInRequired : .unreachable(lastSeen: snapshot.lastSeen)
        }
        if snapshots[result.pin] != snapshot { snapshots[result.pin] = snapshot }
    }

    /// `isAsked`: a refresh asked for it, so its rows are put in order anew.
    private func land(_ terminals: [TerminalInfo], in snapshot: inout ServerSnapshot, pin: String, open: [OpenRemoteTab], isAsked: Bool) {
        let last = snapshot
        let listed = Set(terminals.map(\.id))
        let missing = saysWhatBecame(pin) ? own[pin, default: []].filter { $0.lostAt == nil && !listed.contains($0.id) } : []
        let missingIDs = Set(missing.map(\.id))
        missingAskedAt[pin] = missingAskedAt[pin]?.filter { missingIDs.contains($0.key) }
        snapshot.held = missing.compactMap { record in
            if let held = last.held.first(where: { $0.terminal.id == record.id }) { return held }
            if let terminal = last.terminals.first(where: { $0.id == record.id }) { return .init(terminal: terminal, isStale: last.status != .connected) }
            return last.lastSeen == nil ? .init(terminal: Self.placeholder(record), isStale: true) : nil
        }
        snapshot.status = .connected
        snapshot.terminals = terminals
        snapshot.lastSeen = now()
        let time = uptime()
        let looksAgain = isAsked || Self.isDue(orderedAt[pin], every: RemoteTerminalOrder.pace, at: time)
        if looksAgain { orderedAt[pin] = time }
        snapshot.order.note(snapshot.shown, looksAgain: looksAgain)
        updateOwn(pin: pin, terminals: terminals, myKeyHash: snapshot.access?.deviceKeyHash, open: open)
    }

    private func updateOwn(pin: String, terminals: [TerminalInfo], myKeyHash: String?, open: [OpenRemoteTab]) {
        let previous = own[pin, default: []]
        let known = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var next: [OwnRemoteTerminal] = []
        for terminal in terminals {
            let createdHere = RemoteTerminalOwnership.isOwn(terminal, myKeyHash: myKeyHash, myClient: clientName)
            // A remembered id counts only while this server's device call has
            // never answered: without a key nothing can be judged, and one
            // failed call mustn't wipe the list. Once the key is known, the
            // live record decides.
            guard createdHere || (myKeyHash == nil && known[terminal.id] != nil) else { continue }
            let shownHere = open.contains { $0.pin == pin && $0.terminalID == terminal.id }
            var record = known[terminal.id] ?? OwnRemoteTerminal(
                id: terminal.id, name: "", wasRunning: terminal.isLive, exitCode: nil, endedUnseen: false, lastOutputAt: nil)
            record.name = Self.name(of: terminal)
            record.lastOutputAt = terminal.lastOutputAt
            record.lostAt = nil
            switch terminal.state {
            case .running, .unknown:
                record.wasRunning = true
                record.exitCode = nil
                record.endedUnseen = false
            case .exited(let code):
                // A terminal of ours first seen already ended (one that ended
                // before an upgrade, or on a server paired later) counts as
                // seen: only one recorded running and then seen ended is news.
                let endedAfterRunning = known[terminal.id].map(\.wasRunning) ?? false
                if shownHere {
                    record.endedUnseen = false
                } else if endedAfterRunning {
                    record.endedUnseen = true
                }
                record.wasRunning = false
                record.exitCode = code
            }
            next.append(record)
        }
        let listedIDs = Set(terminals.map(\.id))
        let keepsMissing = saysWhatBecame(pin)
        next += previous.filter { !listedIDs.contains($0.id) && ($0.lostAt != nil || keepsMissing) }
        let titled = Set(terminals.filter { Self.name(of: $0) == $0.title }.map(\.id))
        func lasting(_ records: [OwnRemoteTerminal]) -> [OwnRemoteTerminal] {
            records.map { record in
                var record = record
                record.lastOutputAt = nil
                if titled.contains(record.id) { record.name = "" }
                return record
            }
        }
        setOwn(pin, next, canWait: lasting(previous) == lasting(next))
        // Written on the first answer even when empty, so "never loaded on
        // this Mac" and "loaded, nothing of ours" stay distinct.
        if defaults.object(forKey: SettingsPreference.remoteOwnTerminalsKey) == nil { save() }
    }

    /// An agent's `batty.name`, else the description, else the title.
    nonisolated static func name(of terminal: TerminalInfo) -> String {
        RemoteAgentLabels.trimmed(terminal.labels[RemoteAgentLabels.nameKey].map(RemoteAgentLabels.strippingControls))
            ?? RemoteTerminalDescription.display(terminal.description)
            ?? terminal.title
    }

    /// The description the server last listed for a terminal; nil when it
    /// has none or the terminal isn't listed.
    func knownDescription(pin: String, terminalID: String) -> String? {
        snapshots[pin]?.shown.first { $0.id == terminalID }?.description
    }

    // MARK: - Device state

    private func loadOwnIfNeeded() {
        guard !loadedOwn else { return }
        loadedOwn = true
        guard let data = defaults.data(forKey: SettingsPreference.remoteOwnTerminalsKey),
              let saved = try? JSONDecoder().decode([String: [OwnRemoteTerminal]].self, from: data) else { return }
        let kept = saved.filter { !$0.value.isEmpty }
        if own != kept { own = kept }
    }

    /// `canWait`: only times and titles are new, which are saved once a minute
    /// at most.
    private func setOwn(_ pin: String, _ list: [OwnRemoteTerminal], canWait: Bool = false) {
        if own[pin, default: []] != list {
            own[pin] = list.isEmpty ? nil : list
            hasUnsaved = true
            if !canWait { return save() }
        }
        if hasUnsaved, Self.isDue(savedAt, every: Self.pace, at: uptime()) { save() }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(own) else { return }
        defaults.set(data, forKey: SettingsPreference.remoteOwnTerminalsKey)
        savedAt = uptime()
        hasUnsaved = false
    }

    // MARK: - Derived

    /// Every terminal on every paired server, classified. Rows for a server
    /// that hasn't answered since launch come from the remembered records.
    func listed() -> [Listed] {
        guard gateOpen() else { return [] }
        let open = openTabs()
        var all: [Listed] = []
        for server in servers() {
            let snapshot = snapshots[server.pin]
            let ownList = own[server.pin, default: []]
            let ownIDs = Set(ownList.map(\.id))
            let stale = snapshot?.status != .connected
            var terminals: [TerminalInfo] = if let snapshot, snapshot.lastSeen != nil {
                snapshot.shown
            } else {
                ownList.map(Self.placeholder)
            }
            let heldStale = Set(snapshot?.held.filter(\.isStale).map(\.terminal.id) ?? [])
            let lost = Dictionary(ownList.compactMap { record in record.lostAt.map { (record.id, $0) } }, uniquingKeysWith: { first, _ in first })
            if let snapshot, snapshot.lastSeen != nil {
                let listedIDs = Set(terminals.map(\.id))
                terminals += ownList.filter { $0.lostAt != nil && !listedIDs.contains($0.id) }.map(Self.placeholder)
            }
            let myKey = snapshot?.access?.deviceKeyHash
            let judged = snapshot?.lastSeen != nil && myKey != nil
            let agentNames = Dictionary(terminals.compactMap { terminal in
                RemoteNamedAgent.name(of: terminal, myKeyHash: myKey).map { (terminal.id, $0) }
            }, uniquingKeysWith: { first, _ in first })
            let newestAgents = Self.newestAgents(terminals, names: agentNames)
            let clockOffset = snapshot?.clockOffset ?? 0
            for listedTerminal in (snapshot?.order ?? RemoteTerminalOrder()).sorted(terminals) {
                let openTab = open.first { $0.pin == server.pin && $0.terminalID == listedTerminal.id }
                var terminal = listedTerminal
                // An open Tab's `metadata` frames are newer than the last poll.
                switch openTab?.terminalDescription {
                case .set(let text): terminal.description = text
                case .cleared: terminal.description = nil
                case nil: break
                }
                let lostAt = lost[terminal.id]
                // A lost terminal's placeholder has no creator to judge.
                let mine = if lostAt != nil {
                    true
                } else if judged {
                    RemoteTerminalOwnership.isOwn(terminal, myKeyHash: myKey, myClient: clientName)
                } else {
                    ownIDs.contains(terminal.id)
                }
                let unseen = ownList.first { $0.id == terminal.id }?.endedUnseen ?? false
                let group = RemoteTerminalGroups.classify(terminal, mine: mine, openHere: openTab != nil, endedUnseen: unseen,
                                                          isPromoted: Self.isPromoted(terminal, agentName: agentNames[terminal.id], myKeyHash: myKey))
                let disconnected = judged && lostAt == nil
                    && RemoteTerminalOwnership.listsAsDisconnected(terminal, myKeyHash: myKey, myClient: clientName, shownHere: openTab != nil)
                all.append(Listed(server: server, terminal: terminal, group: group, openTab: openTab, access: snapshot?.access,
                                  isStale: lostAt == nil && (stale || heldStale.contains(terminal.id)), lostAt: lostAt, isDisconnected: disconnected, agentName: agentNames[terminal.id],
                                  isListedEndedAgent: isListedEndedAgent(terminal, name: agentNames[terminal.id], newest: newestAgents, shownHere: openTab != nil,
                                                                          now: now().addingTimeInterval(clockOffset)),
                                  clockOffset: clockOffset))
            }
        }
        return all
    }

    /// Agent name → the id of the last one started with it.
    private static func newestAgents(_ terminals: [TerminalInfo], names: [String: String]) -> [String: String] {
        var newest: [String: TerminalInfo] = [:]
        for terminal in terminals {
            guard let name = names[terminal.id] else { continue }
            if let other = newest[name], (other.createdAt, other.id) > (terminal.createdAt, terminal.id) { continue }
            newest[name] = terminal
        }
        return newest.mapValues(\.id)
    }

    /// A Belfry before 0.4.5 doesn't say when it ended, so its last output counts.
    private func isListedEndedAgent(_ terminal: TerminalInfo, name: String?, newest: [String: String], shownHere: Bool, now: Date) -> Bool {
        guard let name, !terminal.isLive else { return false }
        if shownHere { return true }
        return newest[name] == terminal.id
            && now.timeIntervalSince(terminal.endedAt ?? terminal.lastOutputAt ?? terminal.createdAt) < Self.endedAgentStays
    }

    /// The disconnected terminals on every server, newest first. Rows of a
    /// server not reachable now stay in: a Reconnect still opens a Tab that
    /// waits for it.
    func disconnectedNewestFirst() -> [Listed] {
        RemoteTerminalOwnership.newestFirst(listed().filter(\.isDisconnected), info: \.terminal)
    }

    func serverRef(pin: String) -> RemoteServerRef? {
        servers().first { $0.pin == pin }
    }

    private static func placeholder(_ record: OwnRemoteTerminal) -> TerminalInfo {
        TerminalInfo(id: record.id, title: record.name, createdAt: record.lastOutputAt ?? .distantPast, lastOutputAt: record.lastOutputAt,
                     columns: 0, rows: 0, state: record.wasRunning ? .running : .exited(code: record.exitCode ?? 0))
    }

    struct Summary: Equatable {
        var active: Int
        var needsYou: Int
        var tint: RemoteTerminalsTint
        /// Own terminals waiting to be reconnected, spoken. `tint` counts only
        /// the ones in `dropped`.
        var disconnected = 0
    }

    /// What the toolbar item shows. An open remote Tab counts even before
    /// its server answers.
    func summary() -> Summary {
        guard gateOpen() else { return Summary(active: 0, needsYou: 0, tint: .plain) }
        let listed = listed().filter { $0.group.isActive }
        var keys = Set(listed.map { "\($0.server.pin)/\($0.terminal.id)" })
        let paired = Set(servers().map(\.pin))
        for tab in openTabs() where paired.contains(tab.pin) { keys.insert("\(tab.pin)/\(tab.terminalID)") }
        let needsYou = listed.filter { RemoteTerminalGroups.needsYou($0.terminal) && !$0.isListedEndedAgent }.count
        let agentFailed = listed.contains { entry in
            // Whoever started a named agent also ends it, and that exit code is never 0.
            guard entry.agentName == nil else { return false }
            if case .exited(let code) = entry.terminal.state, code != 0, RemoteTerminalGroups.isAgent(entry.terminal) { return true }
            return false
        }
        let hasDropped = listed.contains { $0.isDisconnected && !$0.isStale && dropped[$0.server.pin]?.contains($0.terminal.id) == true }
        return Summary(active: keys.count, needsYou: needsYou,
                       tint: RemoteTerminalGroups.tint(needsYou: needsYou, agentFailed: agentFailed, hasDropped: hasDropped),
                       disconnected: listed.filter(\.isDisconnected).count)
    }
}
