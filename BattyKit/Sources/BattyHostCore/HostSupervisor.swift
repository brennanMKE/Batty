// HostSupervisor.swift

import Darwin
import Foundation
import HostProtocol
import os

nonisolated private let logger = Logger(subsystem: HostLogging.subsystem, category: "HostSupervisor")

/// The helper's whole state: its Terminal Sessions, its clients and when it
/// may exit. Everything runs on `queue`.
public nonisolated final class HostSupervisor: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var ringCapacity = 2 * 1024 * 1024
        /// A client's queued bytes above which the sessions streaming to it
        /// stop reading their masters.
        public var highWater = 1024 * 1024
        public var lowWater = 256 * 1024
        public var idleExitGrace: TimeInterval = 30
        /// Between SIGHUP and SIGTERM, and between SIGTERM and SIGKILL.
        public var escalationDelay: TimeInterval = 2
        /// How long an unclaimed Terminal Session whose program has ended
        /// waits for an attach after `restoreComplete` before its record is
        /// dropped. A running one is never ended for being unclaimed: that
        /// can't be told from a client that lost track of it, and closing a
        /// Tab sends `close`.
        public var unclaimedGrace: TimeInterval = 10
        public var snapshotChunk = 512 * 1024
        public var helperPID: Int32 = getpid()

        public init() {}
    }

    public enum Event: Sendable, Equatable {
        case spawned(UUID, pid: Int32)
        /// Output read while no client was attached: ring only.
        case buffered(UUID, bytes: Int)
        case readingSuspended(UUID)
        case readingResumed(UUID)
        case signalled(pgid: Int32, signal: Int32)
        case reaped(UUID, status: Int32)
        case dropped(UUID)
        case terminationFinished(pgid: Int32)
        case clientClosed
        case exiting
    }

    public let queue: DispatchQueue
    private let configuration: Configuration
    private let dependencies: HostSupervisorDependencies
    private let observer: (@Sendable (Event) -> Void)?
    private var sessions: [UUID: PTYSession] = [:]
    private var clients: [UUID: HostClientConnection] = [:]
    /// A process group still being escalated: the next signals and when the
    /// first is due, kept so a handoff can carry the stage (#0716).
    private struct PendingTermination {
        var work: HostScheduledWork
        var remaining: [Int32]
        /// The scheduler's `uptime`.
        var dueAt: Duration
    }

    /// Process groups still being escalated, by pgid.
    private var terminations: [pid_t: PendingTermination] = [:]
    /// Sessions whose reading stopped because of a client's backlog.
    private var blocked: [UUID: Set<UUID>] = [:]
    /// A `create` for an id whose Terminal Session is still being closed
    /// waits here and spawns once the old record is dropped, so the client
    /// never attaches to a dying shell.
    private var createsAfterDrop: [UUID: WaitingCreate] = [:]

    private struct WaitingCreate {
        var create: HostCreate
        let client: HostClientConnection
        /// What the client sent for the shell that isn't there yet.
        var input = PTYInputQueue()
        var receipt: InputReceipt

        /// Like `PTYSession.write`, without a PTY to write to. Ctrl-C only
        /// drops what waits: sent on, it would interrupt the new shell
        /// before that has started up, and end it.
        mutating func take(_ data: Data) -> Bool {
            receipt.received(data.count)
            if input.isInterrupt(data) {
                input = PTYInputQueue()
                return false
            }
            let wasDropping = input.isDroppingSmallWrites
            let refused = input.accept(data)
            if refused || (input.isDroppingSmallWrites && !wasDropping) {
                let id = create.sessionID, count = input.count
                logger.notice("input for a waiting create not taken session=\(id, privacy: .public) waiting=\(count, privacy: .public)")
            }
            return refused
        }
    }

    private var idleTimer: HostScheduledWork?
    private var shuttingDown = false
    private var exited = false
    /// Called on `queue` after a client closes. Set before `start()`.
    public var clientClosedHandler: (@Sendable () -> Void)?

    public init(configuration: Configuration = Configuration(), dependencies: HostSupervisorDependencies, queue: DispatchQueue = DispatchQueue(label: "co.sstools.Batty.HostSupervisor"), observer: (@Sendable (Event) -> Void)? = nil) {
        self.configuration = configuration
        self.dependencies = dependencies
        self.queue = queue
        self.observer = observer
    }

    /// Arms the idle timer, so a helper nobody connects to goes away.
    public func start() {
        queue.async { self.updateIdleTimer() }
    }

    /// Takes ownership of one end of a connected stream socket.
    public func addClient(fd: Int32) {
        queue.async { [self] in
            let client = HostClientConnection(fd: fd, queue: queue)
            client.lowWater = configuration.lowWater
            client.onMessage = { [weak self] client, message in self?.handle(message, from: client) }
            client.onClosed = { [weak self] client in self?.clientClosed(client) }
            client.onDrained = { [weak self] client in self?.clientDrained(client) }
            clients[client.id] = client
            client.start()
            logger.info("client connected id=\(client.id, privacy: .public) clients=\(self.clients.count, privacy: .public)")
            updateIdleTimer()
        }
    }

    /// Runs `body` on the queue and returns its result. For tests and the
    /// debug panel's snapshot of state.
    public func sync<T>(_ body: () throws -> T) rethrows -> T {
        try queue.sync(execute: body)
    }

    public var sessionInfos: [HostSessionInfo] {
        sync { sessions.values.map { $0.info() }.sorted { $0.createdAt < $1.createdAt } }
    }

    public var clientCount: Int { sync { clients.count } }
    public var pendingTerminationCount: Int { sync { terminations.count } }

    public func pendingBytes(forClientOf sessionID: UUID) -> Int? {
        sync { sessions[sessionID]?.attachedClient?.pendingBytes }
    }

    public func isReadingSuspended(_ sessionID: UUID) -> Bool? {
        sync { sessions[sessionID]?.isReadingSuspended }
    }

    // MARK: - Messages

    private func handle(_ message: HostMessage, from client: HostClientConnection) {
        if case .hello(let hello) = message {
            guard hello.protocolVersion == HostProtocolVersion.current else {
                logger.error("protocol mismatch: client \(hello.protocolVersion, privacy: .public), helper \(HostProtocolVersion.current, privacy: .public)")
                client.send(.error(HostErrorReply(code: .protocolMismatch, message: "Helper speaks protocol \(HostProtocolVersion.current); client \(hello.protocolVersion).")))
                client.closeAfterFlush()
                return
            }
            client.helloReceived = true
            client.clientKind = hello.clientKind
            client.send(.helloAck(HostHelloAck(protocolVersion: HostProtocolVersion.current, helperVersion: HostProtocolVersion.helperVersion, helperPID: configuration.helperPID, keepsAllInput: true)))
            return
        }
        guard client.helloReceived else {
            client.send(.error(HostErrorReply(code: .helloRequired, message: "Send hello first.")))
            client.closeAfterFlush()
            return
        }
        if handleForWaitingCreate(message, from: client) { return }
        switch message {
        case .hello:
            break
        case .listSessions:
            client.send(.sessions(sessions.values.map { $0.info() }.sorted { $0.createdAt < $1.createdAt }))
        case .create(let create):
            self.create(create, from: client)
        case .attach(let id, let stream):
            guard let session = session(id, for: client) else { return }
            guard !session.closing else {
                client.send(.error(HostErrorReply(code: .unknownSession, message: "Terminal \(id) is closing.", sessionID: id)))
                return
            }
            attach(session, to: client, received: session.receipt.open(stream))
        case .detach(let id):
            guard let session = session(id, for: client) else { return }
            if session.attachedClient === client { detachClient(from: session) }
        case .input(let id, let bytes):
            // A client that attached again on a new connection can have left
            // input in the old one: the rest of a paste that was closed.
            guard let attached = sessions[id]?.attachedClient, attached === client else { return }
            sessions[id]?.receipt.received(bytes.count)
            if sessions[id]?.write(bytes) == true { sendInputRefused(id, to: client) }
        case .resize(let resize):
            guard let session = session(resize.sessionID, for: client) else { return }
            session.cols = resize.cols
            session.rows = resize.rows
            if session.masterFD >= 0 {
                let result = dependencies.setSize(session.masterFD, resize.cols, resize.rows, resize.xpixel, resize.ypixel)
                if result != 0 { logger.error("TIOCSWINSZ failed session=\(resize.sessionID, privacy: .public) errno=\(result, privacy: .public)") }
            }
        case .setMetadata(let id, let blob):
            sessions[id]?.clientMetadata = blob
        case .kill(let id, let sig):
            guard let session = session(id, for: client), !session.isExited else { return }
            signal(session.pid, sig)
        case .close(let id):
            if let session = sessions[id] { terminate(session) }
        case .forget(let id):
            if let session = sessions[id], session.isExited { terminate(session) }
        case .heartbeat:
            client.send(.heartbeat)
        case .shutdown:
            shutdown()
        case .restoreComplete(let claimed):
            restoreComplete(claimed: Set(claimed))
        case .helloAck, .sessions, .created, .attached, .output, .snapshot, .exited, .error:
            client.send(.error(HostErrorReply(code: .malformed, message: "\(message.type) is helper-to-client only.")))
        }
    }

    /// What a client sends for a Terminal Session whose `create` still waits
    /// is meant for the new shell, not for the one that is closing. Returns
    /// false for anything else.
    private func handleForWaitingCreate(_ message: HostMessage, from client: HostClientConnection) -> Bool {
        func isWaiting(_ id: UUID) -> Bool { createsAfterDrop[id]?.client === client }
        switch message {
        case .input(let id, let bytes) where isWaiting(id):
            if createsAfterDrop[id]?.take(bytes) == true { sendInputRefused(id, to: client) }
        case .resize(let resize) where isWaiting(resize.sessionID):
            createsAfterDrop[resize.sessionID]?.create.spec.cols = resize.cols
            createsAfterDrop[resize.sessionID]?.create.spec.rows = resize.rows
            createsAfterDrop[resize.sessionID]?.create.xpixel = resize.xpixel
            createsAfterDrop[resize.sessionID]?.create.ypixel = resize.ypixel
        case .setMetadata(let id, let blob) where isWaiting(id):
            createsAfterDrop[id]?.create.clientMetadata = blob
        case .close(let id) where isWaiting(id), .forget(let id) where isWaiting(id):
            createsAfterDrop[id] = nil
            logger.info("waiting create withdrawn session=\(id, privacy: .public)")
        default:
            return false
        }
        return true
    }

    private func sendInputRefused(_ id: UUID, to client: HostClientConnection) {
        client.send(.error(HostErrorReply(code: .inputRefused, message: "The program isn't reading its input.", sessionID: id)))
    }

    private func session(_ id: UUID, for client: HostClientConnection) -> PTYSession? {
        guard let session = sessions[id] else {
            client.send(.error(HostErrorReply(code: .unknownSession, message: "No terminal \(id).", sessionID: id)))
            return nil
        }
        return session
    }

    private func create(_ create: HostCreate, from client: HostClientConnection, input: PTYInputQueue = PTYInputQueue(), receipt: InputReceipt? = nil) {
        if let existing = sessions[create.sessionID], existing.closing {
            logger.info("create waits for the closing session=\(create.sessionID, privacy: .public) to be dropped")
            if createsAfterDrop[create.sessionID]?.client === client {
                createsAfterDrop[create.sessionID]?.create = create
                _ = createsAfterDrop[create.sessionID]?.receipt.open(create.inputStream)
            } else {
                // What another connection sent for it goes with that one.
                createsAfterDrop[create.sessionID] = WaitingCreate(create: create, client: client, receipt: InputReceipt(startingWith: create.inputStream))
            }
            return
        }
        if let existing = sessions[create.sessionID] {
            // A retry after a client crashed mid-create: same Terminal Session.
            let received = existing.receipt.open(create.inputStream)
            client.send(.created(sessionID: existing.id, pid: existing.pid, inputReceived: received))
            attach(existing, to: client, received: received)
            return
        }
        guard !shuttingDown else {
            client.send(.error(HostErrorReply(code: .spawnFailed, message: "The helper is shutting down.", sessionID: create.sessionID)))
            return
        }
        let child: SpawnedChild
        do {
            child = try dependencies.spawner.spawn(create.spec, xpixel: create.xpixel, ypixel: create.ypixel)
        } catch {
            logger.error("spawn failed session=\(create.sessionID, privacy: .public) path=\(create.spec.path, privacy: .public): \(String(describing: error), privacy: .public)")
            client.send(.error(HostErrorReply(code: .spawnFailed, message: "Couldn't start \(create.spec.path): \(error)", sessionID: create.sessionID)))
            return
        }
        let session = PTYSession(id: create.sessionID, child: child, cols: create.spec.cols, rows: create.spec.rows, createdAt: dependencies.scheduler.now, ringCapacity: configuration.ringCapacity, clientMetadata: create.clientMetadata, input: input, receipt: receipt ?? InputReceipt(startingWith: create.inputStream), queue: queue)
        session.onOutput = { [weak self] session, chunk in self?.forward(chunk, from: session) }
        sessions[session.id] = session
        session.attachedClient = client
        session.start()
        session.flushEarlierInput()
        watchChild(session)
        logger.info("spawned session=\(session.id, privacy: .public) pid=\(child.pid, privacy: .public) sessions=\(self.sessions.count, privacy: .public)")
        observer?(.spawned(session.id, pid: child.pid))
        client.send(.created(sessionID: session.id, pid: child.pid, inputReceived: session.receipt.count))
        updateIdleTimer()
    }

    private func attach(_ session: PTYSession, to client: HostClientConnection, received: UInt64?) {
        if let previous = session.attachedClient, previous !== client {
            detachClient(from: session)
        } else if session.attachedClient == nil {
            // Input carried over from an older helper may end inside a paste.
            session.closeOpenPaste()
        }
        session.unclaimedTimer?.cancel()
        session.unclaimedTimer = nil
        session.unclaimedDeadline = nil
        session.attachedClient = client
        let snapshot = session.replaySnapshot()
        var offset = 0
        while offset < snapshot.count {
            let end = min(offset + configuration.snapshotChunk, snapshot.count)
            client.send(.snapshot(sessionID: session.id, snapshot.subdata(in: offset..<end)))
            offset = end
        }
        var info = session.info()
        info.inputReceived = received
        client.send(.attached(info))
        // In the same turn as the attach, so an alert is either in this or in
        // the output that follows, never in both.
        session.missedAlerts = nil
        if let status = session.exitStatus {
            client.send(.exited(HostExited(sessionID: session.id, status: status, runtimeMilliseconds: session.runtimeMilliseconds)))
        } else if session.modes.alternateScreenActive, session.masterFD >= 0 {
            // A full-screen program redraws itself, which fixes whatever the
            // raw replay got wrong.
            let group = dependencies.foregroundGroup(session.masterFD)
            if group > 0 { signal(group, SIGWINCH) }
        }
        applyBackpressure(session, client: client)
    }

    private func detachClient(from session: PTYSession) {
        if let client = session.attachedClient {
            blocked[client.id]?.remove(session.id)
        }
        session.attachedClient = nil
        session.closeOpenPaste()
        if session.isReadingSuspended {
            session.resumeReading()
            observer?(.readingResumed(session.id))
        }
    }

    // MARK: - Output and backpressure

    private func forward(_ chunk: Data, from session: PTYSession) {
        session.hear(chunk, at: dependencies.scheduler.now)
        guard let client = session.attachedClient else {
            observer?(.buffered(session.id, bytes: chunk.count))
            return
        }
        var offset = 0
        while offset < chunk.count {
            let end = min(offset + HostFrame.maxDataChunk, chunk.count)
            client.send(.output(sessionID: session.id, chunk.subdata(in: offset..<end)))
            offset = end
        }
        applyBackpressure(session, client: client)
    }

    private func applyBackpressure(_ session: PTYSession, client: HostClientConnection) {
        guard client.pendingBytes > configuration.highWater, !session.isReadingSuspended, !session.isExited else { return }
        session.suspendReading()
        blocked[client.id, default: []].insert(session.id)
        logger.debug("reading suspended session=\(session.id, privacy: .public) pending=\(client.pendingBytes, privacy: .public)")
        observer?(.readingSuspended(session.id))
    }

    private func clientDrained(_ client: HostClientConnection) {
        guard let ids = blocked.removeValue(forKey: client.id) else { return }
        for id in ids {
            guard let session = sessions[id], session.isReadingSuspended else { continue }
            session.resumeReading()
            logger.debug("reading resumed session=\(id, privacy: .public)")
            observer?(.readingResumed(id))
        }
    }

    private func clientClosed(_ client: HostClientConnection) {
        clients.removeValue(forKey: client.id)
        blocked.removeValue(forKey: client.id)
        createsAfterDrop = createsAfterDrop.filter { $0.value.client !== client }
        for session in sessions.values where session.attachedClient === client {
            detachClient(from: session)
        }
        logger.info("client closed id=\(client.id, privacy: .public) clients=\(self.clients.count, privacy: .public)")
        observer?(.clientClosed)
        clientClosedHandler?()
        updateIdleTimer()
    }

    // MARK: - Exit and termination

    private func childExited(_ session: PTYSession, status: Int32) {
        guard sessions[session.id] === session, !session.isExited else { return }
        session.drain()
        session.markExited(status: status)
        session.watch = nil
        logger.info("reaped session=\(session.id, privacy: .public) pid=\(session.pid, privacy: .public) status=\(status, privacy: .public)")
        observer?(.reaped(session.id, status: status))
        if session.closing {
            session.attachedClient?.send(.exited(HostExited(sessionID: session.id, status: status, runtimeMilliseconds: session.runtimeMilliseconds)))
            drop(session)
            if terminations[session.pid] != nil, groupIsGone(session.pid) {
                terminations.removeValue(forKey: session.pid)?.work.cancel()
                observer?(.terminationFinished(pgid: session.pid))
            }
        } else {
            session.closeMaster()
            session.attachedClient?.send(.exited(HostExited(sessionID: session.id, status: status, runtimeMilliseconds: session.runtimeMilliseconds)))
        }
        updateIdleTimer()
    }

    /// The one shutdown routine for close, forget, unclaimed and shutdown:
    /// SIGHUP to the group and the tty hung up, then SIGTERM, then SIGKILL,
    /// while any member of the group is left. The shell is always reaped and
    /// the record and ring dropped.
    private func terminate(_ session: PTYSession) {
        guard !session.closing else { return }
        session.closing = true
        session.unclaimedTimer?.cancel()
        session.unclaimedTimer = nil
        session.unclaimedDeadline = nil
        if session.attachedClient != nil { detachClient(from: session) }
        if session.isExited {
            drop(session)
            return
        }
        let pgid = session.pid
        // Armed before the signal, as in `escalate`.
        escalate(pgid: pgid, next: [SIGTERM, SIGKILL])
        signal(pgid, SIGHUP)
        session.closeMaster()
    }

    private func escalate(pgid: pid_t, next: [Int32], after delay: TimeInterval? = nil) {
        guard let signal = next.first else {
            terminations.removeValue(forKey: pgid)
            observer?(.terminationFinished(pgid: pgid))
            updateIdleTimer()
            return
        }
        let delay = delay ?? configuration.escalationDelay
        let work = dependencies.scheduler.schedule(after: delay, on: queue) { [weak self] in
            guard let self, terminations[pgid] != nil else { return }
            if groupIsGone(pgid) {
                terminations.removeValue(forKey: pgid)
                observer?(.terminationFinished(pgid: pgid))
                updateIdleTimer()
                return
            }
            let rest = Array(next.dropFirst())
            if rest.isEmpty {
                self.signal(pgid, signal)
                escalate(pgid: pgid, next: rest)
            } else {
                // Arm the next step first, so whoever sees this signal (a
                // test advancing a manual clock) finds that step pending.
                escalate(pgid: pgid, next: rest)
                self.signal(pgid, signal)
            }
        }
        terminations[pgid] = PendingTermination(work: work, remaining: next, dueAt: dependencies.scheduler.uptime + .seconds(delay))
    }

    private func groupIsGone(_ pgid: pid_t) -> Bool {
        // The leader still unreaped keeps the group alive as a zombie, so
        // only trust ESRCH once nobody holds that pid any more.
        let leaderAlive = sessions.values.contains { $0.pid == pgid && !$0.isExited }
        return !leaderAlive && dependencies.signalGroup(pgid, 0) == ESRCH
    }

    private func signal(_ pgid: pid_t, _ signal: Int32) {
        let result = dependencies.signalGroup(pgid, signal)
        logger.info("signal \(signal, privacy: .public) to group \(pgid, privacy: .public) -> \(result, privacy: .public)")
        observer?(.signalled(pgid: pgid, signal: signal))
    }

    private func drop(_ session: PTYSession) {
        session.closeMaster()
        session.onOutput = nil
        sessions.removeValue(forKey: session.id)
        logger.info("dropped session=\(session.id, privacy: .public) sessions=\(self.sessions.count, privacy: .public)")
        observer?(.dropped(session.id))
        if let waiting = createsAfterDrop.removeValue(forKey: session.id), clients[waiting.client.id] === waiting.client {
            create(waiting.create, from: waiting.client, input: waiting.input, receipt: waiting.receipt)
        }
        updateIdleTimer()
    }

    private func restoreComplete(claimed: Set<UUID>) {
        var kept = 0
        for session in sessions.values where !claimed.contains(session.id) && session.attachedClient == nil && !session.closing {
            if session.isExited {
                armUnclaimed(session, after: configuration.unclaimedGrace)
            } else {
                kept += 1
            }
        }
        if kept > 0 { logger.notice("restore complete: \(kept, privacy: .public) unclaimed terminal(s) keep running") }
    }

    private func armUnclaimed(_ session: PTYSession, after delay: TimeInterval) {
        session.unclaimedTimer?.cancel()
        let id = session.id
        // A date from a handoff can be anything if the clock was set.
        let delay = min(delay, configuration.unclaimedGrace)
        session.unclaimedDeadline = dependencies.scheduler.uptime + .seconds(delay)
        session.unclaimedTimer = dependencies.scheduler.schedule(after: delay, on: queue) { [weak self] in
            guard let self, let session = sessions[id], session.attachedClient == nil, session.isExited else { return }
            logger.info("unclaimed session=\(id, privacy: .public) dropped after grace")
            terminate(session)
        }
    }

    private func shutdown() {
        logger.notice("shutdown requested sessions=\(self.sessions.count, privacy: .public)")
        shuttingDown = true
        for session in Array(sessions.values) { terminate(session) }
        updateIdleTimer()
    }

    // MARK: - Handoff across exec (#0716)

    public enum HandoffError: Error, Equatable {
        case clientConnected
        case shuttingDown
    }

    public struct HandoffReadiness: Equatable, Sendable {
        /// A client that completed hello is connected.
        public var helloClients: Bool
        /// No Terminal Sessions and no terminations pending.
        public var isEmpty: Bool

        public init(helloClients: Bool, isEmpty: Bool) {
            self.helloClients = helloClients
            self.isEmpty = isEmpty
        }
    }

    /// Call on `queue`.
    public func handoffReadiness() -> HandoffReadiness {
        dispatchPrecondition(condition: .onQueue(queue))
        return HandoffReadiness(helloClients: clients.values.contains { $0.helloReceived }, isEmpty: sessions.isEmpty && terminations.isEmpty)
    }

    /// Everything the next image needs. Changes nothing. Refused while a
    /// client that said hello is connected (it would lose its Terminal
    /// Sessions mid-use) or while shutting down. Call on `queue`.
    public func exportHandoff() throws -> HostHandoffState {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !shuttingDown, !exited else { throw HandoffError.shuttingDown }
        guard !clients.values.contains(where: { $0.helloReceived }) else { throw HandoffError.clientConnected }
        // Without a hello'd client nothing is attached, blocked or waiting
        // to be created, so none of that needs carrying.
        let ordered = sessions.values.sorted { $0.createdAt < $1.createdAt }
        let pending = terminations.map { HostHandoffState.Termination(pgid: $0.key, remainingSignals: $0.value.remaining, dueAt: handoffDate($0.value.dueAt)) }.sorted { $0.pgid < $1.pgid }
        return HostHandoffState(writtenByHelperVersion: HostProtocolVersion.helperVersion, protocolVersion: HostProtocolVersion.current, writtenAt: dependencies.scheduler.now, sessions: ordered.map { $0.handoffState(unclaimedDeadline: $0.unclaimedDeadline.map(handoffDate)) }, terminations: pending)
    }

    /// The handoff carries dates: now plus what is left of the wait.
    private func handoffDate(_ deadline: Duration) -> Date {
        let left = max(.zero, deadline - dependencies.scheduler.uptime)
        return dependencies.scheduler.now.addingTimeInterval(left / .seconds(1))
    }

    /// Rebuilds the registry from a handed-over state, on the inherited
    /// masters. Call on `queue`, before `start()`.
    public func resume(from state: HostHandoffState, fdControl: any HostFDControl) {
        dispatchPrecondition(condition: .onQueue(queue))
        let now = dependencies.scheduler.now
        var invalid: [PTYSession] = []
        for saved in state.sessions {
            let session = PTYSession(restoring: saved, queue: queue)
            session.onOutput = { [weak self] session, chunk in self?.forward(chunk, from: session) }
            sessions[session.id] = session
            if session.masterFD >= 0 {
                if fdControl.isValidTerminal(session.masterFD) {
                    fdControl.setCloseOnExec(session.masterFD, true)
                    session.start()
                    session.flushEarlierInput()
                } else {
                    logger.error("handoff: master \(session.masterFD, privacy: .public) of session=\(session.id, privacy: .public) is not valid")
                    session.abandonMaster()
                    if !session.isExited { invalid.append(session) }
                }
            }
            if !session.isExited {
                watchChild(session)
            }
            // An older helper also saved one for a running terminal.
            if let deadline = saved.unclaimedDeadline, !session.closing, session.isExited {
                armUnclaimed(session, after: max(0, deadline.timeIntervalSince(now)))
            }
        }
        for termination in state.terminations {
            escalate(pgid: termination.pgid, next: termination.remainingSignals, after: min(configuration.escalationDelay, max(0, termination.dueAt.timeIntervalSince(now))))
        }
        for session in invalid where !session.closing {
            terminate(session)
        }
        logger.notice("resumed from handoff: sessions=\(state.sessions.count, privacy: .public) version=\(state.stateVersion, privacy: .public) previous=\(state.writtenByHelperVersion, privacy: .public)")
        updateIdleTimer()
    }

    public struct SalvageResult: Equatable, Sendable {
        public var kept: Int
        public var ended: Int

        public init(kept: Int, ended: Int) {
            self.kept = kept
            self.ended = ended
        }
    }

    /// A handoff that can't be used. A listed shell that really is our child
    /// and whose master is still a terminal keeps running, as a Terminal
    /// Session with a new id and no history: the app shows it as a recovered
    /// one. Without a master nothing could ever reach the shell again, so it
    /// goes through the termination routine; with no readable table that is
    /// every child. `beforeEnding` gets their number first. Call on `queue`.
    @discardableResult
    public func salvage(_ entries: [HostHandoffSalvageEntry]?, fdControl: any HostFDControl, beforeEnding: (Int) -> Void = { _ in }) -> SalvageResult {
        dispatchPrecondition(condition: .onQueue(queue))
        let children = Set(fdControl.childPIDs()).filter { $0 > 1 }
        var kept: Set<pid_t> = []
        var keptMasters: Set<Int32> = []
        // A damaged list can name one master twice; closing it for the second
        // entry would hang up the shell kept for the first.
        for entry in entries ?? [] where entry.masterFD > 2 && !keptMasters.contains(entry.masterFD) {
            guard children.contains(entry.pid), !kept.contains(entry.pid), fdControl.isValidTerminal(entry.masterFD) else {
                fdControl.close(entry.masterFD)
                continue
            }
            kept.insert(entry.pid)
            keptMasters.insert(entry.masterFD)
            keep(pid: entry.pid, masterFD: entry.masterFD, fdControl: fdControl)
        }
        let ended = (entries.map { Set($0.map(\.pid)).intersection(children) } ?? children).subtracting(kept)
        logger.error("handoff unusable: keeping \(kept.count, privacy: .public) inherited shells, terminating \(ended.count, privacy: .public)")
        if !ended.isEmpty { beforeEnding(ended.count) }
        for pid in ended.sorted() {
            adoptForTermination(pid: pid)
        }
        updateIdleTimer()
        return SalvageResult(kept: kept.count, ended: ended.count)
    }

    private func keep(pid: pid_t, masterFD: Int32, fdControl: any HostFDControl) {
        fdControl.setCloseOnExec(masterFD, true)
        let size = dependencies.getSize(masterFD) ?? (cols: 80, rows: 24)
        let session = PTYSession(id: UUID(), child: SpawnedChild(masterFD: masterFD, pid: pid), cols: size.cols, rows: size.rows, createdAt: dependencies.scheduler.now, ringCapacity: configuration.ringCapacity, clientMetadata: nil, queue: queue)
        session.onOutput = { [weak self] session, chunk in self?.forward(chunk, from: session) }
        sessions[session.id] = session
        session.start()
        watchChild(session)
        logger.notice("salvaged pid=\(pid, privacy: .public) as session=\(session.id, privacy: .public)")
    }

    /// Takes on a child it has no record for, only to terminate and reap
    /// it. Call on `queue`.
    public func adoptForTermination(pid: pid_t) {
        dispatchPrecondition(condition: .onQueue(queue))
        let session = PTYSession(id: UUID(), child: SpawnedChild(masterFD: -1, pid: pid), cols: 80, rows: 24, createdAt: dependencies.scheduler.now, ringCapacity: 1, clientMetadata: nil, queue: queue)
        sessions[session.id] = session
        watchChild(session)
        terminate(session)
    }

    private func watchChild(_ session: PTYSession) {
        session.watch = dependencies.childWatcher.watch(pid: session.pid, queue: queue) { [weak self, weak session] status in
            guard let self, let session else { return }
            self.childExited(session, status: status)
        }
    }

    /// Terminal Sessions whose program still runs. Call on `queue`.
    public var runningCount: Int {
        dispatchPrecondition(condition: .onQueue(queue))
        return sessions.values.filter { !$0.isExited && !$0.closing }.count
    }

    /// Every Terminal Session through the termination routine, then exit.
    /// Call on `queue`.
    public func shutdownOnQueue() {
        dispatchPrecondition(condition: .onQueue(queue))
        shutdown()
    }

    /// Exit at once, holding nothing: launchd starts the replacement on the
    /// next lookup. Call on `queue`. False, without exiting, when a Terminal
    /// Session or termination appeared since the decision.
    @discardableResult
    public func exitForReplacement() -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard sessions.isEmpty, terminations.isEmpty else {
            logger.notice("replaced on disk, but something is held now; not exiting")
            return false
        }
        logger.notice("replaced on disk with nothing held")
        exitNow()
        return true
    }

    // MARK: - Lifetime

    private func updateIdleTimer() {
        guard !exited else { return }
        let nothingLeft = sessions.isEmpty && terminations.isEmpty
        if shuttingDown, nothingLeft {
            exitNow()
            return
        }
        guard nothingLeft, clients.isEmpty else {
            idleTimer?.cancel()
            idleTimer = nil
            return
        }
        guard idleTimer == nil else { return }
        idleTimer = dependencies.scheduler.schedule(after: configuration.idleExitGrace, on: queue) { [weak self] in
            guard let self else { return }
            idleTimer = nil
            guard sessions.isEmpty, terminations.isEmpty, clients.isEmpty else { return }
            exitNow()
        }
    }

    private func exitNow() {
        guard !exited else { return }
        exited = true
        logger.notice("exiting: no terminals and no clients")
        for client in Array(clients.values) { client.close() }
        observer?(.exiting)
        dependencies.exitProcess()
    }
}
