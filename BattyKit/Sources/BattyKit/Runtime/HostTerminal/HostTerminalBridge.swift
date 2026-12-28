// HostTerminalBridge.swift

import Foundation
import GhosttyTerminal
import HostProtocol
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostTerminalBridge")

/// What the bridge needs from the surface side. `InMemoryTerminalSession` in
/// production; a recording stand-in in tests, because its test initializer
/// is internal to its package. `receiveReplay` parses earlier output with
/// the surface's replies to queries in it dropped inside libghostty.
/// `discardPendingOutput` drops what isn't parsed yet, before a replay of
/// the whole screen takes its place.
nonisolated protocol HostSurfaceSink: AnyObject, Sendable {
    @discardableResult func discardPendingOutput() -> Int
    func receive(_ data: Data)
    func receiveReplay(_ data: Data)
    func finish(exitCode: UInt32, runtimeMilliseconds: UInt64)
    @discardableResult func waitForPendingOutput() -> Bool
}

extension InMemoryTerminalSession: HostSurfaceSink {}

/// Set once the app has decided to quit, so closing surfaces on the way out
/// detaches Terminal Sessions instead of ending them.
public nonisolated enum HostTerminalLifecycle {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var terminating = false

    static var isTerminating: Bool {
        lock.withLock { terminating }
    }

    public static func markTerminating() {
        setTerminating(true)
    }

    /// Cleared only by `HostQuitSequence`, when a quit didn't happen.
    static func setTerminating(_ value: Bool) {
        lock.withLock { terminating = value }
    }

    /// At launch: when Keep terminals running is on,
    /// registers the BattyHost agent if macOS has no registration yet, then
    /// connects and runs the restore pass, which ends with `restoreComplete`.
    /// Otherwise nothing looks the helper up, so launchd never starts it.
    @MainActor
    public static func connectIfEnabled(defaults: UserDefaults = .standard, store: AppStateStore = .shared) {
        launch(bundleIdentifier: Bundle.main.bundleIdentifier, defaults: defaults, agent: { HostAgentController() }) {
            HostQuitGuard.shared.setOptIn(true)
            HostRestart.reportPreviousRestart()
            HostClientStatusModel.shared.observe()
            HostClient.shared.start()
            HostSessionPersistence.shared.startPersisting(store: store)
            store.hostRestore.run(client: .shared, store: store, layoutWasDamaged: HostSessionPersistence.shared.launchReadWasDamaged, endedRecord: .app())
        }
    }

    /// At the app's first line: asks a running helper to check now whether
    /// its executable was replaced, so an update's re-exec overlaps the
    /// app's launch (#0962). Same gate as ``connectIfEnabled(defaults:store:)``.
    /// The notification never starts a helper. Returns whether it posted.
    @MainActor @discardableResult
    public static func nudgeIfEnabled(defaults: UserDefaults = .standard, bundleIdentifier: String? = Bundle.main.bundleIdentifier, nudge: (() -> Void)? = nil) -> Bool {
        guard SettingsPreference.hostTerminalsEnabled(defaults: defaults, bundleIdentifier: bundleIdentifier) else { return false }
        (nudge ?? HostClient.postCheckNudge)()
        return true
    }

    /// Registers the BattyHost agent once when the setting resolves on and
    /// macOS has no registration yet, then connects. Returns whether it
    /// connected. A failed or unapproved registration still connects: Tabs
    /// fall back to the in-process PTY or `.exec`, with no new UI.
    @MainActor @discardableResult
    static func launch(
        bundleIdentifier: String?,
        defaults: UserDefaults,
        agent makeAgent: () -> any HostAgentControlling,
        connect: () -> Void
    ) -> Bool {
        guard SettingsPreference.hostTerminalsEnabled(defaults: defaults, bundleIdentifier: bundleIdentifier) else { return false }
        let agent = makeAgent()
        let registers = agent.isEmbedded && agent.state == .notRegistered
        logger.notice("host agent status=\(String(describing: agent.state), privacy: .public) embedded=\(agent.isEmbedded, privacy: .public) action=\(registers ? "register" : "none", privacy: .public)")
        if registers { agent.register() }
        connect()
        return true
    }
}

