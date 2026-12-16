// HostClient.swift

import BattyXPCCore
import Darwin
import Foundation
import HostProtocol
import notify
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostClient")

/// How the client gets its socket to the helper. XPC in production; a socket
/// pair in tests, with the test playing the helper.
nonisolated protocol HostChannelOpening: Sendable {
    func open(completion: @escaping @Sendable (_ fd: Int32?, _ reason: String?) -> Void)
}

/// Tells the client that BattyHost has started listening (#0962), so a
/// connect waiting out its backoff can retry at once.
nonisolated protocol HostReadySignaling: Sendable {
    func observe(on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) -> any HostReadyObservation
}

nonisolated protocol HostReadyObservation: Sendable {
    func cancel()
}

nonisolated struct NoHostReadySignal: HostReadySignaling {
    private struct Observation: HostReadyObservation {
        func cancel() {}
    }

    func observe(on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) -> any HostReadyObservation {
        Observation()
    }
}

/// BattyHost's `hostReadyNotification`, a Darwin notification.
nonisolated struct DarwinHostReadySignal: HostReadySignaling {
    let name: String

    private struct Observation: HostReadyObservation {
        let token: Int32
        func cancel() { notify_cancel(token) }
    }

    func observe(on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) -> any HostReadyObservation {
        var token: Int32 = 0
        let status = notify_register_dispatch(name, &token, queue) { _ in handler() }
        if status != NOTIFY_STATUS_OK {
            logger.error("can't observe \(name, privacy: .public) (status \(status, privacy: .public))")
            return NoHostReadySignal().observe(on: queue, handler)
        }
        return Observation(token: token)
    }
}

/// Looks up BattyHost's Mach service (launchd starts it on demand), checks
/// its code signature and asks it for a socket.
nonisolated struct XPCHostChannelOpener: HostChannelOpening {
    let machServiceName: String

    func open(completion: @escaping @Sendable (Int32?, String?) -> Void) {
        nonisolated(unsafe) let connection = NSXPCConnection(machServiceName: machServiceName)
        connection.remoteObjectInterface = XPCInterfaces.hostBootstrap
        OutgoingCodeSigningEnforcement.apply(to: connection, context: "HostClient")
        let once = HostOnce()
        connection.invalidationHandler = { @Sendable in
            if once.claim() { completion(nil, "The terminal helper isn't available.") }
        }
        connection.resume()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            if once.claim() { completion(nil, error.localizedDescription) }
            connection.invalidate()
        } as? BattyHostBootstrap
        guard let proxy else {
            if once.claim() { completion(nil, "The terminal helper has the wrong interface.") }
            connection.invalidate()
            return
        }
        proxy.openChannel(clientKind: "app") { handle, reason in
            // The handle owns its descriptor; keep a duplicate.
            let fd = handle.map { dup($0.fileDescriptor) }
            if once.claim() {
                completion(fd.flatMap { $0 >= 0 ? $0 : nil }, reason)
            } else if let fd, fd >= 0 {
                Darwin.close(fd)
            }
            connection.invalidate()
        }
    }
}

/// How long the app keeps trying to reach its helper before falling back
/// (#0716). A helper replaced by an update rejects connections until it has
/// exec'd its new image, which takes a debounce, a probe of up to 5 s and
/// a check-in; an incompatible one takes a 4 s escalation and an exit.
nonisolated struct HostConnectRetryPolicy: Sendable {
    var delays: [TimeInterval] = [0.25, 0.5, 1, 2]
    var bound: TimeInterval = 20

    static let standard = HostConnectRetryPolicy()
    /// One attempt, as before #0716.
    static let none = HostConnectRetryPolicy(delays: [], bound: 0)

    func delay(afterAttempt attempt: Int) -> TimeInterval {
        guard let last = delays.last else { return 0 }
        return attempt < delays.count ? delays[attempt] : last
    }
}

nonisolated final class HostFlushResult: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool {
        lock.withLock { stored }
    }

    func set(_ value: Bool) {
        lock.withLock { stored = value }
    }
}

nonisolated final class HostOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }
}

