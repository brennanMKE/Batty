// ServerEntry.swift

import AppKit
import BattyXPCCore
import Foundation
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ServerEntry")

public nonisolated enum ServerStopReason: Equatable, Sendable {
    case requested
    case terminalClosed
}

public nonisolated enum ServerEntryState: Equatable, Sendable {
    /// The command was typed, or a shared server is waiting, and nothing listens yet.
    case starting
    /// `pid` is nil when the listener belongs to another user.
    case listening(pid: pid_t?)
    case stopping
    case stopped(exitCode: Int?, reason: ServerStopReason)
    /// Exited without a Stop. Exit 0 displays as "Exited (0)".
    case crashed(exitCode: Int?)

    public var isRunning: Bool {
        switch self {
        case .starting, .listening, .stopping: true
        case .stopped, .crashed: false
        }
    }
}

/// One tracked server in the app-wide `ServerRegistry`: watches one port
/// (listener scan, HTTP probe) and drives Stop and Restart through its
/// `ServerBackend`.
@MainActor
@Observable
public final class ServerEntry {
    public static let tickInterval: Duration = .seconds(1)
    static let probeEveryTicks = 5

    public let id = UUID()
    public let port: UInt16
    public private(set) var url: URL
    /// The `https://<host>.<tailnet>.ts.net[:port]/` URL while the port is
    /// served on the tailnet (`TailnetSharing`); nil otherwise.
    public internal(set) var tailnetURL: URL? {
        didSet {
            if oldValue != tailnetURL { (backend as? InProcessServerBackend)?.setTailnetURL(tailnetURL) }
        }
    }
    /// The tailnet URL is served by a mapping Batty found and didn't make,
    /// so Batty never turns it off.
    public internal(set) var isTailnetAdopted = false
    /// Why the last tailnet share or stop failed, in the tool's words.
    public internal(set) var tailnetError: String?
    /// True while a tailnet share or stop runs for this entry.
    public internal(set) var isTailnetBusy = false
    public private(set) var backend: ServerBackend
    public private(set) var state: ServerEntryState
    public private(set) var listenerPid: pid_t?
    public private(set) var lastExitCode: Int?
    public private(set) var httpStatus: Int?
    public private(set) var isResponding: Bool?
    public private(set) var recoveredCommandLine: String?
    /// Why Stop and Restart won't signal the listener, when it isn't
    /// provably this entry's server (for example a process from another Tab
    /// that holds the port).
    public private(set) var stopRefusal: String?
    /// Whose process the listener is; nil for a shared server.
    public private(set) var listenerSource: ServerListenerSource?
    /// A program on the port that isn't this server.
    public private(set) var portHolder: ServerPortHolder?
    /// The ports the command listens on while `port` itself is quiet.
    public private(set) var otherPorts: [UInt16] = []
    /// The in-app server's facts, copied on each tick.
    public private(set) var servingFacts: ServingFacts?
    /// Why the last in-app Restart failed.
    public private(set) var lastError: String?

    private let controller = PaneLifecycleController()
    public var lifecyclePhase: PaneLifecyclePhase { controller.phase }

    @ObservationIgnored private let clock: SchedulingClock
    /// When Batty last started the server: creation, then each Restart,
    /// `replaceBackend` or reused start (#0756).
    @ObservationIgnored public private(set) var startedAt: Date
    @ObservationIgnored private let scanner: PortListenerScanning
    @ObservationIgnored private let probe: HTTPProbing
    @ObservationIgnored private let commandLineProvider: @MainActor (pid_t) -> String?
    @ObservationIgnored private let signaller: ProcessSignalling
    @ObservationIgnored private let processTable: ProcessTableReading
    @ObservationIgnored var stopBounds: StopBounds
    @ObservationIgnored private let opener: @MainActor (URL) -> Void
    /// Makes a terminal backend in a new terminal Pane, for Restart when
    /// there is no terminal to type into. Set by the store.
    @ObservationIgnored public var makeTerminalBackend: ((_ command: String, _ workingDirectory: String?) -> ServerBackend?)?