/// What happened to the program a Tab was started or restored with. A shell
/// that took its place in the Tab is never meant.
nonisolated enum HostProgramEvent: Sendable, Equatable {
    /// The helper has it, and its end will be told.
    case attached
    /// `isLate`: it had ended before the Tab was attached, or attached again,
    /// and nobody knows when.
    case exited(status: Int32, isLate: Bool)
    /// Nothing more is heard of it. `mayRun` when a helper held it.
    case lost(mayRun: Bool, pid: Int32?)
}

/// Joins one Tab's `.inMemory` surface to a ``TerminalTransport``. The
/// surface calls `handleWrite`/`handleResize` from its own threads, and the
/// transport delivers events on its queue, so state is lock-guarded.
nonisolated final class HostTerminalBridge: @unchecked Sendable {
    enum Mode: Sendable, Equatable {
        case start
        case reattach
        /// Rebuilt from the layout snapshot at launch: waits for
        /// ``resolveRestore(_:)`` before starting or attaching.
        case restore
    }

    /// What the restore pass found in the helper for a restored Tab.
    enum RestoreOutcome: Sendable, Equatable {
        /// Running: attach, replay, then live.
        case attach
        /// Exited while Batty was gone: replay, say so once, `forget` it,
        /// then start a fresh shell in the same Tab.
        case exited(status: Int32)
        /// The helper doesn't have it: a fresh shell.
        case fresh
    }

    private struct Viewport: Equatable {
        var cols: UInt16
        var rows: UInt16
        var xpixel: UInt16
        var ypixel: UInt16
    }

    private enum Action {
        case start
        case attach
    }

    /// After this many bytes go to the surface, the transport's queue waits
    /// for the parser, so a fast producer stalls instead of piling up.
    static let backpressureChunk = 256 * 1024

    let tabID: UUID
    private let lock = NSLock()
    private var currentMode: Mode
    private var transport: any TerminalTransport
    /// A PTY in this process, used once if the helper can't be reached
    /// before anything ran, so the Tab still gets a shell.
    private let fallback: (@Sendable () -> any TerminalTransport)?
    private var inputs: HostSpawnInputs
    private var sink: (any HostSurfaceSink)?
    private var started = false
    private var closed = false
    /// Set only by ``detach()``, together with `closed`.
    private var detached = false
    /// Input held until `acceptsInput`, in order.
    private var pendingInput = Data()
    /// Separate from `started`: set once the transport has started and the
    /// held input is on its way, so no later write can overtake it.
    private var acceptsInput = false
    /// Input sent to a helper that hasn't answered yet, for the fallback's
    /// shell; nil once it has, or when there is no fallback.
    private var unconfirmedInput: Data?
    private var bytesSinceWait = 0
    private var viewport: Viewport?
    private var restoreOutcome: RestoreOutcome?
    /// False for a restored Tab when the helper couldn't be asked: its program
    /// may still run there.
    private var restoreIsAnswered = true
    private var restartAfterExit = false
    private var receivedOutput = false
    /// Output came since the last attach, so an exit now has just happened.
    private var heardProgram = false
    /// The Tab's program is gone or out of reach, and another one runs here.
    private var programReplaced = false
    private var onProgramEvent: (@Sendable (HostProgramEvent) -> Void)?
    /// Bumped on every start or attach; events from an earlier one (a
    /// transport given up for the fallback) are ignored.
    private var generation = 0
    /// libghostty wants a whole screen in one replay write, and the helper
    /// sends it in chunks, so they collect here until `.attached`.
    private var pendingSnapshot = Data()
    /// Set while the transport attaches a Tab that has a screen already
    /// (#1175): the next snapshot replaces it.
    private var replacesScreen = false
    /// The generation whose attach was answered and drawn. The helper sends a
    /// snapshot only as the answer to an attach, so one that comes after this
    /// is a whole new screen and replaces the one there.
    private var attachedGeneration: Int?
    private var awaitsScreen: Bool
    /// A restored Tab that hasn't been shown only listens: it is attached, its
    /// output is read for alerts and thrown away, and the helper keeps it for
    /// the first showing.
    private enum Listening {
        case none
        /// Until `.attached`. A size that comes meanwhile waits for it, so there
        /// is never more than one attach without an answer.
        case attaching
        case on
    }
    private var listening = Listening.none
    /// Called once, when the listening attach is answered or given up.
    private var listenDone: (@Sendable (_ listens: Bool) -> Void)?
    /// The Tab that listened is attached again, to be drawn. What still comes
    /// before the new snapshot was sent before it, so the snapshot has it too.
    private var rejoining = false
    private var scanner = TerminalAlertScanner()
    private var alerts: TerminalAlertRelay?
    private var onMissedAlerts: (@Sendable (MissedAlerts?) -> Void)?
    /// A restored Tab's first answer from the helper is still to come.
    private var awaitsMissedAlerts: Bool
    /// The replay of a restored Tab is on its way through the parser; the
    /// number says which one, since a reconnect replaces it.
    private var parsesScreen = false
    private var screenParse = 0

    /// Waits for the parser here, not on the transport's queue: every Tab
    /// shares that one, and the end of a replay needs the main thread, which
    /// an alert can hold and which itself waits for the transport at a quit.
    static let screenParseQueue = DispatchQueue(label: "\(Logging.subsystem).restored-screen", qos: .userInitiated)

    init(tabID: UUID, inputs: HostSpawnInputs, transport: any TerminalTransport, mode: Mode = .start, fallback: (@Sendable () -> any TerminalTransport)? = nil) {
        self.tabID = tabID
        self.inputs = inputs
        self.transport = transport
        self.currentMode = mode
        self.awaitsScreen = mode == .restore
        self.awaitsMissedAlerts = mode == .restore
        self.fallback = fallback
        self.unconfirmedInput = fallback == nil ? nil : Data()
    }

    deinit {
        // Once detached, a terminal in the helper is no longer this bridge's
        // to end. After `close()` it closes again: a start that was already
        // past its `closed` check can have reached the transport since.
        if !HostTerminalLifecycle.isTerminating, !(detached && transport.keepsRunningAfterQuit) {
            transport.close()
        }
        alerts?.close()
        listenDone?(false)
    }

    /// A live bridge and the `InMemoryTerminalSession` its surface uses.
    static func makeLive(tabID: UUID, inputs: HostSpawnInputs, transport: any TerminalTransport, mode: Mode = .start, fallback: (@Sendable () -> any TerminalTransport)? = nil) -> (HostTerminalBridge, InMemoryTerminalSession) {
        let bridge = HostTerminalBridge(tabID: tabID, inputs: inputs, transport: transport, mode: mode, fallback: fallback)
        let session = InMemoryTerminalSession(
            write: { [weak bridge] data in bridge?.handleWrite(data) },
            resize: { [weak bridge] viewport in bridge?.handleResize(viewport) }
        )
        bridge.setSink(session)
        return (bridge, session)
    }

    var mode: Mode {
        lock.withLock { currentMode }
    }

    /// True for a restored Tab until the text it had is on its surface, or
    /// until there is none to wait for (a new shell, a failure): meanwhile
    /// its empty screen says nothing about its program.
    var awaitsRestoredScreen: Bool {
        lock.withLock { awaitsScreen }
    }

    func setSink(_ sink: any HostSurfaceSink) {
        lock.withLock { self.sink = sink }
    }

    /// Called on the transport's queue, with no lock held.
    func observeProgram(_ handler: @escaping @Sendable (HostProgramEvent) -> Void) {
        lock.withLock { onProgramEvent = handler }
    }

    /// `announce` is called when `takeAlerts` has something, and must only
    /// queue. Notifications come from here for as long as the Tab lives, since
    /// libghostty drops some; bells only while it isn't drawn.
    func observeAlerts(clock: any SchedulingClock = SystemClock(), _ announce: @escaping @Sendable () -> Void) {
        let relay = TerminalAlertRelay(clock: clock, announce: announce)
        lock.withLock { alerts = relay }
    }

    func takeAlerts() -> [TerminalAlert] {
        lock.withLock { alerts }?.take() ?? []
    }

    /// `handler` gets what rang while Batty wasn't attached: once for a restored
    /// Tab, with nil when it is nothing or can't be known, and again only after
    /// a lost connection. Called with no lock held; it must only queue.
    func observeMissedAlerts(_ handler: @escaping @Sendable (MissedAlerts?) -> Void) {
        lock.withLock { onMissedAlerts = handler }
    }

    private func tellMissedAlerts(_ missed: MissedAlerts?) {
        let handler = lock.withLock { () -> (@Sendable (MissedAlerts?) -> Void)? in
            guard missed != nil || awaitsMissedAlerts else { return nil }
            awaitsMissedAlerts = false
            return onMissedAlerts
        }
        handler?(missed)
    }

    private func tellProgram(_ event: HostProgramEvent) {
        let handler = lock.withLock { programReplaced ? nil : onProgramEvent }
        handler?(event)
    }

    /// The process the helper runs or ran for the Tab's program; nil when
    /// this process holds it, or another one took its place.
    var programPID: pid_t? {
        lock.withLock { programReplaced || !transport.keepsRunningAfterQuit ? nil : transport }?.startedPID
    }

    /// New Pane/Session ids before the first resize spawns the shell.
    func updateInputs(_ update: (inout HostSpawnInputs) -> Void) {
        lock.withLock { update(&inputs) }
    }

    /// The running shell's pid, from the helper or the in-process PTY.
    var shellPID: pid_t? {
        lock.withLock { transport }.shellPID
    }

    /// Follows the active transport, so a fallback swap to the in-process
    /// PTY turns it false.
    var keepsRunningAfterQuit: Bool {
        lock.withLock { transport }.keepsRunningAfterQuit
    }

    var keepsAllInput: Bool {
        lock.withLock { transport }.keepsAllInput
    }

    var isStarted: Bool {
        lock.withLock { started }
    }

    /// Nothing runs for this Tab: it was never shown and has nothing to attach
    /// to. False while the helper hasn't said what it holds.
    var holdsNoProgram: Bool {
        lock.withLock {
            guard !started else { return false }
            switch currentMode {
            case .start: return true
            case .reattach: return false
            case .restore:
                switch restoreOutcome {
                case .fresh, .exited: return restoreIsAnswered
                case .attach, nil: return false
                }
            }
        }
    }

    /// True once the helper was unreachable and the Tab moved to a PTY in
    /// this process.
    var isOnFallback: Bool {
        lock.withLock { fallbackUsed }
    }

    private var fallbackUsed = false

    /// The helper, or the fallback, has reported anything. The waiting line
    /// is only for a Tab that shows nothing else.
    private var hasEvents = false
    private var showsWaiting = false

    func handleWrite(_ data: Data) {
        lock.withLock {
            guard !closed else { return }
            if acceptsInput {
                sendLocked(data)
            } else {
                pendingInput.append(data)
            }
        }
    }

    /// Under the lock, so writes keep their order and none goes to a
    /// transport that was just given up. `sendInput` only enqueues.
    private func sendLocked(_ data: Data) {
        guard !data.isEmpty else { return }
        unconfirmedInput?.append(data)
        transport.sendInput(data)
    }

    /// The transport of `current` has started: sends what was held, then
    /// lets writes through. Not while a shell that had exited is replayed;
    /// the new shell gets that input.
    private func openInput(generation current: Int) {
        lock.withLock {
            guard current == generation, !closed, !restartAfterExit else { return }
            sendLocked(pendingInput)
            pendingInput = Data()
            acceptsInput = true
        }
    }

    func handleResize(_ viewport: InMemoryTerminalViewport) {
        handleResize(cols: viewport.columns, rows: viewport.rows, xpixel: UInt16(clamping: viewport.widthPixels), ypixel: UInt16(clamping: viewport.heightPixels))
    }

    func handleResize(cols: UInt16, rows: UInt16, xpixel: UInt16, ypixel: UInt16) {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        viewport = Viewport(cols: cols, rows: rows, xpixel: xpixel, ypixel: ypixel)
        if started {
            let transport = transport
            lock.unlock()
            transport.resize(cols: cols, rows: rows, xpixel: xpixel, ypixel: ypixel)
            return
        }
        let waiting = (currentMode == .restore && restoreOutcome == nil) || listening == .attaching
        lock.unlock()
        if !waiting { begin() }
    }

    /// The restore pass's answer for a `.restore` Tab. It starts or attaches
    /// now if the surface has already sized itself, else on its first resize.
    /// `isAnswered` is false when the helper couldn't be asked.
    func resolveRestore(_ outcome: RestoreOutcome, isAnswered: Bool = true) {
        lock.lock()
        guard currentMode == .restore, restoreOutcome == nil, !closed else {
            lock.unlock()
            return
        }
        restoreOutcome = outcome
        restoreIsAnswered = isAnswered
        let ready = viewport != nil && !started
        lock.unlock()
        if ready { begin() }
    }

    /// Attaches a restored Tab that runs in the helper and hasn't been shown,
    /// without a size, so the program isn't resized. False when there is nothing
    /// to do; else `done` is called once. After a failure the Tab is as before:
    /// it connects when it is shown. With `hasMissedAlerts` also one whose
    /// program has ended, to fetch them.
    func startListening(hasMissedAlerts: Bool = false, _ done: @escaping @Sendable (_ listens: Bool) -> Void) -> Bool {
        let current = lock.withLock { () -> Int? in
            let isWorthIt = switch restoreOutcome {
            case .attach: true
            case .exited: hasMissedAlerts
            case .fresh, nil: false
            }
            guard currentMode == .restore, isWorthIt, !started, !closed, listening == .none, viewport == nil else { return nil }
            listening = .attaching
            listenDone = done
            scanner = TerminalAlertScanner()
            heardProgram = false
            generation += 1
            return generation
        }
        guard let current else { return false }
        transport.attach(sessionID: tabID) { [weak self] event in self?.handle(event, generation: current) }
        return true
    }

    private func begin() {
        lock.lock()
        guard !started, !closed, listening != .attaching, let viewport else {
            lock.unlock()
            return
        }
        started = true
        rejoining = listening == .on
        listening = .none
        // One that listened goes on hearing what is on its way.
        if !rejoining {
            generation += 1
            scanner = TerminalAlertScanner()
        }
        let current = generation
        let action: Action
        switch currentMode {
        case .start:
            action = .start
        case .reattach:
            action = .attach
        case .restore:
            switch restoreOutcome ?? .fresh {
            case .attach:
                action = .attach
            case .exited:
                restartAfterExit = true
                programReplaced = true
                action = .attach
            case .fresh:
                programReplaced = true
                action = .start
            }
        }
        if case .start = action { awaitsScreen = false }
        let spec = HostSpawnSpecBuilder.build(inputs, cols: viewport.cols, rows: viewport.rows)
        let transport = transport
        lock.unlock()

        let events: @Sendable (TransportEvent) -> Void = { [weak self] event in self?.handle(event, generation: current) }
        switch action {
        case .start:
            transport.start(sessionID: tabID, spec: spec, xpixel: viewport.xpixel, ypixel: viewport.ypixel, events: events)
        case .attach:
            transport.attach(sessionID: tabID, events: events)
            transport.resize(cols: viewport.cols, rows: viewport.rows, xpixel: viewport.xpixel, ypixel: viewport.ypixel)
        }
        openInput(generation: current)
    }

    func close() {
        let (wasClosed, transport) = lock.withLock {
            defer { closed = true }
            return (closed, self.transport)
        }
        guard !wasClosed else { return }
        transport.close()
        stopListening()
        tellMissedAlerts(nil)
    }

    /// The transport is closed, so no answer comes any more.
    private func stopListening() {
        let (alerts, done) = lock.withLock {
            defer { listenDone = nil }
            return (self.alerts, listenDone)
        }
        alerts?.close()
        done?(false)
    }

    /// Leaves the Terminal Session running in the helper: the app is
    /// quitting, or its last Window is closing. Final, like ``close()``: the
    /// restore pass may answer later, and Batty may stay open after all. A
    /// terminal in this process ends instead: no Tab could show it again.
    func detach() {
        let (wasClosed, transport) = lock.withLock {
            let wasClosed = closed
            closed = true
            if !wasClosed { detached = true }
            return (wasClosed, self.transport)
        }
        guard !wasClosed else { return }
        if transport.keepsRunningAfterQuit {
            transport.detach()
        } else {
            transport.close()
        }
        stopListening()
    }

    /// The helper takes longer than usual to answer. Not output: the Tab can
    /// still fall back, with the input it holds.
    func showWaiting() {
        let sink: (any HostSurfaceSink)? = lock.withLock {
            guard !closed, !hasEvents, !fallbackUsed, !showsWaiting, let sink = self.sink else { return nil }
            showsWaiting = true
            return sink
        }
        sink?.receive(Self.dimmedLine(Self.waitingMessage))
    }

    /// Before anything else reaches the surface, so a replay still starts at
    /// the top of an empty screen.
    private func clearWaiting(sink: any HostSurfaceSink) {
        let shown = lock.withLock {
            defer { showsWaiting = false }
            hasEvents = true
            return showsWaiting
        }
        if shown { sink.receive(Data("\u{1B}[H\u{1B}[J".utf8)) }
    }

    func handle(_ event: TransportEvent) {
        handle(event, generation: lock.withLock { generation })
    }

    private func handle(_ event: TransportEvent, generation eventGeneration: Int) {
        let sink: (any HostSurfaceSink)? = lock.withLock { closed || eventGeneration != generation ? nil : self.sink }
        guard let sink else { return }
        switch event {
        case .missedAlerts(let missed):
            tellMissedAlerts(missed)
            return
        case .attached, .unavailable, .failed:
            tellMissedAlerts(nil)
        case .output, .snapshot, .exited, .inputRefused, .inputLost, .reattaching:
            break
        }
        guard !isHeardOnly(event, generation: eventGeneration) else { return }
        clearWaiting(sink: sink)
        switch event {
        case .missedAlerts:
            break
        case .snapshot(let data):
            lock.withLock {
                unconfirmedInput = nil
                if pendingSnapshot.isEmpty, attachedGeneration == eventGeneration { replacesScreen = true }
                hearSnapshotLocked(data, isFirst: pendingSnapshot.isEmpty)
                pendingSnapshot.append(data)
            }
        case .reattaching:
            lock.withLock {
                pendingSnapshot = Data()
                scanner = TerminalAlertScanner()
                replacesScreen = true
                heardProgram = false
                if awaitsScreen {
                    parsesScreen = false
                    screenParse += 1
                }
            }
        case .attached:
            let wasReattaching = lock.withLock {
                unconfirmedInput = nil
                // Not where a snapshot is drawn: the screen can be empty here,
                // and output drawn before the next one, which has it too.
                attachedGeneration = eventGeneration
                return replacesScreen
            }
            flushSnapshot(sink: sink)
            awaitParse(sink: sink)
            tellProgram(.attached)
            if wasReattaching { sendCurrentSize(generation: eventGeneration) }
        case .output(let data):
            flushSnapshot(sink: sink)
            sink.receive(data)
            let shouldWait = lock.withLock {
                receivedOutput = true
                hearLocked(data, withBells: false)
                endScreenWaitLocked()
                unconfirmedInput = nil
                bytesSinceWait += data.count
                guard bytesSinceWait >= Self.backpressureChunk else { return false }
                bytesSinceWait = 0
                return true
            }
            if shouldWait {
                sink.waitForPendingOutput()
            }
        case .exited(let status, let runtimeMilliseconds):
            flushSnapshot(sink: sink)
            let (restart, isLate) = lock.withLock {
                endScreenWaitLocked()
                return (restartAfterExit, !heardProgram)
            }
            tellProgram(.exited(status: status, isLate: isLate))
            if restart {
                restartAfterShownExit(status: status, sink: sink)
            } else {
                logger.notice("exited tab=\(self.tabID, privacy: .public) status=\(status, privacy: .public)")
                sink.finish(exitCode: UInt32(bitPattern: status), runtimeMilliseconds: runtimeMilliseconds)
            }
        case .unavailable(let message):
            lock.withLock { pendingSnapshot = Data() }
            if !fallBack(sink: sink, reason: message) {
                fail(message, sink: sink)
            }
        case .inputRefused:
            PasteRefusal(tabID: tabID, reason: .notReading).post()
        case .inputLost:
            PasteRefusal(tabID: tabID, reason: .connectionLost).post()
        case .failed(let message):
            lock.withLock { pendingSnapshot = Data() }
            fail(message, sink: sink)
        }
    }

    /// True when `event` is only listened to, and nothing of it is drawn.
    private func isHeardOnly(_ event: TransportEvent, generation eventGeneration: Int) -> Bool {
        enum Step { case draw, done, listen }
        let step = lock.withLock { () -> Step in
            guard !closed, eventGeneration == generation else { return .done }
            guard rejoining || listening != .none else { return .draw }
            if case .output(let data) = event {
                hearLocked(data, withBells: true)
                return .done
            }
            guard rejoining else { return .listen }
            switch event {
            case .exited:
                // The answer to the attach says it again.
                return .done
            case .inputRefused, .inputLost, .output, .missedAlerts:
                return .draw
            case .snapshot, .attached, .reattaching, .unavailable, .failed:
                rejoining = false
                return .draw
            }
        }
        if step == .listen { listen(to: event, generation: eventGeneration) }
        return step != .draw
    }

    /// Under the lock. The surface of a drawn Tab rings the bells.
    private func hearLocked(_ output: Data, withBells: Bool) {
        heardProgram = true
        var found: [TerminalAlert] = []
        scanner.feed(output) { alert, _ in
            if withBells || alert != .bell { found.append(alert) }
        }
        alerts?.add(found)
    }

    /// Under the lock. Old output, so it rings nothing: only what it leaves
    /// unfinished counts.
    private func hearSnapshotLocked(_ data: Data, isFirst: Bool) {
        if isFirst { scanner = TerminalAlertScanner() }
        scanner.feed(data) { _, _ in }
    }

    private func listen(to event: TransportEvent, generation eventGeneration: Int) {
        var told: HostProgramEvent?
        var answered: (done: @Sendable (Bool) -> Void, listens: Bool)?
        let shows = lock.withLock { () -> Bool in
            guard !closed, eventGeneration == generation, listening != .none else { return false }
            func answer(_ listens: Bool) {
                answered = listenDone.map { ($0, listens) }
                listenDone = nil
            }
            switch event {
            case .snapshot(let data):
                // The scanner was made with the attach, or the reconnect.
                hearSnapshotLocked(data, isFirst: false)
                return false
            case .reattaching:
                listening = .attaching
                scanner = TerminalAlertScanner()
                heardProgram = false
                return false
            case .attached:
                listening = .on
                told = .attached
                answer(true)
            case .exited(let status, _):
                // Nobody has seen its last output, so the Tab stays. The first
                // showing attaches again and draws it with its end.
                logger.notice("exited unseen tab=\(self.tabID, privacy: .public) status=\(status, privacy: .public)")
                listening = .none
                told = .exited(status: status, isLate: !heardProgram)
                answer(false)
            case .unavailable(let message), .failed(let message):
                logger.notice("not listening tab=\(self.tabID, privacy: .public): \(message, privacy: .public)")
                listening = .none
                // Before the first answer nobody counts on hearing the end from here.
                if listenDone == nil { told = .lost(mayRun: transport.keepsRunningAfterQuit, pid: transport.startedPID) }
                answer(false)
            case .output, .inputRefused, .inputLost, .missedAlerts:
                return false
            }
            // Of one that had ended the restore pass has told.
            if restoreOutcome != .attach { told = nil }
            return viewport != nil
        }
        if let told { tellProgram(told) }
        if let answered { answered.done(answered.listens) }
        if shows { begin() }
    }

    /// A first attach has a freshly made sink with nothing queued ahead of
    /// the replay. After a reconnect the snapshot holds what the sink showed
    /// and what it missed, so it starts from a reset, in the same write.
    private func flushSnapshot(sink: any HostSurfaceSink) {
        let (snapshot, replaces) = lock.withLock {
            defer {
                pendingSnapshot = Data()
                replacesScreen = false
            }
            return (pendingSnapshot, replacesScreen)
        }
        guard !snapshot.isEmpty else { return }
        if replaces {
            sink.discardPendingOutput()
            sink.receiveReplay(Data("\u{1B}c".utf8) + snapshot)
        } else {
            sink.receiveReplay(snapshot)
        }
    }

    /// The text a restored Tab had counts as there once it is parsed.
    private func awaitParse(sink: any HostSurfaceSink) {
        let parse = lock.withLock { () -> Int? in
            guard awaitsScreen else { return nil }
            parsesScreen = true
            screenParse += 1
            return screenParse
        }
        guard let parse else { return }
        Self.screenParseQueue.async { [weak self] in
            sink.waitForPendingOutput()
            guard let self else { return }
            lock.withLock {
                guard parse == self.screenParse else { return }
                self.parsesScreen = false
                self.awaitsScreen = false
            }
        }
    }

    /// Something else came, so there is no earlier text to wait for, unless
    /// that text is being parsed.
    private func endScreenWaitLocked() {
        if !parsesScreen { awaitsScreen = false }
    }

    /// A resize can have been lost with the connection.
    private func sendCurrentSize(generation current: Int) {
        let (viewport, transport) = lock.withLock { (closed || current != generation ? nil : viewport, self.transport) }
        guard let viewport else { return }
        transport.resize(cols: viewport.cols, rows: viewport.rows, xpixel: viewport.xpixel, ypixel: viewport.ypixel)
    }

    private func fail(_ message: String, sink: any HostSurfaceSink) {
        let transport = lock.withLock {
            endScreenWaitLocked()
            return self.transport
        }
        tellProgram(.lost(mayRun: transport.keepsRunningAfterQuit, pid: transport.startedPID))
        sink.receive(Self.dimmedLine(message))
        sink.finish(exitCode: 127, runtimeMilliseconds: 0)
    }

    static func dimmedLine(_ text: String) -> Data {
        Data("\r\n\u{1B}[2m\(text)\u{1B}[0m\r\n".utf8)
    }

    static func exitedWhileAwayMessage(status: Int32) -> String {
        "[Process exited (code \(status)) while Batty was closed. New shell started.]"
    }

    static let waitingMessage = "[Waiting for the terminal helper…]"

    static let fallbackMessage = "[The terminal helper isn't available. This tab runs inside Batty and ends when Batty quits.]"

    /// For a Tab restored from the last launch.
    static let restoredFallbackMessage = "[The terminal helper isn't answering. A program that was running in this tab may still be running there. This tab now runs inside Batty and ends when Batty quits. See Settings › Advanced › Terminals.]"

    /// U4: the shell ended while Batty was gone. Its replay is on screen;
    /// say so once, drop the helper's record, and start a new shell in the
    /// same Tab so the layout stays whole.
    private func restartAfterShownExit(status: Int32, sink: any HostSurfaceSink) {
        logger.notice("exited while away tab=\(self.tabID, privacy: .public) status=\(status, privacy: .public)")
        sink.receive(Self.dimmedLine(Self.exitedWhileAwayMessage(status: status)))
        lock.lock()
        guard !closed, let viewport else {
            lock.unlock()
            return
        }
        // Together: the first attach's `openInput` must never see one
        // without the other and send held input to the dead shell.
        restartAfterExit = false
        generation += 1
        scanner = TerminalAlertScanner()
        pendingSnapshot = Data()
        replacesScreen = false
        let current = generation
        let spec = HostSpawnSpecBuilder.build(inputs, cols: viewport.cols, rows: viewport.rows)
        let transport = transport
        lock.unlock()
        transport.forget()
        transport.start(sessionID: tabID, spec: spec, xpixel: viewport.xpixel, ypixel: viewport.ypixel) { [weak self] event in
            self?.handle(event, generation: current)
        }
        openInput(generation: current)
    }

    /// Moves to the in-process PTY when the helper couldn't be reached and
    /// nothing has run yet. Returns false when there is no fallback, it was
    /// already used, or the Terminal Session had already produced output.
    private func fallBack(sink: any HostSurfaceSink, reason: String) -> Bool {
        lock.lock()
        guard let fallback, !fallbackUsed, !receivedOutput, !closed else {
            lock.unlock()
            return false
        }
        let tellLost = currentMode == .restore && !programReplaced ? onProgramEvent : nil
        if currentMode == .restore { programReplaced = true }
        fallbackUsed = true
        let previous = transport
        let mode = currentMode
        transport = fallback()
        currentMode = .start
        restoreOutcome = nil
        restartAfterExit = false
        pendingSnapshot = Data()
        replacesScreen = false
        started = false
        acceptsInput = false
        pendingInput = (unconfirmedInput ?? Data()) + pendingInput
        unconfirmedInput = nil
        generation += 1
        lock.unlock()
        previous.detach()
        tellLost?(.lost(mayRun: true, pid: previous.startedPID))
        logger.notice("helper unavailable (\(reason, privacy: .public)); tab=\(self.tabID, privacy: .public) mode=\(String(describing: mode), privacy: .public) falls back to an in-process PTY")
        sink.receive(Self.dimmedLine(mode == .restore ? Self.restoredFallbackMessage : Self.fallbackMessage))
        begin()
        return true
    }
}
