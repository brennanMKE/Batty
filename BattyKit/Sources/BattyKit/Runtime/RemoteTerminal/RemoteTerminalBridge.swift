// RemoteTerminalBridge.swift

import BelfryProtocol
import Foundation
import GatewayProtocol
import GhosttyTerminal
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "RemoteTerminalBridge")

/// The surface side of a remote Tab. A screen already showing is rebuilt
/// from a new replay, so pending output must be droppable first.
nonisolated protocol RemoteSurfaceSink: HostSurfaceSink {
    @discardableResult func discardPendingOutput() -> Int
}

nonisolated extension InMemoryTerminalSession: RemoteSurfaceSink {}

nonisolated protocol RemoteStreamHandle: Sendable {
    func send(_ frame: StreamFrame)
    /// Detaches; no `ended` event follows.
    func close()
}

nonisolated extension GatewayStreamHandle: RemoteStreamHandle {}

/// What the bridge needs from the gateway channel: `GatewayClient` in
/// production, a scripted fake in tests.
nonisolated protocol RemoteGatewayChannel: Sendable {
    func awaitConnected() async -> GatewayClient.Status
    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle
    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply
}

nonisolated extension GatewayClient: RemoteGatewayChannel {
    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle {
        openStream(target: target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, events: events)
    }
}

/// What a remote Tab shows about its connection, sent on every change.
nonisolated struct RemoteTerminalSnapshot: Sendable, Equatable {
    var terminalID: String?
    var connection: RemoteConnectionState
    var grid: TerminalGrid?
    var metadata: TerminalMetadata?
    var status: TerminalStatusReport?
    /// Set once for a Project slot, before its first attach.
    var slotResolution: SlotResolution? = nil
    /// Set while observing a Project slot's terminal that another device or
    /// the server started.
    var observedSlot: ObservedSlot? = nil
    /// The create error of a Start My Own that went back to observing.
    var startOwnError: GatewayCallError? = nil
}