    /// The Servers list row's name, from `--name`.
    public var customName: String?
    /// The Process Status Pane watching this server's listener.
    @ObservationIgnored public var processStatusPaneID: UUID?
    /// True until the first listener opens the Process Status Pane
    /// (`server start` without `--no-process-view`).
    @ObservationIgnored public var wantsProcessStatus = false
    /// The pid Batty last pinned the Process Status Pane to. Stop closes
    /// that Pane only while it still watches this pid.
    @ObservationIgnored var processStatusPinnedPid: pid_t?
    /// Called after a Stop succeeded, before the entry finishes. Restart
    /// never calls it. `closingTerminal` is the value that Stop was called
    /// with.
    @ObservationIgnored var onStopped: ((ServerEntry, _ closingTerminal: Bool) -> Void)?
    /// The Panes and Tabs the last Stop closed, for the stop reply.
    @ObservationIgnored public internal(set) var closedOnStop = ServerStopClosures()
    /// The Process Status Pane Batty closed as the entry left the list,
    /// for the unshare reply.
    @ObservationIgnored public internal(set) var closedOnRemove: UUID?
    /// The folder and engine of a `server serve` entry. The store sets it
    /// right after `registerServer`, with no suspension in between, and
    /// never changes it.
    @ObservationIgnored public internal(set) var served: (root: String, engine: ServeEngine)?
    /// The command Batty typed for a photon entry, one string per argument,
    /// the program first. Set together with `served`.
    @ObservationIgnored var photonArguments: [String]?
    /// `serve --open` with photon: open the URL once the listener appears.
    @ObservationIgnored public var opensBrowserOnFirstListener = false
    /// Called from a tick when the listener changes to a found pid.
    @ObservationIgnored public var onListenerChange: ((ServerEntry, pid_t) -> Void)?

    /// The Pane `server start` was called from; Restart splits a new
    /// terminal Pane from it once the old terminal is gone.
    @ObservationIgnored public var anchorPaneID: UUID?
    /// Called once the entry is no longer running and no Stop or Restart is
    /// in flight. The registry removes the entry.
    @ObservationIgnored var onFinished: (@MainActor (ServerEntry) -> Void)?

    /// False when the creator builds the backend's terminal after this
    /// content is set up, and calls `startBackend()` itself.
    @ObservationIgnored private let startsBackendOnSetUp: Bool
    @ObservationIgnored private var backendStarted = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var stopTask: Task<String?, Never>?
    /// Stops and Restarts asked for and not done yet; each runs after the one
    /// before it.
    @ObservationIgnored private var pendingOperations = 0
    @ObservationIgnored private var stopCount = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var tickCount = 0
    /// Processes that held the port before the command was typed.
    @ObservationIgnored private var earlierHolders: Set<ProcessStamp> = []
    /// Listeners from outside the terminal that were taken for the server,
    /// such as Docker's, which one process does for every container.
    @ObservationIgnored private var acceptedElsewhere: Set<ProcessStamp> = []
    /// Something answered on the port before the command was typed.
    @ObservationIgnored private var answeredBeforeTyping = false
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var finishedDuringStop = false
    @ObservationIgnored private var stateWaiters: [UUID: (predicate: (ServerEntryState) -> Bool, continuation: CheckedContinuation<ServerEntryState, Never>)] = [:]

    public init(
        port: UInt16,
        url: URL? = nil,
        backend: ServerBackend,
        clock: SchedulingClock = SystemClock(),
        scanner: PortListenerScanning = SystemPortListenerScanner(),
        probe: HTTPProbing? = nil,
        commandLineProvider: @escaping @MainActor (pid_t) -> String? = { try? ProcessInspector.commandLine(pid: $0).get() },
        signaller: ProcessSignalling = SystemProcessSignaller(),
        processTable: ProcessTableReading = SystemProcessTable(),
        stopBounds: StopBounds = StopBounds(),
        opener: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
        startsBackendOnSetUp: Bool = true
    ) {
        self.startsBackendOnSetUp = startsBackendOnSetUp
        self.port = port
        self.url = url ?? URL(string: "http://127.0.0.1:\(port)/")!
        self.backend = backend
        self.state = .starting
        self.clock = clock
        self.startedAt = clock.now
        self.scanner = scanner
        self.probe = probe ?? URLSessionHTTPProbe()
        self.commandLineProvider = commandLineProvider
        self.signaller = signaller
        self.processTable = processTable
        self.stopBounds = stopBounds
        self.opener = opener
    }

    // MARK: - Lifecycle

    public func setUp(visible: Bool) {
        let result = controller.apply(.setUp(visible: visible))
        guard case .applied(_, let to) = result else { return }
        if startsBackendOnSetUp { startBackend() }
        if to == .active { startTicks() }
    }

    public func startBackend() {
        guard !backendStarted, controller.phase != .tornDown else { return }
        backendStarted = true
        backend.start(events: { [weak self] in self?.receive($0) })
    }

