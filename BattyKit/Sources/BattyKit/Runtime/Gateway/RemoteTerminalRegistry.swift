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
        /// This app started it.
        var isMine = false
        /// The name its row is sorted by, which stays while a list is open.
        var sortName = ""
        /// `ServerSnapshot.clockOffset`.
        var clockOffset: TimeInterval = 0

        var section: RemoteTerminalSection { openTab == nil ? .disconnected : .connected }

        /// One that ended asks for nothing any more, except where the toolbar
        /// item counts it: the list must show what the item's color means.
        var needsYou: Bool {
            RemoteTerminalGroups.needsYou(terminal) && (terminal.isLive || group.isActive && agentName == nil)
        }

        var place: RemoteTerminalPlace {
            if needsYou { return .needsYou }
            return terminal.isLive ? .running : .ended
        }

        /// What Forget All Ended forgets. It leaves agents alone: forgetting deletes
        /// the output, which whoever started them may still read.
        var isForgottenWithAll: Bool {
            !terminal.isLive && openTab == nil && agentName == nil
                && (lostAt != nil || isMine && access?.offers(.forget, on: terminal) == true)
        }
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
    /// All refreshes of event hooks that are on their way. Tests await them before they change what
    /// the server has: a list from before that can land last.
    @ObservationIgnored private(set) var eventTasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastEvent = 0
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

    /// Nil where no server pushes its list, as in most tests.
    @ObservationIgnored private let data: (any RemoteDataSubscribing)?
    @ObservationIgnored private let noteInfo: @MainActor (String, ServerInfo) -> Void
    /// Pin → its pushed list, where one is worth a connection (`updateFeeds`).
    /// While it is live the server isn't asked for its list.
    @ObservationIgnored private(set) var feeds: [String: RemoteTerminalListFeed] = [:]
    /// How many popovers show the list.
    @ObservationIgnored private var openLists = 0
    /// Pin → the newest list that came by its feed.
    @ObservationIgnored private var newestPushed: [String: RemoteTerminalListFeed.Order] = [:]
    /// Pin → a list with nothing new but what `onlyActivity` names. With no list open
    /// nobody sees them, so they wait for the minute's timer.
    @ObservationIgnored private var heldBack: [String: RemoteTerminalListFeed.List] = [:]
    /// The servers whose feed wasn't live when something was changed there: its
    /// first list can be older than the change.
    @ObservationIgnored private var changedMeanwhile: Set<String> = []
    @ObservationIgnored private var skipsNextList: Set<String> = []
    /// Pin → the wait for a feed that was lost, for tests to await. The server
    /// is only asked after it, so a restart in place changes no row.
    @ObservationIgnored private(set) var returnTasks: [String: Task<Void, Never>] = [:]
    /// Pin → the question about this Mac's rights, for tests to await.
    @ObservationIgnored private(set) var rightsTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var rightsAskedAt: [String: TimeInterval] = [:]
    /// Pin → the question whether the server pushes its list by now, for tests to await.
    @ObservationIgnored private(set) var infoTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var infoAskedAt: [String: TimeInterval] = [:]
    /// Pin → when it was asked because it had reconnected (`askForNews`).
    @ObservationIgnored private var newsAskedAt: [String: TimeInterval] = [:]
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
    /// Called when the pins of `pollablePins()`, the open Tabs or a server's
    /// capabilities may have changed. A closed Tab can take one poll. May write
    /// observed state, so never from `updateFeeds()`.
    @ObservationIgnored var onPinsChecked: (@MainActor () -> Void)?
    /// Whether a server is asked for its capabilities though it pushes its list,
    /// because it lacks one that a newer Belfry has.
    @ObservationIgnored var wantsInfo: (@MainActor (String) -> Bool)?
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
    /// How long a server may take to make a terminal after the create's caller
    /// gave up, in seconds. A list asked for sooner can come too early to name it.
    static let createSettles: TimeInterval = 30
    /// How long a lost feed may take to come back before the server is asked.
    static let feedReturns: Duration = .seconds(10)
    /// How often a server is asked for what a feed doesn't tell: this Mac's
    /// rights, and whether an older one pushes its list by now. In seconds.
    static let rarely: TimeInterval = 600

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
        clientName: String = BelfryTerminalTags.currentClientName,
        data: (any RemoteDataSubscribing)? = nil,
        noteInfo: @escaping @MainActor (String, ServerInfo) -> Void = { _, _ in }
    ) {
        self.data = data
        self.noteInfo = noteInfo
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
        // First: without the last server the gate is closed.
        forgetUnpairedAsks()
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
    /// something of ours; the poll ends itself once nothing is left. Call it
    /// whenever that may have changed: the feeds go by it too. From events
    /// only, since `onPinsChecked` may write observed state.
    func startPollIfNeeded() {
        onPinsChecked?()
        updateFeeds()
        askForUnknownCapabilities()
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
                self.askForUnknownCapabilities()
                if !pins.isEmpty { await self.look(at: pins, isMinute: true) }
                guard !Task.isCancelled else { return }
                if self.pollablePins().isEmpty {
                    self.pollTask = nil
                    self.onPinsChecked?()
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
        stopFeeds()
        for task in missingTasks.values { task.cancel() }
        missingTasks = [:]
        (turns, orderedAt, missingAskedAt) = ([:], [:], [:])
        if hasUnsaved { save() }
        clearDrops()
        if !snapshots.isEmpty { snapshots = [:] }
        endErrorSetAt = [:]
        if !endErrors.isEmpty { endErrors = [:] }
        onPinsChecked?()
    }

    func noteWake() {
        guard gateOpen() else { return }
        onWake?()
        clearDrops()
        for task in returnTasks.values { task.cancel() }
        returnTasks = [:]
        let pins = servers().map(\.pin)
        askWhetherPushing(pins)
        refreshForEvent(pins)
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

    /// Whether this terminal is counted while it runs, though it
    /// isn't ours: it asks for the user, or it is an agent with a name.
    private static func isPromoted(_ terminal: TerminalInfo, agentName: String?, myKeyHash: String?) -> Bool {
        mayBePromoted(terminal, myKeyHash: myKeyHash) && (agentName != nil || RemoteTerminalGroups.needsYou(terminal))
    }

    /// A program in one of our terminals made it, and it can be opened here.
    private static func mayBePromoted(_ terminal: TerminalInfo, myKeyHash: String?) -> Bool {
        RemoteTerminalOwnership.isStartedFromMine(terminal, myKeyHash: myKeyHash) && terminal.isAttachable
    }

    /// For the popover's `.task`: every paired server now, then every 15
    /// seconds until cancelled. One that pushes its list is asked once.
    func refreshWhileOpen() async {
        guard gateOpen() else { return }
        openLists += 1
        updateFeeds()
        defer {
            openLists -= 1
            updateFeeds()
        }
        askWhetherPushing(servers().map(\.pin))
        await refresh(pins: servers().map(\.pin))
        while !Task.isCancelled {
            await clock.sleep(for: Self.openInterval)
            guard !Task.isCancelled, gateOpen() else { return }
            await look(at: servers().map(\.pin), isMinute: false)
        }
    }

    /// What a timer does: asks each server, but not one that pushes its list, or
    /// whose feed was lost a moment ago. One that pushes it is asked now and then:
    /// a grant that shows this Mac no other terminals closes no connection, and a
    /// change that the server forgot to push would never show.
    private func look(at pins: [String], isMinute: Bool) async {
        var asked: [String] = []
        for pin in pins where returnTasks[pin] == nil {
            let isDue = rightsTasks[pin] == nil && Self.isDue(rightsAskedAt[pin], every: Self.rarely, at: uptime())
            // Only a list read from now on can name the terminal of a create without an answer.
            if feeds[pin]?.isLive == true, unanswered[pin] == nil, !isDue {
                tick(pin, isMinute: isMinute)
            } else {
                asked.append(pin)
            }
        }
        if !asked.isEmpty { await refresh(pins: asked) }
    }

    // MARK: - Pushed lists

    /// Subscribes where the list is worth a connection: with the list open at
    /// every server that pushes it, otherwise only where a Tab is open anyway
    /// or a terminal may ask for the user. Writes nothing observed: a view's
    /// `task` calls it (`refreshWhileOpen`), and can begin inside a layout pass.
    private func updateFeeds() {
        guard let data, gateOpen() else { return }
        let servers = servers()
        for pin in feeds.keys where !servers.contains(where: { $0.pin == pin }) { dropFeed(pin) }
        let tabbed = Set(openTabs().map(\.pin))
        let mode: RemoteTerminalListFeed.Mode = openLists > 0 ? .open : .closed
        for server in servers {
            let pin = server.pin
            guard pushesList(pin), openLists > 0 || tabbed.contains(pin) || mayAsk(pin: pin) else {
                // One that the server ended stays, to remember when.
                if feeds[pin]?.isEnded == false { dropFeed(pin) }
                continue
            }
            if let feed = feeds[pin] {
                feed.setMode(mode)
                feed.retryIfDue()
            } else {
                feeds[pin] = RemoteTerminalListFeed(server: server, mode: mode, data: data, clock: clock) { [weak self] event in
                    self?.receive(event, pin: pin)
                }
            }
        }
    }

    private func pushesList(_ pin: String) -> Bool {
        capabilities(pin)?.contains(RemoteTerminalListFeed.capability) == true
    }

    private func dropFeed(_ pin: String) {
        feeds.removeValue(forKey: pin)?.cancel()
        returnTasks.removeValue(forKey: pin)?.cancel()
        heldBack[pin] = nil
        changedMeanwhile.remove(pin)
        skipsNextList.remove(pin)
    }

    private func stopFeeds() {
        for pin in feeds.keys { dropFeed(pin) }
        for task in returnTasks.values { task.cancel() }
        for task in rightsTasks.values { task.cancel() }
        for task in infoTasks.values { task.cancel() }
        (returnTasks, rightsTasks, infoTasks) = ([:], [:], [:])
        (rightsAskedAt, infoAskedAt, newsAskedAt, newestPushed) = ([:], [:], [:], [:])
    }

    private func receive(_ event: RemoteTerminalListFeed.Event, pin: String) {
        switch event {
        case .live:
            returnTasks.removeValue(forKey: pin)?.cancel()
            // An update of the server ends the connection.
            askForNews(of: pin)
            guard changedMeanwhile.remove(pin) != nil else { return askForRights(pin) }
            skipsNextList.insert(pin)
            refreshForEvent([pin])
        case .list(let list, let onlyActivity):
            if skipsNextList.remove(pin) != nil { return }
            if onlyActivity, openLists == 0, snapshots[pin]?.status == .connected {
                heldBack[pin] = list
            } else {
                take(list, pin: pin)
            }
        case .lost:
            skipsNextList.remove(pin)
            returnTasks[pin]?.cancel()
            returnTasks[pin] = Task { [weak self, clock] in
                await clock.sleep(uptime: Self.feedReturns)
                guard !Task.isCancelled, let self else { return }
                returnTasks[pin] = nil
                guard serverRef(pin: pin) != nil, feeds[pin]?.isLive != true else { return }
                await refresh(pins: [pin])
            }
        }
    }

    private func take(_ list: RemoteTerminalListFeed.List, pin: String, isMinute: Bool = false) {
        guard newestPushed[pin].map({ $0 < list.order }) ?? true else { return }
        newestPushed[pin] = list.order
        take(list.terminals, pin: pin, asOf: list.asOf, isMinute: isMinute)
    }

    /// The server said nothing new, or only what `onlyActivity` names. All that goes
    /// by the clock and not by a list goes on, and asks for no list.
    private func tick(_ pin: String, isMinute: Bool) {
        // Before the answer, for example after a wake, nobody knows whether it is there.
        guard feeds[pin]?.isReading == false, let snapshot = snapshots[pin], snapshot.status == .connected else { return }
        clearEndError(pin: pin)
        if let list = heldBack[pin] {
            take(list, pin: pin, isMinute: isMinute)
        } else {
            take(snapshot.terminals, pin: pin, isMinute: isMinute)
        }
    }

    /// A list doesn't say what this Mac may do, and a new connection can mean a change.
    private func askForRights(_ pin: String) {
        rightsTasks[pin]?.cancel()
        rightsAskedAt[pin] = uptime()
        let calls = calls()
        rightsTasks[pin] = Task { [weak self] in
            let device = try? await RemoteTerminalQuery.device(calls, GatewayServerTarget(pin: pin)).get()
            guard !Task.isCancelled, let self else { return }
            rightsTasks[pin] = nil
            guard gateOpen(), serverRef(pin: pin) != nil else { return }
            guard let device else {
                rightsAskedAt[pin] = nil
                return
            }
            var snapshot = snapshots[pin] ?? ServerSnapshot()
            let access = RemoteServerAccess(server: nil, device: device, clientName: clientName)
            noteAccess(pin, access)
            guard snapshot.access != access else { return }
            snapshot.access = access
            // Without the key nothing told which terminals are ours.
            updateOwn(pin: pin, in: snapshot)
            snapshots[pin] = snapshot
            noteDrops(answered: [pin])
            logSummary()
            startPollIfNeeded()
        }
    }

    /// A server can be updated while Batty runs.
    private func askWhetherPushing(_ pins: [String]) {
        guard data != nil else { return }
        let time = uptime()
        for pin in pins where !pushesList(pin) || wantsInfo?(pin) == true {
            guard Self.isDue(infoAskedAt[pin], every: Self.rarely, at: time) else { continue }
            askForInfo(pin)
        }
    }

    /// A reconnected server may be a newer one, so it doesn't wait as long as the others. At most
    /// once a minute, whatever it answers: a connection can come and go all the time.
    private func askForNews(of pin: String) {
        let time = uptime()
        guard wantsInfo?(pin) == true, Self.isDue(newsAskedAt[pin], every: Self.pace, at: time) else { return }
        newsAskedAt[pin] = time
        askForInfo(pin)
    }

    /// The list of paired servers has no capabilities of one that was paired by another program, and
    /// nothing else would bring them before the next wake or launch.
    private func askForUnknownCapabilities() {
        guard data != nil, gateOpen() else { return }
        let time = uptime()
        for pin in pollablePins() where capabilities(pin) == nil && Self.isDue(infoAskedAt[pin], every: Self.rarely, at: time) {
            askForNews(of: pin)
        }
    }

    /// One that is paired again is a new one: what it offers is unknown, however lately it was asked.
    private func forgetUnpairedAsks() {
        let paired = Set(servers().map(\.pin))
        for (pin, task) in infoTasks where !paired.contains(pin) {
            task.cancel()
            infoTasks[pin] = nil
        }
        infoAskedAt = infoAskedAt.filter { paired.contains($0.key) }
        newsAskedAt = newsAskedAt.filter { paired.contains($0.key) }
    }

    private func askForInfo(_ pin: String) {
        guard infoTasks[pin] == nil else { return }
        infoAskedAt[pin] = uptime()
        let calls = calls()
        infoTasks[pin] = Task { [weak self] in
            let info = await RemoteTerminalQuery.info(calls, GatewayServerTarget(pin: pin))
            guard !Task.isCancelled, let self else { return }
            infoTasks[pin] = nil
            guard gateOpen(), serverRef(pin: pin) != nil else { return }
            guard let info else {
                infoAskedAt[pin] = nil
                return
            }
            noteInfo(pin, info)
            onPinsChecked?()
            updateFeeds()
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

    /// The terminal as its server last listed it, with this Mac's access there.
    /// Nil also when the list is old: the server isn't connected now.
    func known(pin: String, terminalID: String) -> (info: TerminalInfo, access: RemoteServerAccess)? {
        guard let snapshot = snapshots[pin], snapshot.status == .connected, let access = snapshot.access,
              let info = snapshot.terminals.first(where: { $0.id == terminalID }) else { return nil }
        return (info, access)
    }

    /// The labels from the server's last listing of this terminal.
    func placementLabels(pin: String, terminalID: String) -> [String: String]? {
        snapshots[pin]?.shown.first { $0.id == terminalID }?.placementLabels
    }

    /// After a disconnect, close, End or Forget this Mac performed.
    func noteChanged(pin: String) {
        guard gateOpen() else { return }
        let requestedAt = endErrorSequence
        if feeds[pin]?.isLive == false { changedMeanwhile.insert(pin) }
        refreshForEvent([pin], endErrorsThrough: requestedAt)
    }

    /// `endErrorsThrough`: nil for those noted by the time it runs.
    private func refreshForEvent(_ pins: [String], endErrorsThrough startedAt: Int? = nil) {
        lastEvent += 1
        let id = lastEvent
        let task = Task { [weak self] in
            await self?.refresh(pins: pins, endErrorsThrough: startedAt ?? self?.endErrorSequence ?? 0)
            self?.eventTasks[id] = nil
        }
        eventTasks[id] = task
        eventTask = task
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
        let targets = listed().filter(\.isForgottenWithAll)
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
        /// The list, if the feed's `read` brought it.
        var read: RemoteTerminalListFeed.List?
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
    /// was asked for, which its answers clear; a later one stays. One that
    /// pushes its list doesn't wait for the others, which can be away.
    private func refresh(pins: [String], endErrorsThrough startedAt: Int) async {
        let live = pins.filter { feeds[$0]?.isLive == true }
        guard !live.isEmpty else { return await ask(pins, endErrorsThrough: startedAt) }
        let others = pins.filter { !live.contains($0) }
        await withTaskGroup(of: Void.self) { group in
            for pins in live.map({ [$0] }) + [others] {
                group.addTask { await self.ask(pins, endErrorsThrough: startedAt) }
            }
        }
    }

    private func ask(_ pins: [String], endErrorsThrough startedAt: Int) async {
        guard !pins.isEmpty, gateOpen() else { return }
        loadOwnIfNeeded()
        forgetUnpairedCreates()
        let askedAt = uptime()
        let calls = calls()
        let waiting = waitingPins()
        let (feeds, newestBefore) = (feeds, newestPushed)
        let results = await withTaskGroup(of: Loaded.self) { group in
            for pin in pins {
                let target = GatewayServerTarget(pin: pin)
                let feed = feeds[pin]
                group.addTask {
                    async let answer = Self.list(feed, calls, target)
                    async let device = try? RemoteTerminalQuery.device(calls, target).get()
                    let (list, read) = await answer
                    var answered = RemoteTerminalQuery.isAnswer(list)
                    // Without a sign-in the list was never asked for. A Tab that
                    // waits can say so once its server is back.
                    if case .failure(.signInRequired(let needed)) = list, !needed.isTemporary, waiting.contains(pin) {
                        answered = await RemoteTerminalQuery.answersInfo(calls, target)
                    }
                    return Loaded(pin: pin, terminals: list, device: await device, answered: answered, read: read)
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
        guard !Task.isCancelled, gateOpen() else {
            // Whoever asked is gone, for example with the list closed. Their feeds
            // took these answers, though, and only tell what is new after them.
            for result in results { if let read = result.read { take(read, pin: result.pin) } }
            return
        }
        let names = Dictionary(servers().map { ($0.pin, $0.name) }, uniquingKeysWith: { first, _ in first })
        let open = openTabs()
        for result in results {
            apply(result, newestBefore: newestBefore[result.pin], serverName: names[result.pin] ?? "", open: open)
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

    /// By the feed if it is live, else as from any server.
    private nonisolated static func list(_ feed: RemoteTerminalListFeed?, _ calls: any GatewayCalling, _ target: GatewayServerTarget) async
        -> (Result<[TerminalInfo], GatewayCallError>, RemoteTerminalListFeed.List?) {
        if let read = await feed?.read() { return (.success(read.terminals), read) }
        return (await RemoteTerminalQuery.terminals(calls, target), nil)
    }

    /// A list that `pin` sent by itself, whole, at any time and however often.
    /// It counts at once. What it leads to keeps the pace it has with the poll.
    /// `asOf`: the server's clock when it read the list. `isMinute`: from the poll.
    func take(_ terminals: [TerminalInfo], pin: String, asOf: Date? = nil, isMinute: Bool = false) {
        guard gateOpen(), serverRef(pin: pin) != nil else { return }
        loadOwnIfNeeded()
        let time = uptime()
        let isTurn = isMinute || snapshots[pin]?.status != .connected || Self.isDue(turns[pin], every: Self.pace, at: time)
        if isTurn {
            turns[pin] = time
            onAnswered?(pin)
        }
        var snapshot = snapshots[pin] ?? ServerSnapshot()
        if let asOf { setClock(of: &snapshot, asOf) }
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

    /// `newestBefore`: the newest pushed list when it was asked for.
    private func apply(_ result: Loaded, newestBefore: RemoteTerminalListFeed.Order?, serverName: String, open: [OpenRemoteTab]) {
        let pin = result.pin
        var snapshot = snapshots[pin] ?? ServerSnapshot()
        let before = snapshot.status
        let access = result.device.map { RemoteServerAccess(server: nil, device: $0, clientName: clientName) }
        if let access {
            snapshot.access = access
            rightsAskedAt[pin] = uptime()
            noteAccess(pin, access)
        }
        switch result.terminals {
        case .success(let terminals):
            let isNewest = if let read = result.read { newestPushed[pin].map { $0 < read.order } ?? true } else { newestPushed[pin] == newestBefore }
            if isNewest {
                if let read = result.read {
                    newestPushed[pin] = read.order
                    setClock(of: &snapshot, read.asOf)
                }
                land(terminals, in: &snapshot, pin: pin, open: open, isAsked: true)
            } else {
                // The server sent another one meanwhile.
                updateOwn(pin: pin, in: snapshot)
            }
            feeds[pin]?.setPaused(false)
        case .failure where feeds[pin]?.isLive == true:
            // Its feed is back meanwhile.
            break
        case .failure(let error):
            let mapped = RemoteTerminalError(error, operation: .list, serverName: serverName)
            logger.notice("terminals failed on \(pin.prefix(8), privacy: .public): \(mapped.kind.rawValue, privacy: .public)")
            snapshot.status = mapped.category == .needsSignIn ? .signInRequired : .unreachable(lastSeen: snapshot.lastSeen)
            // The second time, so that after a wake the gateway still notices the
            // network by itself. From then on the poll finds the server again, but
            // never a helper that is gone: only a feed that isn't paused starts it.
            if case .unreachable = snapshot.status, case .unreachable = before {
                if case .gatewayUnavailable = error { break }
                feeds[pin]?.setPaused(true)
            }
        }
        if snapshots[pin] != snapshot { snapshots[pin] = snapshot }
        if case .unreachable = before, snapshot.status == .connected { askWhetherPushing([pin]) }
    }

    /// Lists come a moment after they were read, in whole seconds: ages shouldn't
    /// move back and forth for that.
    private func setClock(of snapshot: inout ServerSnapshot, _ asOf: Date) {
        let offset = asOf.timeIntervalSince(now())
        if abs(offset - snapshot.clockOffset) > 2 { snapshot.clockOffset = offset }
    }

    /// `isAsked`: a refresh asked for it, so its rows are put in order anew.
    private func land(_ terminals: [TerminalInfo], in snapshot: inout ServerSnapshot, pin: String, open: [OpenRemoteTab], isAsked: Bool) {
        let last = snapshot
        heldBack[pin] = nil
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
        snapshot.order.note(snapshot.shown, looksAgain: looksAgain, renames: openLists == 0)
        updateOwn(pin: pin, terminals: terminals, myKeyHash: snapshot.access?.deviceKeyHash, open: open)
    }

    /// After new rights: the list is the same.
    private func updateOwn(pin: String, in snapshot: ServerSnapshot) {
        guard snapshot.lastSeen != nil else { return }
        updateOwn(pin: pin, terminals: snapshot.terminals, myKeyHash: snapshot.access?.deviceKeyHash, open: openTabs())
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

    /// The same for the folder on the server.
    func knownFolder(pin: String, terminalID: String) -> String? {
        snapshots[pin]?.shown.first { $0.id == terminalID }?.workingDirectory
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
            let clockOffset = snapshot?.clockOffset ?? 0
            let order = snapshot?.order ?? RemoteTerminalOrder()
            for listedTerminal in order.sorted(terminals) {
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
                                  isMine: mine, sortName: agentNames[terminal.id] ?? order.name(of: listedTerminal), clockOffset: clockOffset))
            }
        }
        return all
    }

    /// The disconnected terminals on every server, newest first. Rows of a
    /// server not reachable now stay in: a Reconnect still opens a Tab that
    /// waits for it.
    func disconnectedNewestFirst() -> [Listed] {
        RemoteTerminalOwnership.newestFirst(listed().filter(\.isDisconnected), info: \.terminal)
    }

    /// Whether a row has to say which server it is on.
    var hasSeveralServers: Bool { servers().count > 1 }

    /// The paired servers in their order, while remote terminals are on.
    func pairedServers() -> [RemoteServerRef] { gateOpen() ? servers() : [] }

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
        let needsYou = listed.filter(\.needsYou).count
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