/// Joins one remote Tab's `.inMemory` surface to a Belfry stream relayed by
/// the gateway. The surface calls `handleWrite`/`handleResize` from its own
/// threads, and stream events arrive on the gateway client's queue, so state
/// is lock-guarded.
///
/// Replay chunks collect until `replayEnd` and go to the surface in one
/// `receiveReplay`; every attach after the first puts a reset (RIS) in front,
/// so a reconnect rebuilds the screen rather than appending to it. Surface
/// writes are dropped until then, and always as an observer.
nonisolated final class RemoteTerminalBridge: @unchecked Sendable {
    /// After this many bytes go to the surface, the gateway queue waits for
    /// the parser, which pushes back to the gateway and then to Belfry.
    static let backpressureChunk = 256 * 1024
    static let backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30)]
    static let reset = Data("\u{1B}c".utf8)

    let tabID: UUID
    let server: RemoteServerRef
    private let request: RemoteTerminalRequest
    private let channel: any RemoteGatewayChannel
    private let clock: any SchedulingClock
    private let onStateChange: @Sendable (RemoteTerminalSnapshot) -> Void
    private let controls: RemoteControlRegistry?
    private let lock = NSLock()
    private var sink: (any RemoteSurfaceSink)?
    private var terminalID: String?
    private var role: TerminalRole
    private var connection: RemoteConnectionState = .connecting
    private var grid: TerminalGrid?
    private var metadata: TerminalMetadata?
    private var status: TerminalStatusReport?
    private var viewport: TerminalGrid?
    private var requested = false
    private var begun = false
    private var closed = false
    private var exitedAsController = false
    private var hasAttached = false
    private var replayDone = false
    private var pendingReplay = Data()
    private var bytesSinceWait = 0
    private var failures = 0
    /// A restored Tab asks the server before every attach until its first
    /// replay completes.
    private var restoring = false
    /// The snapshot keeps controller, though the Tab is an observer, because
    /// only the restore's probe or a 4002 lowered it; a later launch asks again.
    private var keepsSavedController = false
    private var slotResolution: SlotResolution?
    private var observedSlot: ObservedSlot?
    private var startOwnError: GatewayCallError?
    /// Bumped on every attach; events from an older stream are ignored.
    private var generation = 0
    private var streamHandle: (any RemoteStreamHandle)?
    /// The create, attach or delayed reconnect in flight; one at a time.
    private var retryTask: Task<Void, Never>?

    /// The attach in flight, so tests can await it.
    var pendingAttach: Task<Void, Never>? { lock.withLock { retryTask } }

    init(tabID: UUID, server: RemoteServerRef, request: RemoteTerminalRequest, channel: any RemoteGatewayChannel, clock: any SchedulingClock = SystemClock(), controls: RemoteControlRegistry? = nil, onStateChange: @escaping @Sendable (RemoteTerminalSnapshot) -> Void = { _ in }) {
        self.tabID = tabID
        self.server = server
        self.request = request
        self.channel = channel
        self.clock = clock
        self.onStateChange = onStateChange
        self.controls = controls
        switch request {
        case .create:
            role = .controller
        case .attach(let id, let role):
            terminalID = id
            self.role = role
        case .restore(let id, let savedRole):
            terminalID = id
            role = savedRole
            restoring = true
        case .projectSlot:
            role = .controller
        }
        controls?.register(self)
    }

    deinit {
        retryTask?.cancel()
        streamHandle?.close()
    }

    static func makeLive(tabID: UUID, server: RemoteServerRef, request: RemoteTerminalRequest, channel: any RemoteGatewayChannel = GatewayClient.shared, clock: any SchedulingClock = SystemClock(), controls: RemoteControlRegistry? = nil, onStateChange: @escaping @Sendable (RemoteTerminalSnapshot) -> Void) -> (RemoteTerminalBridge, InMemoryTerminalSession) {
        let bridge = RemoteTerminalBridge(tabID: tabID, server: server, request: request, channel: channel, clock: clock, controls: controls, onStateChange: onStateChange)
        let session = InMemoryTerminalSession(
            write: { [weak bridge] data in bridge?.handleWrite(data) },
            resize: { [weak bridge] viewport in bridge?.handleResize(viewport) }
        )
        bridge.setSink(session)
        return (bridge, session)
    }

    func setSink(_ sink: any RemoteSurfaceSink) {
        lock.withLock { self.sink = sink }
    }

    var snapshot: RemoteTerminalSnapshot {
        lock.withLock { snapshotLocked() }
    }

    private func snapshotLocked() -> RemoteTerminalSnapshot {
        RemoteTerminalSnapshot(terminalID: terminalID, connection: connection, grid: grid, metadata: metadata, status: status, slotResolution: slotResolution, observedSlot: observedSlot, startOwnError: startOwnError)
    }

    private var logLabel: String {
        "tab \(tabID) server \(server.logLabel) terminal \(lock.withLock { terminalID } ?? "-")"
    }

    /// Connects once the surface has a size, so a create gets the Pane's grid.
    func start() {
        let ready = lock.withLock { () -> Bool in
            guard !requested, !closed else { return false }
            requested = true
            return viewport != nil
        }
        if ready { begin() }
    }

    private func begin() {
        lock.withLock {
            guard requested, !begun, !closed else { return }
            begun = true
            // Made under the lock, so a stop or retry it causes replaces it, not the reverse.
            retryTask = Task { [self] in
                if case .create(let workingDirectory, let command, let labels) = request, lock.withLock({ terminalID }) == nil {
                    guard await create(workingDirectory: workingDirectory, command: command, labels: labels) else { return }
                }
                if case .projectSlot(let slot) = request, lock.withLock({ terminalID }) == nil {
                    guard await resolveSlot(slot) else { return }
                }
                await connect(role: lock.withLock { role })
            }
        }
    }

    private func create(workingDirectory: String?, command: String?, labels: [String: String]) async -> Bool {
        switch await requestCreate(workingDirectory: workingDirectory, command: command, labels: labels) {
        case .success(let terminal):
            let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
                guard !closed else { return nil }
                terminalID = terminal.id
                return snapshotLocked()
            }
            guard let snapshot else { return false }
            logger.notice("\(self.logLabel, privacy: .public) created")
            onStateChange(snapshot)
            return true
        case .failure(let error):
            // Never retried: a retry could create a second terminal.
            stop(.createFailed(error))
            return false
        }
    }

    private func requestCreate(workingDirectory: String?, command: String?, labels: [String: String]) async -> Result<TerminalInfo, GatewayCallError> {
        let size = lock.withLock { viewport } ?? TerminalGrid(columns: 80, rows: 24)
        let body = CreateTerminalRequest(
            workingDirectory: workingDirectory, command: command, columns: Int(size.columns), rows: Int(size.rows),
            pixelWidth: Int(size.pixelWidth), pixelHeight: Int(size.pixelHeight), labels: labels, purpose: .interactive
        )
        let result: Result<GatewayReply, GatewayCallError>
        if case .connected = await channel.awaitConnected() {
            do throws(GatewayCallError) {
                result = .success(try await channel.call(.create(server.target, body)))
            } catch {
                result = .failure(error)
            }
        } else {
            result = .failure(.gatewayUnavailable(reason: "The Remote Terminals helper isn't connected."))
        }
        switch result {
        case .success(.created(let terminal, _)): return .success(terminal)
        case .success: return .failure(.other("The server answered a create with something else."))
        case .failure(let error): return .failure(error)
        }
    }

    /// Finds the slot's terminal: this Mac's own running one (controller
    /// unless another client, or another Tab here, holds control), else one another device made
    /// (observer), else a new one. False when the Tab stopped instead.
    private func resolveSlot(_ slot: ProjectSlotRequest) async -> Bool {
        guard case .connected = await channel.awaitConnected() else {
            scheduleSlotRetry(slot)
            return false
        }
        let myKeyHash: String
        let list: [TerminalInfo]
        do throws(GatewayCallError) {
            guard case .device(let device) = try await channel.call(.device(server.target)) else {
                stop(.unavailable(.other("The server answered a device request with something else.")))
                return false
            }
            myKeyHash = device.keyHash
            guard case .terminals(let terminals) = try await channel.call(.terminals(server.target, labels: slot.labels)) else {
                stop(.unavailable(.other("The server answered a terminal list with something else.")))
                return false
            }
            list = terminals
        } catch {
            switch RemoteStopReason.classify(.failed(error)) {
            case .stop(let reason): stop(reason)
            case .retry, .observe: scheduleSlotRetry(slot)
            }
            return false
        }
        guard !Task.isCancelled else { return false }
        let running = list
            .filter { info in
                guard case .running = info.state else { return false }
                return slot.labels.allSatisfy { info.labels[$0.key] == $0.value }
            }
            .sorted { $0.createdAt > $1.createdAt }
        let mine = running.first { info in
            if case .device(_, let keyHash) = info.creator { return keyHash == myKeyHash }
            return false
        }
        let outcome: (String, TerminalRole, SlotResolution)?
        var mayBeHeldHere = false
        if let mine {
            let role = RemoteAttachRole.choose(preferred: .controller, info: mine, myKeyHash: myKeyHash)
            outcome = (mine.id, role, role == .controller ? .reconnected : .observing)
            mayBeHeldHere = role == .controller
        } else if let other = running.first {
            outcome = (other.id, .observer, .observing)
        } else {
            outcome = nil
        }
        let observed = outcome != nil && mine == nil ? running.first.flatMap { ObservedSlot.of($0, myKeyHash: myKeyHash) } : nil
        if let (id, role, resolution) = outcome {
            let commit = { (heldHere: Bool) -> (RemoteTerminalSnapshot, Bool)? in
                self.lock.withLock { () -> (RemoteTerminalSnapshot, Bool)? in
                    guard !self.closed else { return nil }
                    self.terminalID = id
                    self.role = heldHere ? .observer : role
                    self.slotResolution = heldHere ? .observing : resolution
                    self.observedSlot = observed
                    return (self.snapshotLocked(), heldHere)
                }
            }
            // The check and the commit are one step, so of two slots resolving
            // the same terminal at once, the second sees the first's claim.
            let committed = if mayBeHeldHere, let controls {
                controls.deciding(pin: server.pin, terminalID: id, for: self, commit)
            } else {
                commit(false)
            }
            guard let (snapshot, heldHere) = committed else { return false }
            if heldHere {
                logger.notice("\(self.logLabel, privacy: .public) project slot observing (held by a Tab here)")
            } else {
                logger.notice("\(self.logLabel, privacy: .public) project slot \(String(describing: resolution), privacy: .public)")
            }
            onStateChange(snapshot)
            return true
        }
        lock.withLock { slotResolution = .created }
        return await create(workingDirectory: slot.workingDirectory, command: nil, labels: slot.labels)
    }

    /// Looks for the slot's terminal again after the backoff.
    private func scheduleSlotRetry(_ slot: ProjectSlotRequest) {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed else { return nil }
            failures += 1
            let delay = Self.backoff[min(failures, Self.backoff.count) - 1]
            connection = .reconnecting(attempt: failures)
            retryTask?.cancel()
            let clock = clock
            retryTask = Task { [weak self] in
                await clock.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                guard await resolveSlot(slot) else { return }
                await connect(role: lock.withLock { self.role })
            }
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) project slot lookup failed; trying again")
        onStateChange(snapshot)
    }

    /// What the terminal list says a restored Tab should do.
    enum ProbeOutcome: Sendable, Equatable {
        case attach(TerminalRole)
        /// Attach as controller with `ifUncontrolled`, so the server refuses
        /// (4002) if another client took control since the list.
        case attachIfUncontrolled
        /// Another Tab here holds or is taking control: attach as observer,
        /// and save as observer, so the next launch has one controller.
        case observeHeldHere
        case gone
        case exited(Int32)
        case stop(RemoteStopReason)
        case retry
    }

    /// The layout snapshot's record of this Tab, or nil when there is
    /// nothing to reattach to: no terminal id yet, or the terminal ended or
    /// is gone. The role is the current one, so a Tab demoted while open is
    /// saved as an observer, except when only restore demoted it.
    var persistedRecord: (terminalID: String, role: TerminalRole)? {
        lock.withLock {
            guard let terminalID else { return nil }
            switch connection {
            case .stopped(.gone), .stopped(.createFailed), .ended:
                return nil
            case .connecting, .live, .reconnecting, .stopped:
                return (terminalID, keepsSavedController ? .controller : role)
            }
        }
    }

    /// Asks the server for the terminal's state and who controls it, so an
    /// attach never takes control from another client: `wanted` controller
    /// becomes observer while someone else holds control. A server that
    /// won't list terminals (403) gets an observer attach. Control held by
    /// this Mac's own device key counts as free unless another Tab here
    /// holds it. A controller attach uses `ifUncontrolled` when the server
    /// offers it.
    func probeRole(wanted: TerminalRole) async -> ProbeOutcome {
        guard case .connected(let ack) = await channel.awaitConnected() else { return .retry }
        let myKeyHash: String? = if case .ready(let key) = ack.key { key.pin } else { nil }
        guard let terminalID = lock.withLock({ terminalID }) else { return .gone }
        let reply: GatewayReply
        do throws(GatewayCallError) {
            reply = try await channel.call(.terminals(server.target, labels: [:]))
        } catch {
            if case .belfry(.http(403, _)) = error {
                logger.notice("\(self.logLabel, privacy: .public) restore probe: listing not permitted; attaching as observer")
                return .attach(.observer)
            }
            switch RemoteStopReason.classify(.failed(error)) {
            case .stop(let reason): return .stop(reason)
            case .retry, .observe: return .retry
            }
        }
        guard case .terminals(let list) = reply else {
            return .stop(.unavailable(.other("The server answered a terminal list with something else.")))
        }
        guard let info = list.first(where: { $0.id == terminalID }) else {
            logger.notice("\(self.logLabel, privacy: .public) restore probe: state=gone")
            return .gone
        }
        let control = RemoteAttachRole.control(of: info, myKeyHash: myKeyHash)
        switch info.state {
        case .exited(let code):
            logger.notice("\(self.logLabel, privacy: .public) restore probe: controller=\(String(describing: control), privacy: .public) state=exited")
            return .exited(code)
        case .running:
            guard RemoteAttachRole.choose(preferred: wanted, info: info, myKeyHash: myKeyHash) == .controller else {
                logger.notice("\(self.logLabel, privacy: .public) restore probe: controller=\(String(describing: control), privacy: .public) state=running")
                let observed = ObservedSlot.of(info, myKeyHash: myKeyHash)
                lock.withLock { observedSlot = observed }
                return .attach(.observer)
            }
            if controls?.deciding(pin: server.pin, terminalID: terminalID, for: self, { $0 }) == true {
                logger.notice("\(self.logLabel, privacy: .public) restore probe: controller=\(String(describing: control), privacy: .public) heldHere=yes")
                return .observeHeldHere
            }
            let offered = await offersIfUncontrolled()
            logger.notice("\(self.logLabel, privacy: .public) restore probe: controller=\(String(describing: control), privacy: .public) state=running ifUncontrolled=\(offered ? "offered" : "absent", privacy: .public)")
            return offered ? .attachIfUncontrolled : .attach(.controller)
        }
    }

    /// Whether the server takes `ifUncontrolled`. An older server ignores it
    /// and takes control, so a failed or odd answer reads as not offered.
    private func offersIfUncontrolled() async -> Bool {
        do throws(GatewayCallError) {
            guard case .info(let info) = try await channel.call(.info(server.target)) else { return false }
            return info.offers(ServerCapability.streamIfUncontrolled)
        } catch {
            return false
        }
    }

    /// Attaches, asking the server first while the Tab is being restored.
    /// A Project slot that found this Mac's own terminal attaches with
    /// `ifUncontrolled` the first time, when the server offers it.
    private func connect(role: TerminalRole) async {
        let (isRestoring, firstSlotAttach) = lock.withLock { (restoring, slotResolution == .reconnected && !hasAttached) }
        guard isRestoring else {
            if role == .controller, firstSlotAttach, await offersIfUncontrolled() {
                guard !Task.isCancelled else { return }
                await attach(role: .controller, ifUncontrolled: true)
            } else {
                await attach(role: role)
            }
            return
        }
        let outcome = await probeRole(wanted: role)
        guard !Task.isCancelled else { return }
        switch outcome {
        case .attach(let decided):
            if role == .controller, decided == .observer {
                lock.withLock { keepsSavedController = true }
            }
            await attach(role: decided)
        case .attachIfUncontrolled:
            await attach(role: .controller, ifUncontrolled: true)
        case .observeHeldHere:
            await attach(role: .observer)
        case .gone:
            stop(.gone)
        case .exited(let code):
            endRestored(exitCode: code, savedRole: role)
        case .stop(let reason):
            stop(reason)
        case .retry:
            scheduleRetry(terminal: nil)
        }
    }

    /// The terminal ended while Batty was closed. The Tab stays on the ended
    /// sentence; closing it forgets the record only if it was the controller.
    private func endRestored(exitCode: Int32, savedRole: TerminalRole) {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed else { return nil }
            retryTask = nil
            restoring = false
            exitedAsController = savedRole == .controller
            connection = .ended(exitCode: exitCode)
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) ended while away code=\(exitCode, privacy: .public)")
        onStateChange(snapshot)
    }

    private func attach(role: TerminalRole, ifUncontrolled: Bool = false) async {
        let status = await channel.awaitConnected()
        let opened = lock.withLock { () -> (Int, String)? in
            guard !closed, let terminalID else { return nil }
            generation += 1
            self.role = role
            if role == .controller {
                // Controlling the terminal: nothing is observed any more.
                observedSlot = nil
                startOwnError = nil
            }
            replayDone = false
            pendingReplay = Data()
            bytesSinceWait = 0
            streamHandle?.close()
            streamHandle = nil
            return (generation, terminalID)
        }
        guard let (current, terminalID) = opened else { return }
        guard case .connected = status else {
            handle(.ended(.failed(.gatewayUnavailable(reason: "The Remote Terminals helper isn't connected.")), terminal: nil), generation: current)
            return
        }
        logger.notice("\(self.logLabel, privacy: .public) opening as \(role.rawValue, privacy: .public)\(ifUncontrolled ? " (ifUncontrolled)" : "", privacy: .public)")
        let newHandle = channel.openRemoteStream(target: server.target, terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled) { [weak self] event in
            self?.handle(event, generation: current)
        }
        let stale = lock.withLock { () -> Bool in
            guard !closed, generation == current else { return true }
            streamHandle = newHandle
            return false
        }
        if stale { newHandle.close() }
    }

    func handleWrite(_ data: Data) {
        let handle = lock.withLock { () -> (any RemoteStreamHandle)? in
            guard !closed, replayDone, role == .controller, case .live = connection else { return nil }
            return streamHandle
        }
        handle?.send(.input(data))
    }

    func handleResize(_ viewport: InMemoryTerminalViewport) {
        handleResize(TerminalGrid(columns: viewport.columns, rows: viewport.rows, pixelWidth: UInt16(clamping: viewport.widthPixels), pixelHeight: UInt16(clamping: viewport.heightPixels)))
    }

    func handleResize(_ grid: TerminalGrid) {
        let (handle, needsBegin) = lock.withLock { () -> ((any RemoteStreamHandle)?, Bool) in
            guard !closed else { return (nil, false) }
            viewport = grid
            let live = replayDone && role == .controller && { if case .live = connection { true } else { false } }()
            return (live ? streamHandle : nil, requested && !begun)
        }
        handle?.send(.resize(grid))
        if needsBegin { begin() }
    }

    private func handle(_ event: GatewayStreamEvent, generation eventGeneration: Int) {
        let sink = lock.withLock { () -> (any RemoteSurfaceSink)? in
            guard !closed, eventGeneration == generation else { return nil }
            return self.sink
        }
        guard let sink else { return }
        switch event {
        case .frame(let frame):
            handle(frame, sink: sink)
        case .ended(let reason, let terminal):
            ended(reason, terminal: terminal)
        }
    }

    private func handle(_ frame: StreamFrame, sink: any RemoteSurfaceSink) {
        switch frame {
        case .replay(let data):
            lock.withLock { pendingReplay.append(data) }
        case .replayEnd:
            let (replay, resize, snapshot) = lock.withLock { () -> (Data, (TerminalGrid, any RemoteStreamHandle)?, RemoteTerminalSnapshot) in
                var replay = hasAttached ? Self.reset : Data()
                replay.append(pendingReplay)
                pendingReplay = Data()
                hasAttached = true
                replayDone = true
                restoring = false
                failures = 0
                connection = .live(role)
                let resize = role == .controller ? viewport.flatMap { grid in streamHandle.map { (grid, $0) } } : nil
                return (replay, resize, snapshotLocked())
            }
            sink.discardPendingOutput()
            if !replay.isEmpty { sink.receiveReplay(replay) }
            if let (grid, handle) = resize { handle.send(.resize(grid)) }
            logger.notice("\(self.logLabel, privacy: .public) live as \(self.lock.withLock { self.role }.rawValue, privacy: .public)")
            onStateChange(snapshot)
        case .output(let data):
            sink.receive(data)
            let shouldWait = lock.withLock { () -> Bool in
                bytesSinceWait += data.count
                guard bytesSinceWait >= Self.backpressureChunk else { return false }
                bytesSinceWait = 0
                return true
            }
            if shouldWait { sink.waitForPendingOutput() }
        case .geometry(let grid):
            update { $0.grid = grid }
        case .metadata(let change):
            update { bridge in
                var merged = bridge.metadata ?? TerminalMetadata()
                if let title = change.title { merged.title = title }
                if let directory = change.workingDirectory { merged.workingDirectory = directory }
                if let labels = change.labels { merged.labels = labels }
                bridge.metadata = merged
            }
        case .status(let report):
            update { $0.status = report }
        case .role(let newRole):
            logger.notice("\(self.logLabel, privacy: .public) role is now \(newRole.rawValue, privacy: .public)")
            update { bridge in
                bridge.role = newRole
                if bridge.replayDone { bridge.connection = .live(newRole) }
            }
        case .exited(let code, let runtimeMilliseconds):
            logger.notice("\(self.logLabel, privacy: .public) exited code=\(code, privacy: .public)")
            let asController = lock.withLock { () -> Bool in
                exitedAsController = role == .controller
                return exitedAsController
            }
            update { $0.connection = .ended(exitCode: code) }
            // An observer keeps its Tab on the final screen; the controller's closes.
            if asController {
                sink.finish(exitCode: UInt32(bitPattern: code), runtimeMilliseconds: runtimeMilliseconds)
            }
        case .error(let text):
            logger.notice("\(self.logLabel, privacy: .public) server error: \(text, privacy: .private)")
        case .input, .resize, .sequencedInput, .inputAck, .closeInput:
            break
        }
    }

    private func update(_ change: (RemoteTerminalBridge) -> Void) {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot in
            change(self)
            return snapshotLocked()
        }
        onStateChange(snapshot)
    }

    private func ended(_ reason: GatewayStreamEnded.Reason, terminal: TerminalInfo?) {
        if case .ended = lock.withLock({ connection }) { return }
        switch RemoteStopReason.classify(reason) {
        case .stop(let stopReason):
            stop(stopReason)
        case .retry:
            scheduleRetry(terminal: terminal)
        case .observe:
            fallBackToObserver()
        }
    }

    /// A conditional controller attach was refused (4002): another client
    /// controls the terminal. Not an error and not retried as controller;
    /// the Tab attaches as observer at once and stays saved as controller.
    private func fallBackToObserver() {
        let fellBack = lock.withLock { () -> Bool in
            guard !closed else { return false }
            keepsSavedController = true
            streamHandle = nil
            replayDone = false
            retryTask?.cancel()
            retryTask = Task { [self] in await attach(role: .observer) }
            return true
        }
        guard fellBack else { return }
        logger.notice("\(self.logLabel, privacy: .public) controlled by another client; attaching as observer")
    }

    private func stop(_ reason: RemoteStopReason) {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed else { return nil }
            retryTask?.cancel()
            retryTask = nil
            streamHandle?.close()
            streamHandle = nil
            replayDone = false
            connection = .stopped(reason)
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) stopped: \(String(describing: reason), privacy: .public)")
        onStateChange(snapshot)
    }

    private func scheduleRetry(terminal: TerminalInfo?) {
        let scheduled = lock.withLock { () -> (Duration, Int, TerminalRole, RemoteTerminalSnapshot)? in
            guard !closed else { return nil }
            streamHandle = nil
            replayDone = false
            failures += 1
            let delay = Self.backoff[min(failures, Self.backoff.count) - 1]
            // Never take control back by itself from another client.
            var nextRole = role
            if role == .controller, terminal?.controller != nil {
                nextRole = .observer
            }
            role = nextRole
            connection = .reconnecting(attempt: failures)
            retryTask?.cancel()
            let clock = clock
            retryTask = Task { [weak self] in
                await clock.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                await connect(role: nextRole)
            }
            return (delay, failures, nextRole, snapshotLocked())
        }
        guard let (delay, attempt, nextRole, snapshot) = scheduled else { return }
        logger.notice("\(self.logLabel, privacy: .public) dropped; reconnect \(attempt, privacy: .public) in \(delay.components.seconds, privacy: .public) s as \(nextRole.rawValue, privacy: .public)")
        onStateChange(snapshot)
    }

    /// Try Again: skips the wait, or restarts after a stop that a retry can fix.
    func retryNow() {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            // A Project slot stopped before it found its terminal looks again.
            let unresolvedSlot: ProjectSlotRequest? = if terminalID == nil, case .projectSlot(let slot) = request { slot } else { nil }
            guard !closed, terminalID != nil || unresolvedSlot != nil else { return nil }
            switch connection {
            case .reconnecting, .stopped(.unavailable), .stopped(.notPaired), .stopped(.refused):
                break
            default:
                return nil
            }
            retryTask?.cancel()
            if case .stopped = connection { connection = .reconnecting(attempt: failures) }
            let role = self.role
            retryTask = Task { [self] in
                if let unresolvedSlot {
                    guard await resolveSlot(unresolvedSlot) else { return }
                    await connect(role: lock.withLock { self.role })
                } else {
                    await connect(role: role)
                }
            }
            return snapshotLocked()
        }
        if let snapshot { onStateChange(snapshot) }
    }

    /// Start My Own: leaves the observed Project slot terminal running and
    /// creates this Mac's own in its place, with the slot's labels, attached
    /// as controller. `onCreated` gets the new terminal's id, or nil when
    /// nothing was started. A failed create goes back to observing the
    /// other terminal and reports the error in the snapshot; the Tab never
    /// stops for it. The observed terminal is never ended or forgotten.
    func startOwn(_ slot: ProjectSlotRequest, onCreated: @escaping @Sendable (String?) -> Void) {
        let started = lock.withLock { () -> (snapshot: RemoteTerminalSnapshot, handle: (any RemoteStreamHandle)?, observedID: String, observed: ObservedSlot, generation: Int)? in
            guard !closed, let observed = observedSlot, let observedID = terminalID else { return nil }
            retryTask?.cancel()
            retryTask = nil
            let handle = streamHandle
            streamHandle = nil
            generation += 1
            terminalID = nil
            grid = nil
            metadata = nil
            status = nil
            observedSlot = nil
            startOwnError = nil
            restoring = false
            keepsSavedController = false
            exitedAsController = false
            failures = 0
            replayDone = false
            pendingReplay = Data()
            bytesSinceWait = 0
            role = .controller
            slotResolution = .created
            connection = .connecting
            return (snapshotLocked(), handle, observedID, observed, generation)
        }
        guard let started else {
            onCreated(nil)
            return
        }
        started.handle?.close()
        logger.notice("\(self.logLabel, privacy: .public) start my own (was observing \(started.observedID, privacy: .public))")
        onStateChange(started.snapshot)
        let scheduled = lock.withLock { () -> Bool in
            guard !closed, generation == started.generation else { return false }
            retryTask = Task { [self] in
                switch await requestCreate(workingDirectory: slot.workingDirectory, command: nil, labels: slot.labels) {
                case .success(let terminal):
                    let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
                        guard !closed, generation == started.generation else { return nil }
                        terminalID = terminal.id
                        return snapshotLocked()
                    }
                    guard let snapshot else {
                        onCreated(nil)
                        return
                    }
                    logger.notice("\(self.logLabel, privacy: .public) created")
                    onStateChange(snapshot)
                    onCreated(terminal.id)
                    guard !Task.isCancelled else { return }
                    await connect(role: .controller)
                case .failure(let error):
                    onCreated(nil)
                    await returnToObserving(started.observedID, observed: started.observed, error: error, generation: started.generation)
                }
            }
            return true
        }
        if !scheduled { onCreated(nil) }
    }

    /// A failed Start My Own: observes the other terminal again, the error
    /// showing in the status line.
    private func returnToObserving(_ observedID: String, observed: ObservedSlot, error: GatewayCallError, generation expected: Int) async {
        let snapshot = lock.withLock { () -> RemoteTerminalSnapshot? in
            guard !closed, generation == expected else { return nil }
            terminalID = observedID
            role = .observer
            slotResolution = .observing
            observedSlot = observed
            startOwnError = error
            return snapshotLocked()
        }
        guard let snapshot else { return }
        logger.notice("\(self.logLabel, privacy: .public) start my own failed: \(String(describing: error), privacy: .public); observing again")
        onStateChange(snapshot)
        await attach(role: .observer)
    }

    /// Reopens the stream in `role`; for Take Control and Observe Only.
    func reattach(role: TerminalRole) {
        lock.withLock {
            guard !closed, terminalID != nil else { return }
            keepsSavedController = false
            retryTask?.cancel()
            retryTask = Task { [self] in await attach(role: role) }
        }
    }

    /// Ends the terminal on the server; its `exited` then closes the Tab.
    func endOnServer() async -> Result<Void, GatewayCallError> {
        guard let terminalID = lock.withLock({ terminalID }) else { return .failure(.other("The terminal isn't known yet.")) }
        logger.notice("\(self.logLabel, privacy: .public) terminate")
        do throws(GatewayCallError) {
            _ = try await channel.call(.terminate(server.target, id: terminalID))
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    /// Detaches when the Tab closes. Forgets the record only when this Tab
    /// controlled the terminal and saw it end. Idempotent.
    func close() {
        let taken = lock.withLock { () -> (handle: (any RemoteStreamHandle)?, forget: String?)? in
            guard !closed else { return nil }
            closed = true
            retryTask?.cancel()
            retryTask = nil
            defer { streamHandle = nil }
            return (streamHandle, exitedAsController ? terminalID : nil)
        }
        guard let taken else { return }
        taken.handle?.close()
        logger.notice("\(self.logLabel, privacy: .public) detached")
        if let id = taken.forget {
            let channel = channel
            let target = server.target
            logger.notice("\(self.logLabel, privacy: .public) forget")
            Task { _ = try? await channel.call(.forget(target, id: id)) }
        }
    }

    /// Quitting: the stream closes and nothing else is sent.
    func detach() {
        let handle = lock.withLock { () -> (any RemoteStreamHandle)? in
            closed = true
            retryTask?.cancel()
            retryTask = nil
            defer { streamHandle = nil }
            return streamHandle
        }
        handle?.close()
    }

    var keepsRunningAfterQuit: Bool { true }
}

nonisolated extension RemoteTerminalBridge: RemoteControlHolder {
    var controlClaim: RemoteControlClaim? {
        lock.withLock {
            guard !closed, begun, role == .controller, let terminalID else { return nil }
            switch connection {
            case .stopped, .ended: return nil
            case .connecting, .live, .reconnecting: return RemoteControlClaim(pin: server.pin, terminalID: terminalID, restoring: restoring)
            }
        }
    }
}