    public func tearDown() {
        guard case .applied = controller.apply(.tearDown) else { return }
        stopTicks()
        stopTask?.cancel()
        stopTask = nil
        (backend as? InProcessServerBackend)?.stopServing()
        let shouldStop = backend.stopsOnTearDown && !(backend is InProcessServerBackend)
        let decision = shouldStop ? backend.stopDecision(listenerPid: listenerPid, table: processTable) : .nothing
        backend.detach()
        if case .signal(let plan) = decision {
            let signaller = signaller
            let clock = clock
            let bounds = stopBounds
            let check = Self.recheck(plan, table: processTable)
            stopTask = Task {
                _ = await ProcessGroupStopper.stop(plan.target, signaller: signaller, clock: clock, bounds: bounds, check: check)
                return nil
            }
        } else if case .refused(let reason) = decision {
            logger.error("teardown stop on port \(self.port, privacy: .public) refused: \(reason, privacy: .public)")
        }
        resolveAllWaiters()
    }

    private func startTicks() {
        generation += 1
        task?.cancel()
        let clock = clock
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.performTick()
                await clock.sleep(for: Self.tickInterval)
            }
        }
    }

    private func stopTicks() {
        generation += 1
        task?.cancel()
        task = nil
    }

    // MARK: - Ticks

    func performTick() async {
        guard controller.phase == .active else { return }
        let generationAtStart = generation
        tickCount += 1
        let tick = tickCount

        if backend.kind == .terminal, !backend.isAvailable, state != .stopped(exitCode: nil, reason: .terminalClosed) {
            receive(.terminalGone)
            return
        }
        if let inProcess = backend as? InProcessServerBackend {
            let facts = inProcess.servingFacts
            if servingFacts != facts { servingFacts = facts }
            if inProcess.isServing, state == .starting { setState(.listening(pid: nil)) }
            return
        }
        guard state.isRunning, state != .stopping else { return }
        (backend as? TerminalTabServerBackend)?.noteForeground(table: processTable)

        let wasListening = listenerPid != nil
        let listeners: [pid_t]
        if let pid = listenerPid, listenerSource != .other, await scanner.isListening(pid: pid, port: port) {
            listeners = [pid]
        } else {
            listeners = await scanner.listeners(port: port)
        }
        guard isCurrent(generationAtStart), state.isRunning, state != .stopping else { return }
        let choice = await choose(among: listeners)
        guard isCurrent(generationAtStart), state.isRunning, state != .stopping else { return }
        let found = choice.pid
        setPortHolder(choice.holder)
        if otherPorts != choice.otherPorts { otherPorts = choice.otherPorts }
        if portHolder != nil, found == nil, state == .listening(pid: nil) { setState(.starting) }

        if let found {
            if listenerPid != found || listenerSource != choice.source {
                let isNewPid = listenerPid != found
                recordListener(found, source: choice.source)
                if isNewPid { onListenerChange?(self, found) }
            } else if stopRefusal != nil {
                refreshStopRefusal()
            }
            if state != .listening(pid: found) {
                setState(.listening(pid: found))
            }
        } else if wasListening {
            listenerPid = nil
            listenerSource = nil
            stopRefusal = nil
            if case .listening = state { setState(.starting) }
            if requiresOwnListener, isResponding == true { isResponding = false }
        }

        if found == nil, requiresOwnListener || portHolder != nil { return }
        let justBecameListening = !wasListening && found != nil
        if justBecameListening || state == .starting || tick % Self.probeEveryTicks == 1 {
            await runProbe(generationAtStart)
        }
    }

    /// `photon` binds the port itself, so any other program on the port, and
    /// whatever it answers, isn't this server.
    private var requiresOwnListener: Bool { served?.engine == .photon }

    /// A listener counts for a photon entry when it descends from the
    /// terminal's shell, or runs with the arguments Batty typed. `photon` in
    /// a tmux that the shell started is not a descendant.
    private func countsAsServer(_ pid: pid_t) -> Bool {
        guard requiresOwnListener, pid != listenerPid else { return true }
        if (backend as? TerminalTabServerBackend)?.ownsListener(pid, table: processTable) == true { return true }
        guard let photonArguments, let arguments = processTable.arguments(of: pid), !arguments.isEmpty else { return false }
        return arguments.dropFirst() == photonArguments.dropFirst()
    }

    private struct ListenerChoice {
        var pid: pid_t?
        var source: ServerListenerSource?
        var holder: pid_t?
        var otherPorts: [UInt16] = []
    }

    /// Which of the port's listeners is this server. For a command that Batty
    /// typed: one that descends from its terminal; else one that came after
    /// the typing, while the command runs and listens nowhere else (Docker,
    /// tmux), or when the terminal's shell can't be found.
    private func choose(among listeners: [pid_t]) async -> ListenerChoice {
        guard let terminal = backend as? TerminalTabServerBackend, !requiresOwnListener else {
            return ListenerChoice(pid: listeners.first(where: countsAsServer))
        }
        let view = terminal.portView(listeners: listeners, table: processTable)
        if let own = view.ownListener { return ListenerChoice(pid: own, source: .terminal) }
        let stamps = Dictionary(uniqueKeysWithValues: Set(listeners).compactMap { pid in processTable.record(of: pid).map { (pid, $0.stamp) } })
        earlierHolders.formIntersection(stamps.values)
        if terminal.isWaitingToType { earlierHolders.formUnion(stamps.values) }
        let candidate = terminal.isWaitingToType ? nil : listeners.first { pid in stamps[pid].map { !earlierHolders.contains($0) } ?? true }
        if !view.isShellKnown {
            return ListenerChoice(pid: candidate, source: candidate.map { _ in .unknown }, holder: candidate == nil ? listeners.first : nil)
        }
        guard view.isCommandRunning else { return ListenerChoice(holder: listeners.first) }
        let others = await scanner.listeningPorts(of: view.jobPids).subtracting([port]).sorted()
        guard others.isEmpty, let candidate else { return ListenerChoice(holder: listeners.first, otherPorts: others) }
        if let stamp = stamps[candidate] { acceptedElsewhere.insert(stamp) }
        return ListenerChoice(pid: candidate, source: .other)
    }

    private func setPortHolder(_ pid: pid_t?) {
        if pid == portHolder?.pid { return }
        portHolder = pid.map { ServerPortHolder(pid: $0, name: ServerEntryDisplay.holderName(commandLineProvider($0))) }
    }

    /// The listener among `listeners` that is this server's, before a new
    /// start or share on its port.
    func ownListener(among listeners: [pid_t]) -> pid_t? {
        if let listenerPid, listeners.contains(listenerPid) { return listenerPid }
        guard let terminal = backend as? TerminalTabServerBackend else { return listeners.first(where: countsAsServer) }
        return terminal.portView(listeners: listeners, table: processTable).ownListener ?? listeners.first { pid in
            processTable.record(of: pid).map { acceptedElsewhere.contains($0.stamp) } ?? false
        }
    }

    /// False when Batty can't tell whose a listener is.
    var isShellKnown: Bool {
        (backend as? TerminalTabServerBackend)?.portView(listeners: [], table: processTable).isShellKnown ?? true
    }

    /// Uses `new` from now on for probing, copying and opening.
    func updateURL(_ new: URL) {
        guard new != url else { return }
        url = new
        httpStatus = nil
        isResponding = nil
    }

    private func recordListener(_ pid: pid_t, source: ServerListenerSource? = nil) {
        listenerPid = pid
        listenerSource = source
        if backend.kind == .external { recoveredCommandLine = commandLineProvider(pid) }
        refreshStopRefusal()
    }

    /// Takes a listener the caller already found (`server share`), so the
    /// first reply is `listening`, not `starting`. Skips `onListenerChange`:
    /// the caller handles its own Process Status Pane. The first tick then
    /// finds the same pid and reports no change.
    func adoptListener(_ pid: pid_t) {
        guard state == .starting, controller.phase != .tornDown else { return }
        recordListener(pid)
        setState(.listening(pid: pid))
    }

    private func refreshStopRefusal() {
        let refusal: String?
        // Stop ends the terminal's own job and leaves this listener alone.
        if listenerSource == .other {
            refusal = nil
        } else if case .refused(let reason) = backend.stopDecision(listenerPid: listenerPid, table: processTable) {
            refusal = reason
        } else {
            refusal = nil
        }
        if refusal != stopRefusal {
            if let refusal { logger.info("port \(self.port, privacy: .public): Stop unavailable: \(refusal, privacy: .public)") }
            stopRefusal = refusal
        }
    }

    /// Re-reads the process table before each signal.
    private static func recheck(_ plan: StopPlan, table: ProcessTableReading) -> () -> StopCheck {
        { ServerJobResolver.check(plan, snapshot: table.snapshot(), selfPid: table.selfPid) }
    }

    private func isCurrent(_ generationAtStart: Int) -> Bool {
        controller.phase == .active && generation == generationAtStart
    }

    private func runProbe(_ generationAtStart: Int) async {
        let probed = url
        let result = await probe.probe(probed)
        // A proxy can answer for a server that isn't up.
        var ownResult = result
        if state == .starting, listenerPid == nil, !isOwnAddress(probed) {
            ownResult = await probe.probe(URL(string: "http://127.0.0.1:\(port)/")!)
        }
        guard isCurrent(generationAtStart), probed == url else { return }
        var isAnswering = false
        if case .answered = ownResult { isAnswering = true }
        if listenerPid == nil {
            if !isAnswering {
                answeredBeforeTyping = false
            } else if (backend as? TerminalTabServerBackend)?.isWaitingToType == true {
                answeredBeforeTyping = true
            }
            if answeredBeforeTyping { return }
        }
        switch result {
        case .answered(let status):
            httpStatus = status
            isResponding = true
        case .noResponse:
            if isResponding == true { isResponding = false }
        }
        if isAnswering, state == .starting, listenerPid == nil { setState(.listening(pid: nil)) }
    }

    private func isOwnAddress(_ url: URL) -> Bool {
        URLSessionHTTPProbe.isLoopback(host: url.host) && (url.port ?? (url.scheme == "https" ? 443 : 80)) == Int(port)
    }

    // MARK: - Events

    func receive(_ event: ServerBackendEvent) {
        switch event {
        case .commandFinished(let code):
            lastExitCode = code
            if state == .stopping {
                // The stop itself says when everything is gone.
                finishedDuringStop = true
                return
            }
            listenerPid = nil
            listenerSource = nil
            stopRefusal = nil
            if stopRequested {
                finishedDuringStop = true
                setState(.stopped(exitCode: code, reason: .requested))
            } else if state.isRunning {
                setState(.crashed(exitCode: code))
            }
        case .terminalGone:
            listenerPid = nil
            stopRefusal = nil
            setState(.stopped(exitCode: nil, reason: .terminalClosed))
        case .shellReady:
            (backend as? TerminalTabServerBackend)?.pinShell(table: processTable)
        case .commandNotTyped:
            if state.isRunning, state != .stopping { setState(.stopped(exitCode: nil, reason: .requested)) }
        }
    }

    // MARK: - Actions (event origin)

    public var canStop: Bool {
        backend.canStop && stopRefusal == nil && state.isRunning && state != .stopping
    }

    public var canRestart: Bool {
        guard stopRefusal == nil else { return false }
        return backend.canRestart || (backend.command != nil && makeTerminalBackend != nil)
    }

    /// Stops the server, after any Stop or Restart already in flight. The
    /// task's value says why it failed; nil once the server is stopped.
    @discardableResult
    public func stop(closingTerminal: Bool = false) -> Task<String?, Never> {
        stopCount += 1
        return enqueue { entry in
            entry.stopSignal = nil
            guard entry.backend.canStop else { return nil }
            guard entry.state.isRunning else { return nil }
            guard await entry.performStop() else { return entry.lastOperationError }
            entry.onStopped?(entry, closingTerminal)
            return nil
        }
    }

    /// Stops what runs and types the command again, or `launch` in its
    /// place, which is kept only once the stop succeeded. A Stop that comes
    /// in later wins.
    @discardableResult
    public func restart(replacing launch: ServerLaunch? = nil) -> Task<String?, Never> {
        if stopTask == nil, state == .starting, listenerPid == nil,
           let terminal = backend as? TerminalTabServerBackend, terminal.replaceWaitingCommand(with: launch) {
            stopSignal = nil
            lastOperationError = nil
            beginStarting()
            return Task { nil }
        }
        let stopCountAtRequest = stopCount
        return enqueue { entry in
            entry.stopSignal = nil
            guard entry.backend.canRestart || entry.backend.command != nil else { return nil }
            return await entry.performRestart(replacing: launch, isSuperseded: { entry.stopCount != stopCountAtRequest }) ? nil : entry.lastOperationError
        }
    }

    private func enqueue(_ operation: @escaping (ServerEntry) async -> String?) -> Task<String?, Never> {
        let previous = stopTask
        pendingOperations += 1
        let task = Task { [weak self] () -> String? in
            await withTaskCancellationHandler { _ = await previous?.value } onCancel: { previous?.cancel() }
            guard let self else { return nil }
            let error = self.controller.phase == .tornDown ? nil : await operation(self)
            self.pendingOperations -= 1
            if self.pendingOperations == 0 {
                self.stopTask = nil
                self.notifyIfFinished()
            }
            return error
        }
        stopTask = task
        return task
    }

    public func openInBrowser() {
        opener(url)
    }

    private func notifyIfFinished() {
        guard !state.isRunning, stopTask == nil, controller.phase != .tornDown else { return }
        onFinished?(self)
    }

    /// The in-flight Stop or Restart, for tests and the XPC
    /// replies.
    public func awaitPendingWork() async {
        _ = await stopTask?.value
    }

    /// The signal Batty's last Stop or Restart sent that ended the process;
    /// nil when it had nothing to signal.
    @ObservationIgnored public private(set) var stopSignal: Int32?

    /// Why the last Stop or Restart failed; nil when it didn't.
    @ObservationIgnored public private(set) var lastOperationError: String?

    private func fail(_ message: String) -> Bool {
        logger.error("port \(self.port, privacy: .public): \(message, privacy: .public)")
        lastOperationError = message
        return false
    }

    /// False when the server was not stopped; `lastOperationError` then says
    /// why.
    @discardableResult
    func performStop() async -> Bool {
        lastOperationError = nil
        guard backend.canStop else { return true }
        guard state.isRunning, state != .stopping else { return true }
        if let stopRefusal { return fail("stop refused: \(stopRefusal)") }
        if let inProcess = backend as? InProcessServerBackend {
            inProcess.stopServing()
            stopRequested = true
            setState(.stopped(exitCode: nil, reason: .requested))
            return true
        }
        guard let terminal = backend as? TerminalTabServerBackend else { return await performListenerStop() }

        let resumeState = state
        switch await stopJobs(of: terminal) {
        case nil:
            let left = await scanner.listeners(port: port).filter { pid in
                processTable.record(of: pid).map { !$0.isZombie } ?? false && !terminal.ownsListener(pid, table: processTable)
            }
            setPortHolder(left.first)
            otherPorts = []
            listenerPid = nil
            listenerSource = nil
            stopRequested = true
            if state.isRunning { setState(.stopped(exitCode: lastExitCode, reason: .requested)) }
            return true
        case let message?:
            stopRequested = false
            if state == .stopping { setState(resumeState) }
            return fail(message)
        }
    }

    /// Stop for a server with neither a terminal nor a server inside Batty.
    private func performListenerStop() async -> Bool {
        let plan: StopPlan
        switch backend.stopDecision(listenerPid: listenerPid, table: processTable) {
        case .nothing:
            stopRequested = true
            setState(.stopped(exitCode: lastExitCode, reason: .requested))
            return true
        case .refused(let reason):
            stopRefusal = reason
            return fail("stop refused: \(reason)")
        case .signal(let value):
            plan = value
        }
        let resumeState = state
        stopRequested = true
        setState(.stopping)
        if let message = await signal(plan, bounds: stopBounds) {
            stopRequested = false
            if state == .stopping { setState(resumeState) }
            return fail(message)
        }
        listenerPid = nil
        if state == .stopping { setState(.stopped(exitCode: lastExitCode, reason: .requested)) }
        return true
    }

    /// Bounds for every job after the first, so that a whole stop ends
    /// before the `batty` command stops waiting for it.
    private static let laterStopBounds = StopBounds(interrupt: .seconds(2), terminate: .seconds(1))
    private static let maxStopRounds = 3
    /// How long the terminal may take to show the job of a command that was
    /// just typed, or its shell after a job ended.
    private static let settleBound: Duration = .seconds(2)

    /// How long after a Restart began the shell's prompt may still take, so
    /// that the answer comes before the `batty` command stops waiting for it.
    private static let promptBound: Duration = .seconds(17)

    /// Ends the jobs of the server's terminal and returns nil once nothing
    /// of it runs any more, or says why that isn't so.
    private func stopJobs(of terminal: TerminalTabServerBackend) async -> String? {
        var planned: [StopPlan] = []
        var listeners = listenerSource == .other ? [] : listenerPid.map { [$0] } ?? []
        var rounds = 0
        var settled: Duration = .zero
        var looksAgain = terminal.mayRunAnotherCommand
        finishedDuringStop = false
        while true {
            switch terminal.terminalStatus(listeners: listeners, planned: planned, finished: finishedDuringStop, table: processTable) {
            case .waiting:
                if terminal.cancelWaitingCommand() { return nil }
                return "stop failed: the command was just typed; try again"
            case .refused(let reason):
                if planned.isEmpty, !listeners.isEmpty { stopRefusal = reason }
                return "stop refused: \(reason)"
            case .busy(let program):
                return "stop refused: \(program) runs in this server's terminal, and Batty didn't start it"
            case .idle where planned.isEmpty || finishedDuringStop || !looksAgain:
                if !planned.isEmpty, !finishedDuringStop { terminal.expectLateFinish() }
                return nil
            case .idle:
                looksAgain = false
                await clock.sleep(for: stopBounds.pollInterval)
            case .settling:
                if settled >= Self.settleBound { return nil }
                if state != .stopping { setState(.stopping) }
                await clock.sleep(for: stopBounds.pollInterval)
                settled += stopBounds.pollInterval
            case .jobs(let plans):
                if rounds == Self.maxStopRounds { return "stop failed: \(describe(plans[0])) still runs in this server's terminal" }
                rounds += 1
                _ = terminal.cancelWaitingCommand()
                looksAgain = terminal.mayRunAnotherCommand
                settled = .zero
                stopRequested = true
                if state != .stopping { setState(.stopping) }
                for plan in plans where !planned.contains(where: { $0.target == plan.target }) { planned.append(plan) }
                for plan in plans {
                    if let message = await signal(plan, bounds: rounds == 1 && plan == plans[0] ? stopBounds : Self.laterStopBounds) { return message }
                    if state != .stopping { return nil }
                }
                listeners = await scanner.listeners(port: port).filter { terminal.ownsListener($0, table: processTable) }
            }
            if Task.isCancelled { return "stop failed: cancelled" }
            // Its Tab was closed meanwhile.
            if state != .stopping { return nil }
        }
    }

    /// Ends one job; nil once it is gone.
    private func signal(_ plan: StopPlan, bounds: StopBounds) async -> String? {
        let name = describe(plan)
        let outcome = await ProcessGroupStopper.stop(plan.target, signaller: signaller, clock: clock, bounds: bounds, check: Self.recheck(plan, table: processTable))
        logger.info("stop on port \(self.port, privacy: .public): \(String(describing: outcome), privacy: .public)")
        switch outcome {
        case .exited(let signal): stopSignal = signal
        case .killed: stopSignal = SIGKILL
        case .alreadyGone: break
        case .survived: return "stop failed: \(name) is still running"
        case .notPermitted: return "stop failed: \(name) belongs to another user; press Control-C in its terminal"
        case .refused(let reason): return "stop refused: \(reason)"
        }
        return nil
    }

    private func describe(_ plan: StopPlan) -> String {
        let pid: pid_t
        switch plan.target {
        case .processGroup(let group): pid = processTable.record(of: group) == nil ? plan.members.map(\.pid).min() ?? group : group
        case .processTree(let root): pid = root
        }
        return processTable.record(of: pid)?.label ?? "pid \(pid)"
    }

    /// False when nothing was started again; `lastOperationError` then says
    /// why.
    @discardableResult
    func performRestart(replacing launch: ServerLaunch? = nil, isSuperseded: () -> Bool = { false }) async -> Bool {
        lastOperationError = nil
        if let inProcess = backend as? InProcessServerBackend {
            if inProcess.isServing { inProcess.stopServing() }
            do {
                try await inProcess.resumeServing()
            } catch {
                if lastError != error.message { lastError = error.message }
                setState(.stopped(exitCode: nil, reason: .requested))
                return false
            }
            guard controller.phase != .tornDown else {
                inProcess.stopServing()
                return false
            }
            if lastError != nil { lastError = nil }
            beginStarting()
            return true
        }
        if let stopRefusal { return fail("stop refused: \(stopRefusal)") }
        let begin = (uptime: clock.uptime, moment: ShellSpawnBaseline.now())
        if state.isRunning {
            guard await performStop() else { return false }
        }
        if let terminal = backend as? TerminalTabServerBackend { await waitForPrompt(of: terminal, since: begin, isSuperseded: isSuperseded) }
        let holders = await heldBeforeTyping()
        if isSuperseded() { return fail("restart failed: the server was stopped meanwhile") }
        guard controller.phase != .tornDown else { return false }
        if let terminal = backend as? TerminalTabServerBackend, terminal.isAvailable {
            guard terminal.shellTakesInput(table: processTable) else {
                return fail("restart failed: the server stopped, but its terminal isn't at a prompt, so the command wasn't typed")
            }
            if let launch { update(command: launch.command, workingDirectory: launch.workingDirectory) }
            guard terminal.rerun() else {
                return fail("restart failed: the server stopped, but its terminal didn't take the command")
            }
        } else if let command = launch?.command ?? backend.command, let factory = makeTerminalBackend,
                  let replacement = factory(command, launch.map(\.workingDirectory) ?? backend.workingDirectory) {
            replaceBackend(replacement)
        } else {
            return fail("restart failed: there is no terminal to run the command in")
        }
        beginStarting()
        earlierHolders = holders
        return true
    }

    /// Returns once the shell is in front. A program that its prompt runs is
    /// waited for however slow it is, up to `promptBound`; any other gets the
    /// moment that the terminal may take to settle.
    private func waitForPrompt(of terminal: TerminalTabServerBackend, since begin: (uptime: Duration, moment: ShellSpawnBaseline), isSuperseded: () -> Bool) async {
        var waited: Duration = .zero
        while terminal.isAvailable, !isSuperseded(), !Task.isCancelled, controller.phase != .tornDown, !terminal.shellTakesInput(table: processTable) {
            if waited >= Self.settleBound,
               clock.uptime - begin.uptime >= Self.promptBound || !terminal.frontProgramStarted(after: begin.moment, table: processTable) { return }
            await clock.sleep(for: stopBounds.pollInterval)
            waited += stopBounds.pollInterval
        }
    }

    /// Who holds the port right before the command is typed again. Docker's
    /// listener may still be there from the last run, and may hold it for the
    /// next one.
    private func heldBeforeTyping() async -> Set<ProcessStamp> {
        let stamps = await scanner.listeners(port: port).compactMap { processTable.record(of: $0)?.stamp }
        return Set(stamps).subtracting(acceptedElsewhere)
    }

    /// Swaps in a new backend and starts it, as `server start` on a port
    /// a shared entry holds while nothing listens, or whose terminal is gone.
    public func replaceBackend(_ replacement: ServerBackend) {
        backend.detach()
        backend = replacement
        (replacement as? InProcessServerBackend)?.setTailnetURL(tailnetURL)
        if backendStarted {
            replacement.start(events: { [weak self] in self?.receive($0) })
        }
        beginStarting()
    }

    private func update(command: String, workingDirectory: String?) {
        (backend as? TerminalTabServerBackend)?.update(command: command, workingDirectory: workingDirectory)
    }

    private func beginStarting() {
        startedAt = clock.now
        stopRequested = false
        stopRefusal = nil
        finishedDuringStop = false
        listenerPid = nil
        listenerSource = nil
        portHolder = nil
        otherPorts = []
        earlierHolders = []
        answeredBeforeTyping = false
        httpStatus = nil
        isResponding = nil
        setState(.starting)
    }

    // MARK: - State waiters

    private func setState(_ new: ServerEntryState) {
        guard state != new else { return }
        state = new
        for (id, waiter) in stateWaiters where waiter.predicate(new) {
            stateWaiters.removeValue(forKey: id)
            waiter.continuation.resume(returning: new)
        }
        notifyIfFinished()
    }

    private func resolveAllWaiters() {
        let waiters = stateWaiters
        stateWaiters.removeAll()
        for waiter in waiters.values { waiter.continuation.resume(returning: state) }
    }

    /// Resolves with the first state matching `predicate`, now or on a later
    /// write; also resolves (with the current state) on teardown or when the
    /// awaiting task is cancelled.
    public func waitForState(_ predicate: @escaping (ServerEntryState) -> Bool) async -> ServerEntryState {
        if predicate(state) || controller.phase == .tornDown { return state }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: state)
                } else {
                    stateWaiters[id] = (predicate, continuation)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let waiter = self.stateWaiters.removeValue(forKey: id) else { return }
                waiter.continuation.resume(returning: self.state)
            }
        }
    }
}

/// What a Stop closed (#0755).
public struct ServerStopClosures: Equatable, Sendable {
    public var paneIDs: [UUID] = []
    public var tabIDs: [UUID] = []
    public var removedBellCount = 0
    public var removedUnreadBellCount = 0

    public init(paneIDs: [UUID] = [], tabIDs: [UUID] = [], removedBellCount: Int = 0, removedUnreadBellCount: Int = 0) {
        self.paneIDs = paneIDs
        self.tabIDs = tabIDs
        self.removedBellCount = removedBellCount
        self.removedUnreadBellCount = removedUnreadBellCount
    }
}