/// The app's one connection to BattyHost (#0696). Frames are demultiplexed by
/// Terminal Session id to their transports. All state lives on `queue`.
///
/// **The main thread never waits synchronously on `queue`.** Handlers run on
/// `queue` and a Tab's bridge blocks it in `waitForPendingOutput` (the
/// backpressure that stalls a fast producer); that parse can wait on
/// ghostty's app mailbox, which only a main-thread tick drains. So a
/// `queue.sync` from the main thread could deadlock. Status is mirrored
/// under `statusLock` for synchronous readers, and `flushPending` waits a
/// bounded time instead of `queue.sync`.
nonisolated final class HostClient: @unchecked Sendable {
    enum Status: Sendable, Equatable {
        case disabled
        case connecting
        case connected(helperPID: Int32, helperVersion: String, protocolVersion: Int)
        case versionMismatch(helper: Int?, app: Int)
        case unavailable(String)

        var isUsable: Bool {
            switch self {
            case .connecting, .connected: true
            default: false
            }
        }
    }

    typealias Handler = @Sendable (HostMessage) -> Void

    static let shared: HostClient = {
        let variant = currentVariant
        return HostClient(
            opener: XPCHostChannelOpener(machServiceName: ServiceNames.hostMachService(for: variant)),
            retry: .standard,
            nudge: { postCheckNudge() },
            ready: DarwinHostReadySignal(name: ServiceNames.hostReadyNotification(for: variant))
        )
    }()

    private static var currentVariant: ServiceNames.Variant {
        ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod
    }

    /// Asks this variant's helper to check whether its executable was
    /// replaced. Never starts a helper: the notification isn't a launch event.
    static func postCheckNudge() {
        notify_post(ServiceNames.hostCheckNotification(for: currentVariant))
    }

    /// Debug: "Pretend protocol v2" in Settings › Advanced.
    static let protocolOverrideKey = "co.sstools.Batty.hostProtocolVersionOverride"

    let queue = DispatchQueue(label: "co.sstools.Batty.HostClient")
    private let opener: any HostChannelOpening
    private let clock: any SchedulingClock
    private let heartbeatInterval: TimeInterval
    private let helloTimeout: TimeInterval
    private let protocolVersion: Int
    private var status: Status = .disabled
    private let statusLock = NSLock()
    private var publishedStatus: Status = .disabled
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var outgoing = Data()
    private var decoder = HostFrameDecoder()
    private var handlers: [UUID: Handler] = [:]
    private var waitingForConnection: [(message: HostMessage, onFailure: (@Sendable () -> Void)?)] = []
    private var listWaiters: [@Sendable ([HostSessionInfo]?) -> Void] = []
    private var heartbeat: HeartbeatMonitor?
    private var heartbeatTask: Task<Void, Never>?
    private var generation = 0
    private var statusObservers: [@Sendable (Status) -> Void] = []
    private let retry: HostConnectRetryPolicy
    private let nudge: @Sendable () -> Void
    private var firstAttemptAt: Date?
    private var attempts = 0
    private var retryTask: Task<Void, Never>?
    private let ready: any HostReadySignaling
    private var readyObservation: (any HostReadyObservation)?
    private var attemptInFlight = false
    private var readySeen = false

    init(opener: any HostChannelOpening, clock: any SchedulingClock = SystemClock(), heartbeatInterval: TimeInterval = 5, helloTimeout: TimeInterval = 5, protocolVersion: Int? = nil, retry: HostConnectRetryPolicy = .none, nudge: @escaping @Sendable () -> Void = {}, ready: any HostReadySignaling = NoHostReadySignal()) {
        self.opener = opener
        self.retry = retry
        self.nudge = nudge
        self.ready = ready
        self.clock = clock
        self.heartbeatInterval = heartbeatInterval
        self.helloTimeout = helloTimeout
        let override = UserDefaults.standard.integer(forKey: Self.protocolOverrideKey)
        self.protocolVersion = protocolVersion ?? (override > 0 ? override : HostProtocolVersion.current)
    }

    /// Safe from any thread, including the main thread while `queue` is
    /// blocked on a parse.
    var currentStatus: Status {
        statusLock.withLock { publishedStatus }
    }

    var helperPID: pid_t? {
        guard case .connected(let pid, _, _) = currentStatus else { return nil }
        return pid
    }

    /// Called on the client's queue with every status change.
    func observeStatus(_ observer: @escaping @Sendable (Status) -> Void) {
        queue.async { [self] in
            statusObservers.append(observer)
            observer(status)
        }
    }

    /// Connects unless already connecting or connected. A failed connection
    /// is retried only by calling this again.
    func start() {
        queue.async { [self] in
            switch status {
            case .connecting, .connected: return
            default: break
            }
            setStatus(.connecting)
            firstAttemptAt = clock.now
            attempts = 0
            readySeen = false
            if readyObservation == nil, !retry.delays.isEmpty {
                readyObservation = ready.observe(on: queue) { [weak self] in self?.helperReady() }
            }
            logger.info("connecting to the terminal helper")
            attempt()
        }
    }

    /// The helper posted that it is listening. While waiting out a retry
    /// delay, try now; during an attempt, retry as soon as it fails.
    private func helperReady() {
        guard case .connecting = status else { return }
        guard !attemptInFlight else {
            readySeen = true
            return
        }
        logger.info("terminal helper ready; retrying now")
        retryTask?.cancel()
        retryTask = nil
        attempt()
    }

    private func attempt() {
        attemptInFlight = true
        generation += 1
        let current = generation
        opener.open { [weak self] fd, reason in
                guard let self else {
                    if let fd { Darwin.close(fd) }
                    return
                }
                queue.async {
                    guard current == self.generation else {
                        if let fd { Darwin.close(fd) }
                        return
                    }
                    guard let fd else {
                        self.attemptFailed(reason ?? "The terminal helper isn't available.")
                        return
                    }
                    self.adopt(fd: fd)
                }
            }
    }

    /// While connecting: try again after a delay, until the bound from the
    /// first attempt, nudging the helper to check whether it was replaced.
    /// Queued frames and list requests stay queued meanwhile.
    private func attemptFailed(_ reason: String) {
        guard case .connecting = status else { return }
        attemptInFlight = false
        closeSocket()
        nudge()
        let elapsed = clock.now.timeIntervalSince(firstAttemptAt ?? clock.now)
        let retryNow = readySeen
        readySeen = false
        let delay = retryNow ? 0 : retry.delay(afterAttempt: attempts)
        attempts += 1
        guard !retry.delays.isEmpty, elapsed + delay <= retry.bound else {
            fail(.unavailable(reason))
            return
        }
        if retryNow {
            logger.notice("terminal helper attempt \(self.attempts, privacy: .public) failed (\(reason, privacy: .public)); it posted ready, retrying now")
            attempt()
            return
        }
        logger.notice("terminal helper attempt \(self.attempts, privacy: .public) failed (\(reason, privacy: .public)); retrying in \(delay, privacy: .public)s")
        generation += 1
        let current = generation
        let clock = clock
        retryTask = Task { [weak self] in
            await clock.sleep(for: .milliseconds(Int(delay * 1000)))
            guard let self, !Task.isCancelled else { return }
            self.queue.async {
                guard current == self.generation, case .connecting = self.status else { return }
                self.attempt()
            }
        }
    }

    func register(_ sessionID: UUID, handler: @escaping Handler) {
        queue.async { self.handlers[sessionID] = handler }
    }

    func unregister(_ sessionID: UUID) {
        queue.async { self.handlers.removeValue(forKey: sessionID) }
    }

    /// Sends now when connected, after `helloAck` while connecting. Returns
    /// false, on the queue, when it can't be sent at all.
    func send(_ message: HostMessage, onFailure: (@Sendable () -> Void)? = nil) {
        queue.async { [self] in
            switch status {
            case .connected:
                write(message)
            case .connecting:
                waitingForConnection.append((message, onFailure))
            default:
                onFailure?()
            }
        }
    }

    /// Waits for the connection while connecting; nil when it can't be
    /// asked or the connection is lost first.
    func listSessions(_ completion: @escaping @Sendable ([HostSessionInfo]?) -> Void) {
        queue.async { [self] in
            switch status {
            case .connected:
                listWaiters.append(completion)
                write(.listSessions)
            case .connecting:
                listWaiters.append(completion)
                waitingForConnection.append((.listSessions, nil))
            default:
                completion(nil)
            }
        }
    }

    /// For the quit path, where the process exits next: waits up to
    /// `timeout` for everything sent so far to reach the socket. False when
    /// something wasn't sent, including when `queue` is still held by a
    /// Tab's parse; the helper then detaches this client's Terminal Sessions
    /// when the socket closes, which is what a detach would have done.
    func flushPending(timeout: TimeInterval = 1) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let result = HostFlushResult()
        queue.async { [self] in
            if fd >= 0 { flush() }
            result.set(outgoing.isEmpty && waitingForConnection.isEmpty)
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else { return false }
        return result.value
    }

    /// Debug: every Terminal Session in the helper closes and it exits.
    func shutdownHelper() {
        send(.shutdown)
    }

    // MARK: - Socket

    private func adopt(fd: Int32) {
        self.fd = fd
        SIGPIPESuppression.apply(to: fd)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        decoder = HostFrameDecoder()
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        source.setCancelHandler { Darwin.close(fd) }
        readSource = source
        source.resume()
        write(.hello(HostHello(protocolVersion: protocolVersion, clientKind: "app")))
        let current = generation
        queue.asyncAfter(deadline: .now() + helloTimeout) { [weak self] in
            guard let self, current == generation, case .connecting = status, fd >= 0 else { return }
            attemptFailed("The terminal helper didn't answer.")
        }
    }

    private func readAvailable() {
        guard fd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0 else {
            if case .versionMismatch = status {
                closeSocket()
            } else if case .connecting = status {
                attemptFailed("The terminal helper closed the connection.")
            } else {
                fail(.unavailable("The terminal helper closed the connection."))
            }
            return
        }
        let frames: [HostFrame]
        do {
            frames = try decoder.append(Data(buffer[0..<count]))
        } catch {
            fail(.unavailable("The terminal helper sent a bad frame: \(error)"))
            return
        }
        heartbeat?.received(at: clock.now)
        for frame in frames {
            guard fd >= 0 else { return }
            guard let message = try? HostMessage(frame: frame) else {
                logger.error("malformed \(String(describing: frame.type), privacy: .public) from the helper")
                continue
            }
            handle(message)
        }
    }

    private func handle(_ message: HostMessage) {
        switch message {
        case .helloAck(let ack):
            guard case .connecting = status else { return }
            attemptInFlight = false
            logger.info("connected to helper pid=\(ack.helperPID, privacy: .public) version=\(ack.helperVersion, privacy: .public)")
            setStatus(.connected(helperPID: ack.helperPID, helperVersion: ack.helperVersion, protocolVersion: ack.protocolVersion))
            let waiting = waitingForConnection
            waitingForConnection.removeAll()
            waiting.forEach { write($0.message) }
            startHeartbeat()
        case .error(let error) where error.code == .protocolMismatch:
            logger.error("helper protocol mismatch: \(error.message, privacy: .public)")
            fail(.versionMismatch(helper: nil, app: protocolVersion), closeNow: false)
        case .error(let error):
            if let id = error.sessionID {
                handlers[id]?(message)
            } else {
                logger.error("helper error \(error.code.rawValue, privacy: .public): \(error.message, privacy: .public)")
            }
        case .sessions(let list):
            guard !listWaiters.isEmpty else { return }
            listWaiters.removeFirst()(list)
        case .heartbeat:
            break
        case .created(let id, _), .attach(let id), .detach(let id), .close(let id), .forget(let id),
             .output(let id, _), .snapshot(let id, _), .input(let id, _), .setMetadata(let id, _), .kill(let id, _):
            handlers[id]?(message)
        case .attached(let info):
            handlers[info.id]?(message)
        case .exited(let exited):
            handlers[exited.sessionID]?(message)
        case .resize(let resize):
            handlers[resize.sessionID]?(message)
        case .create(let create):
            handlers[create.sessionID]?(message)
        case .hello, .listSessions, .shutdown, .restoreComplete:
            break
        }
    }

    private func write(_ message: HostMessage) {
        guard fd >= 0 else { return }
        outgoing.append(message.encoded())
        flush()
    }

    private func flush() {
        while fd >= 0, !outgoing.isEmpty {
            let written = outgoing.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if written > 0 {
                outgoing.removeFirst(written)
                continue
            }
            if written < 0, errno == EINTR { continue }
            if written < 0, errno == EAGAIN {
                if writeSource == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
                    source.setEventHandler { [weak self] in self?.flush() }
                    writeSource = source
                    source.resume()
                }
                return
            }
            fail(.unavailable("Writing to the terminal helper failed (errno \(errno))."))
            return
        }
        writeSource?.cancel()
        writeSource = nil
    }

    private func closeSocket() {
        writeSource?.cancel()
        writeSource = nil
        readSource?.cancel()
        readSource = nil
        fd = -1
        outgoing.removeAll()
        heartbeatTask?.cancel()
        heartbeatTask = nil
        heartbeat = nil
    }

    private func fail(_ newStatus: Status, closeNow: Bool = true) {
        logger.notice("terminal helper connection: \(String(describing: newStatus), privacy: .public)")
        if closeNow { closeSocket() }
        retryTask?.cancel()
        retryTask = nil
        setStatus(newStatus)
        let unsent = waitingForConnection
        waitingForConnection.removeAll()
        unsent.forEach { $0.onFailure?() }
        let waiters = listWaiters
        listWaiters.removeAll()
        waiters.forEach { $0(nil) }
        let lost = HostMessage.error(HostErrorReply(code: .unknownSession, message: "Lost the terminal helper."))
        for handler in handlers.values { handler(lost) }
    }

    private func setStatus(_ newStatus: Status) {
        status = newStatus
        if case .connecting = newStatus {} else {
            readyObservation?.cancel()
            readyObservation = nil
            attemptInFlight = false
            readySeen = false
        }
        statusLock.withLock { publishedStatus = newStatus }
        if self === Self.shared {
            if case .connected(let pid, _, _) = newStatus {
                HostProcessIdentity.helperPID = pid
            } else {
                HostProcessIdentity.helperPID = nil
            }
        }
        statusObservers.forEach { $0(newStatus) }
    }

    // MARK: - Heartbeat

    private func startHeartbeat() {
        heartbeat = HeartbeatMonitor(interval: heartbeatInterval, missLimit: 3, now: clock.now)
        let interval = heartbeatInterval
        let clock = clock
        let current = generation
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                await clock.sleep(for: .seconds(interval))
                guard let self, !Task.isCancelled else { return }
                self.queue.async { self.heartbeatTick(generation: current) }
            }
        }
    }

    private func heartbeatTick(generation current: Int) {
        guard current == generation, var monitor = heartbeat else { return }
        let now = clock.now
        if monitor.isDead(at: now) {
            fail(.unavailable("The terminal helper stopped answering."))
            return
        }
        if monitor.due(at: now) {
            write(.heartbeat)
            monitor.sent(at: now)
            heartbeat = monitor
        }
    }
}

/// Settings' main-actor view of the client.
@MainActor
@Observable
final class HostClientStatusModel {
    static let shared = HostClientStatusModel(client: .shared)

    private(set) var status: HostClient.Status = .disabled
    private(set) var sessions: [HostSessionInfo] = []
    @ObservationIgnored let client: HostClient
    @ObservationIgnored private var observing = false

    init(client: HostClient) {
        self.client = client
    }

    /// Starts mirroring status; idempotent. Called from a Settings action
    /// or at launch, never from `body`.
    func observe() {
        guard !observing else { return }
        observing = true
        client.observeStatus { [weak self] status in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.status = status } }
        }
    }

    func refresh() {
        observe()
        client.listSessions { [weak self] list in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.sessions = list ?? [] } }
        }
    }
}
