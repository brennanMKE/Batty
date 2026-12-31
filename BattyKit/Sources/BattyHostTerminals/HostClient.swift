// HostClient.swift

import BattyXPCCore
import Darwin
import Foundation
import HostProtocol
import notify
import Observation
import OSLog
import BattySystemSupport
import BattyPaneModel
import BattyServe
import PTYShim
import BattyCLICore

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostClient")

/// How the client gets its socket to the helper. XPC in production; a socket
/// pair in tests, with the test playing the helper.
nonisolated package protocol HostChannelOpening: Sendable {
    func open(completion: @escaping @Sendable (_ fd: Int32?, _ reason: String?) -> Void)
    /// Like `open`, but a failure says whether a helper answered and was
    /// rejected, and which process it was.
    func openReportingPeer(completion: @escaping @Sendable (_ fd: Int32?, _ failure: HostChannelOpenFailure?) -> Void)
    /// Like `openReportingPeer(completion:)`, for a caller that may give the
    /// open up. After a cancel the completion may still come, or never.
    func openReportingPeer(cancellation: ChannelOpenCancellation, completion: @escaping @Sendable (_ fd: Int32?, _ failure: HostChannelOpenFailure?) -> Void)
}

/// Lets a client that stopped waiting for a helper's answer free what the
/// open still holds. NSXPC has no time limit of its own.
nonisolated package final class ChannelOpenCancellation: @unchecked Sendable {
    package init() {}

    private let lock = NSLock()
    private var cancelled = false
    private var handler: (@Sendable () -> Void)?

    /// Runs `handler` once, on the thread that cancels, or now if that has
    /// happened.
    package func onCancel(_ handler: @escaping @Sendable () -> Void) {
        let runNow = lock.withLock {
            if !cancelled { self.handler = handler }
            return cancelled
        }
        if runNow { handler() }
    }

    package func cancel() {
        let handler = lock.withLock {
            defer { self.handler = nil }
            cancelled = true
            return self.handler
        }
        handler?()
    }
}

nonisolated extension HostChannelOpening {
    func openReportingPeer(completion: @escaping @Sendable (Int32?, HostChannelOpenFailure?) -> Void) {
        open { fd, reason in
            completion(fd, fd == nil ? HostChannelOpenFailure(reason: reason ?? HostChannelOpenFailure.defaultReason) : nil)
        }
    }

    func openReportingPeer(cancellation: ChannelOpenCancellation, completion: @escaping @Sendable (Int32?, HostChannelOpenFailure?) -> Void) {
        openReportingPeer(completion: completion)
    }
}

/// Why an open produced no socket (#0965).
nonisolated package struct HostChannelOpenFailure: Sendable, Equatable {
    static let defaultReason = "The terminal helper isn't available."

    /// The short reason the status and the fallback show.
    var reason: String
    /// Domain, code and underlying error, for the log.
    var detail: String?
    /// The helper that answered, or 0 when none did.
    var peerPID: pid_t = 0
    /// A helper answered and failed this app's code-signing requirement.
    var rejected = false
    /// Nothing answered within the attempt's time limit.
    var silent = false
}

/// Logs an XPC failure with what `localizedDescription` hides: every
/// NSXPC failure reads "Couldn't communicate with a helper application."
nonisolated enum HostChannelFailure {
    /// `NSXPCConnectionCodeSigningRequirementFailure` (FoundationErrors.h).
    static let codeSigningRequirementFailure = 4102
    static let interrupted = 4097
    static let invalid = 4099

    static func describe(_ error: (any Error)?, site: String, peerPID: pid_t, hostReason: String? = nil) -> String {
        var parts = ["site=\(site)", "peer pid=\(peerPID)"]
        if let error {
            let nsError = error as NSError
            parts.append("domain=\(nsError.domain) code=\(nsError.code)")
            if let debug = nsError.userInfo["NSDebugDescription"] as? String {
                parts.append("debug=\(debug)")
            }
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
                parts.append("underlying=\(underlying.domain) \(underlying.code) \(underlying.localizedDescription)")
            }
        }
        if let hostReason { parts.append("helper reason=\(hostReason)") }
        return parts.joined(separator: " ")
    }

    /// Whether `error` means a helper answered and this app refused it.
    static func isRejection(_ error: any Error, peerPID: pid_t) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSCocoaErrorDomain else { return false }
        if nsError.code == codeSigningRequirementFailure { return true }
        return peerPID > 0 && (nsError.code == interrupted || nsError.code == invalid)
    }
}

/// Tells the client that BattyHost has started listening (#0962), so a
/// connect waiting out its backoff can retry at once.
nonisolated package protocol HostReadySignaling: Sendable {
    func observe(on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) -> any HostReadyObservation
}

nonisolated package protocol HostReadyObservation: Sendable {
    func cancel()
}

nonisolated package struct NoHostReadySignal: HostReadySignaling {
    private struct Observation: HostReadyObservation {
        func cancel() {}
    }

    package func observe(on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) -> any HostReadyObservation {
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
        openReportingPeer { fd, failure in completion(fd, failure?.reason) }
    }

    func openReportingPeer(completion: @escaping @Sendable (Int32?, HostChannelOpenFailure?) -> Void) {
        openReportingPeer(cancellation: ChannelOpenCancellation(), completion: completion)
    }

    func openReportingPeer(cancellation: ChannelOpenCancellation, completion: @escaping @Sendable (Int32?, HostChannelOpenFailure?) -> Void) {
        nonisolated(unsafe) let connection = NSXPCConnection(machServiceName: machServiceName)
        connection.remoteObjectInterface = XPCInterfaces.hostBootstrap
        OutgoingCodeSigningEnforcement.apply(to: connection, context: "HostClient")
        let once = HostOnce()
        // Every exit is logged, whether or not it is the one that reports.
        connection.invalidationHandler = { @Sendable in
            let pid = connection.processIdentifier
            logger.notice("helper channel invalidated: \(HostChannelFailure.describe(nil, site: "invalidation", peerPID: pid), privacy: .public)")
            if once.claim() { completion(nil, HostChannelOpenFailure(reason: HostChannelOpenFailure.defaultReason, peerPID: pid)) }
        }
        connection.interruptionHandler = { @Sendable in
            logger.notice("helper channel interrupted: \(HostChannelFailure.describe(nil, site: "interruption", peerPID: connection.processIdentifier), privacy: .public)")
        }
        connection.resume()
        cancellation.onCancel { connection.invalidate() }
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            let pid = connection.processIdentifier
            let detail = HostChannelFailure.describe(error, site: "error", peerPID: pid)
            logger.notice("helper channel failed: \(detail, privacy: .public)")
            if once.claim() {
                completion(nil, HostChannelOpenFailure(reason: error.localizedDescription, detail: detail, peerPID: pid, rejected: HostChannelFailure.isRejection(error, peerPID: pid)))
            }
            connection.invalidate()
        } as? BattyHostBootstrap
        guard let proxy else {
            if once.claim() { completion(nil, HostChannelOpenFailure(reason: "The terminal helper has the wrong interface.")) }
            connection.invalidate()
            return
        }
        proxy.openChannel(clientKind: "app") { handle, reason in
            // The handle owns its descriptor; keep a duplicate.
            let fd = handle.map { dup($0.fileDescriptor) }
            let pid = connection.processIdentifier
            if handle == nil {
                logger.notice("helper channel refused: \(HostChannelFailure.describe(nil, site: "reply", peerPID: pid, hostReason: reason), privacy: .public)")
            }
            if once.claim() {
                let usable = fd.flatMap { $0 >= 0 ? $0 : nil }
                completion(usable, usable == nil ? HostChannelOpenFailure(reason: reason ?? HostChannelOpenFailure.defaultReason, peerPID: pid) : nil)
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
nonisolated package struct HostConnectRetryPolicy: Sendable {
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

/// What the client hands its recovery when it can't reach a usable
/// helper (#0965).
nonisolated package struct HostConnectFailure: Sendable, Equatable {
    enum Kind: String, Sendable {
        /// No helper answered.
        case unreachable
        /// A helper answered and failed this app's code-signing requirement.
        case rejected
        /// A helper passed the check and speaks another protocol. The client
        /// never asks to replace it: that helper is team-signed, and the
        /// helper's own replacement monitor handles an update.
        case versionMismatch
        /// A helper took the connection and never answered. It may still
        /// hold every program, so it is never ended for this.
        case unresponsive
    }

    var kind: Kind
    var rejectedPeers: Set<pid_t> = []
    /// Who each rejecting pid was when it was rejected, so a replacement
    /// signals only that process and never one that reused its pid.
    var rejectedIdentities: [pid_t: HostPeerRecord] = [:]
    var lastReason: String
    var reasonCounts: [String: Int] = [:]
}

/// Replaces a helper the client can't use, once per launch, before Tabs
/// fall back to an in-process PTY (#0965). Called on the client's queue.
nonisolated package protocol HostConnectRecovering: Sendable {
    /// For a rejection: true when it is final now, false when the helper
    /// may still fix itself within the retry budget (a #0716 re-exec).
    func replacesAtOnce(_ failure: HostConnectFailure) -> Bool
    /// How much longer than the retry budget to wait for a helper that is
    /// likely to pass the check soon. Asked once, when the budget is used up.
    func patience(for failure: HostConnectFailure) -> TimeInterval
    /// The rejecting process as it is now, recorded at each rejection.
    func identify(_ pid: pid_t) -> HostPeerRecord?
    /// The helper that rejected us when XPC didn't say (4102 reports pid
    /// 0), or nil when it can't be found.
    func locateRejectingHelper() -> pid_t?
    /// Completes with whether another connect is worth trying. Once
    /// `cancellation` is cancelled the recovery takes no further
    /// destructive step.
    func recover(_ failure: HostConnectFailure, cancellation: HostRecoveryCancellation, completion: @escaping @Sendable (Bool) -> Void)
}

nonisolated extension HostConnectRecovering {
    func patience(for failure: HostConnectFailure) -> TimeInterval { 0 }
    package func identify(_ pid: pid_t) -> HostPeerRecord? { nil }
    func locateRejectingHelper() -> pid_t? { nil }
}

/// A process, pinned by its start time so a reused pid doesn't match.
nonisolated package struct HostPeerRecord: Sendable, Equatable {
    var pid: pid_t
    var path: String
    /// Microseconds since the epoch.
    var startTime: UInt64
}

nonisolated package final class HostRecoveryCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}

/// One connect cycle's failed attempts, for the log and the recovery.
nonisolated struct HostConnectAttemptLog: Sendable, Equatable {
    private(set) var attempts = 0
    private(set) var reasonCounts: [String: Int] = [:]
    private(set) var rejectedPeers: Set<pid_t> = []
    private(set) var rejectedIdentities: [pid_t: HostPeerRecord] = [:]
    private(set) var sawRejection = false
    private(set) var sawSilence = false
    private(set) var lastReason: String?

    /// Returns the rejecting peer when it is new to this cycle.
    @discardableResult
    mutating func record(_ failure: HostChannelOpenFailure) -> pid_t? {
        attempts += 1
        reasonCounts[failure.reason, default: 0] += 1
        lastReason = failure.reason
        if failure.silent { sawSilence = true }
        guard failure.rejected else { return nil }
        sawRejection = true
        guard failure.peerPID > 0 else { return nil }
        return rejectedPeers.insert(failure.peerPID).inserted ? failure.peerPID : nil
    }

    /// The latest identity of a rejecting pid wins.
    mutating func note(_ identity: HostPeerRecord) {
        guard rejectedPeers.contains(identity.pid) else { return }
        rejectedIdentities[identity.pid] = identity
    }

    func failure(kind: HostConnectFailure.Kind? = nil) -> HostConnectFailure {
        HostConnectFailure(
            kind: kind ?? (sawRejection ? .rejected : sawSilence ? .unresponsive : .unreachable),
            rejectedPeers: rejectedPeers,
            rejectedIdentities: rejectedIdentities,
            lastReason: lastReason ?? HostChannelOpenFailure.defaultReason,
            reasonCounts: reasonCounts
        )
    }

    func summary(elapsed: TimeInterval) -> String {
        let reasons = reasonCounts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { "\($0.key) x\($0.value)" }
            .joined(separator: ", ")
        return "giving up after \(attempts) attempts in \(String(format: "%.1f", elapsed))s; reasons: \(reasons.isEmpty ? "none" : reasons)"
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

nonisolated package final class HostOnce: @unchecked Sendable {
    package init() {}

    private let lock = NSLock()
    private var claimed = false

    package func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }

    package var isClaimed: Bool { lock.withLock { claimed } }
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
nonisolated package final class HostClient: @unchecked Sendable {
    package enum Status: Sendable, Equatable {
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

    package typealias Handler = @Sendable (HostMessage) -> Void

    /// What a lost connection means for one Terminal Session (#1175).
    package enum LinkEvent: Sendable, Equatable {
        /// The connection is gone; the client connects and attaches again.
        /// What comes next replaces the screen.
        case reattaching
        /// Input is, or may be, missing: it is attached again without all of
        /// it, or a Return was kept back because of that.
        case inputLost
    }

    private struct Registration {
        var handler: Handler
        var onLink: @Sendable (LinkEvent) -> Void
    }

    /// A Terminal Session this client opened in the helper, so a lost
    /// connection can be put back for it.
    private struct Attachment {
        /// Attached again in the order they were opened.
        var order: Int
        /// Kept until the helper answers it.
        var create: HostCreate?
        /// A lost connection's attachment, not answered yet on a new one.
        var isReattaching = false
        /// Names its input in the helper, on every connection.
        let inputStream = UUID()
        var unconfirmed = UnconfirmedInput()
        /// The helper that got the last input.
        var sentTo: pid_t?
        var lineGuard = LostLineGuard()
    }

    private struct OutgoingFrame {
        var message: HostMessage
        var data: Data
    }

    package static let shared: HostClient = {
        let variant = currentVariant
        return HostClient(
            opener: XPCHostChannelOpener(machServiceName: ServiceNames.hostMachService(for: variant)),
            retry: .standard,
            nudge: { postCheckNudge() },
            ready: DarwinHostReadySignal(name: ServiceNames.hostReadyNotification(for: variant)),
            recovery: HostHelperReplacement.live()
        )
    }()

    private static var currentVariant: ServiceNames.Variant {
        ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod
    }

    /// Asks this variant's helper to check whether its executable was
    /// replaced. Never starts a helper: the notification isn't a launch event.
    package static func postCheckNudge() {
        notify_post(ServiceNames.hostCheckNotification(for: currentVariant))
    }

    /// Debug: "Pretend protocol v2" in Settings › Advanced.
    package static let protocolOverrideKey = "co.sstools.Batty.hostProtocolVersionOverride"

    package let queue = DispatchQueue(label: "co.sstools.Batty.HostClient")
    private let opener: any HostChannelOpening
    private let clock: any SchedulingClock
    /// For the time limit of one attempt. Separate, so that a test can move
    /// it without releasing a retry or a heartbeat.
    private let attemptClock: any SchedulingClock
    private let heartbeatInterval: TimeInterval
    private let helloTimeout: TimeInterval
    private let protocolVersion: Int
    private var status: Status = .disabled
    private let statusLock = NSLock()
    private var publishedStatus: Status = .disabled
    private var publishedKeepsAllInput = false
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var outgoing: [OutgoingFrame] = []
    /// How much of the first outgoing frame is written.
    private var outgoingOffset = 0
    private var decoder = HostFrameDecoder()
    private var handlers: [UUID: Registration] = [:]
    private var attachments: [UUID: Attachment] = [:]
    private var nextAttachment = 0
    /// What a lost connection still owed the helper (a close, a forget). It
    /// goes before anything is attached again.
    private var owed: [HostMessage] = []
    /// Uptime of the loss, until every Terminal Session is attached again.
    /// One limit for all of it, also when a new connection is lost too.
    private var reconnectingSince: Duration?
    private var reconnectLimitTask: Task<Void, Never>?
    /// Batty asked the helper to end, so losing it isn't an accident.
    private var askedToShutDown = false
    /// The helper this client lost may still run the user's programs, so no
    /// recovery may end it until a helper answers again.
    private var mayNotReplace = false
    private var waitingForConnection: [(message: HostMessage, onFailure: (@Sendable () -> Void)?)] = []
    private var listWaiters: [@Sendable ([HostSessionInfo]?) -> Void] = []
    private var heartbeat: HeartbeatMonitor?
    private var heartbeatTask: Task<Void, Never>?
    /// For each heartbeat of this connection without an answer, the oldest
    /// first: each input stream's position when it was sent. The socket keeps
    /// its order, so an answer confirms the input before it.
    private var heartbeatMarks: [[UUID: UInt64]] = []
    private var generation = 0
    private var statusObservers: [@Sendable (Status) -> Void] = []
    private let retry: HostConnectRetryPolicy
    private let nudge: @Sendable () -> Void
    /// Uptime, so a Mac that sleeps while connecting doesn't use up the bound.
    private var firstAttemptAt: Duration?
    private var attempts = 0
    private var retryTask: Task<Void, Never>?
    private let ready: any HostReadySignaling
    private var readyObservation: (any HostReadyObservation)?
    private var attemptInFlight = false
    private var attemptLimit: Task<Void, Never>?
    private var openCancellation: ChannelOpenCancellation?
    /// A cycle ended without an answer from the helper, and none has
    /// connected since: a new Tab shouldn't wait out the whole budget again.
    private var singleAttempt = false
    /// Tabs that wait for their first output, told once when this cycle takes
    /// longer than usual.
    private var delayedHandlers: [UUID: @Sendable () -> Void] = [:]
    private var isDelayed = false
    private var readySeen = false
    private let recovery: (any HostConnectRecovering)?
    /// Once per process: later `start()` calls retry but never replace again.
    private var recoveryUsed = false
    private var recovering = false
    /// Once per process: added to the bound of the cycle that asked.
    private var patienceAsked = false
    private var patience: TimeInterval = 0
    private var recoveryCancellation: HostRecoveryCancellation?
    private var attemptLog = HostConnectAttemptLog()
    /// How the last cycle without a connection ended. On `queue`.
    private(set) var lastCycleFailure: HostConnectFailure?
    /// Looked up once per cycle; `.some(nil)` means looked up, not found.
    private var locatedRejectingPeer: pid_t??

    /// `helloTimeout` is one attempt's limit, from asking for the socket to
    /// the helper's `helloAck`.
    package init(opener: any HostChannelOpening, clock: any SchedulingClock = SystemClock(), attemptClock: any SchedulingClock = SystemClock(), heartbeatInterval: TimeInterval = 5, helloTimeout: TimeInterval = 5, protocolVersion: Int? = nil, retry: HostConnectRetryPolicy = .none, nudge: @escaping @Sendable () -> Void = {}, ready: any HostReadySignaling = NoHostReadySignal(), recovery: (any HostConnectRecovering)? = nil) {
        self.opener = opener
        self.recovery = recovery
        self.retry = retry
        self.nudge = nudge
        self.ready = ready
        self.clock = clock
        self.attemptClock = attemptClock
        self.heartbeatInterval = heartbeatInterval
        self.helloTimeout = helloTimeout
        let override = UserDefaults.standard.integer(forKey: Self.protocolOverrideKey)
        self.protocolVersion = protocolVersion ?? (override > 0 ? override : HostProtocolVersion.current)
    }

    /// Safe from any thread, including the main thread while `queue` is
    /// blocked on a parse.
    package var currentStatus: Status {
        statusLock.withLock { publishedStatus }
    }

    /// Whether the connected helper keeps all input. False while no helper
    /// has said so: an older one doesn't know the field.
    var helperKeepsAllInput: Bool {
        statusLock.withLock { publishedKeepsAllInput }
    }

    package var helperPID: pid_t? {
        guard case .connected(let pid, _, _) = currentStatus else { return nil }
        return pid
    }

    /// Called on the client's queue with every status change.
    package func observeStatus(_ observer: @escaping @Sendable (Status) -> Void) {
        queue.async { [self] in
            statusObservers.append(observer)
            observer(status)
        }
    }

    /// Connects unless already connecting or connected. A failed connection
    /// is retried only by calling this again.
    package func start() {
        queue.async { [self] in
            switch status {
            case .connecting, .connected: return
            default: break
            }
            setStatus(.connecting)
            beginCycle()
            logger.info("connecting to the terminal helper")
            attempt()
        }
    }

    private func beginCycle() {
        firstAttemptAt = clock.uptime
        attempts = 0
        readySeen = false
        attemptLog = HostConnectAttemptLog()
        isDelayed = false
        patience = 0
        locatedRejectingPeer = nil
        if readyObservation == nil, !retry.delays.isEmpty {
            readyObservation = ready.observe(on: queue) { [weak self] in self?.helperReady() }
        }
    }

    /// The helper posted that it is listening. While waiting out a retry
    /// delay, try now; during an attempt, retry as soon as it fails; during
    /// a replacement, cancel it and connect normally, since a helper that
    /// re-exec'd may now pass the check.
    private func helperReady() {
        guard case .connecting = status else { return }
        if recovering {
            cancelRecovery()
            return
        }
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
        startAttemptLimit(generation: current)
        let cancellation = ChannelOpenCancellation()
        openCancellation = cancellation
        opener.openReportingPeer(cancellation: cancellation) { [weak self] fd, failure in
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
                        self.attemptFailed(failure ?? HostChannelOpenFailure(reason: HostChannelOpenFailure.defaultReason))
                        return
                    }
                    self.adopt(fd: fd)
                }
            }
    }

    /// The helper can take the open and never answer it, or hand over its
    /// socket and never answer the hello.
    private func startAttemptLimit(generation current: Int) {
        let clock = attemptClock
        let limit = Duration.seconds(helloTimeout)
        attemptLimit = Task { [weak self] in
            await clock.sleep(uptime: limit)
            guard let self, !Task.isCancelled else { return }
            self.queue.async { self.attemptTimedOut(generation: current) }
        }
    }

    private func attemptTimedOut(generation current: Int) {
        guard current == generation, attemptInFlight, case .connecting = status else { return }
        // A socket that still arrives belongs to no attempt and is closed,
        // also after the last one.
        generation += 1
        attemptFailed(HostChannelOpenFailure(reason: "The terminal helper didn't answer.", silent: true))
    }

    private func endAttempt() {
        attemptLimit?.cancel()
        attemptLimit = nil
        openCancellation?.cancel()
        openCancellation = nil
    }

    /// Runs `handler` on `queue`, at most once, when the connection cycle
    /// this Tab waits for has had an attempt without an answer and goes on.
    /// Never once connected or given up.
    package func whenDelayed(_ tabID: UUID, _ handler: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            switch status {
            case .connecting where isDelayed: handler()
            case .connecting, .disabled: delayedHandlers[tabID] = handler
            default: break
            }
        }
    }

    private func reportDelay() {
        isDelayed = true
        let handlers = delayedHandlers.values
        delayedHandlers.removeAll()
        handlers.forEach { $0() }
    }

    /// Runs synchronously on `queue`, bounded by the lookup's timeout. That
    /// is acceptable only while `.connecting`: no Tab is attached to a helper
    /// and no frame is parsed on the queue.
    private func locatedPeer() -> pid_t? {
        if let located = locatedRejectingPeer { return located }
        let located = recovery?.locateRejectingHelper()
        locatedRejectingPeer = .some(located)
        return located
    }

    /// While connecting: try again after a delay, until the bound from the
    /// first attempt, nudging the helper to check whether it was replaced.
    /// Queued frames and list requests stay queued meanwhile.
    private func attemptFailed(_ reason: String) {
        attemptFailed(HostChannelOpenFailure(reason: reason))
    }

    private func attemptFailed(_ failure: HostChannelOpenFailure) {
        guard case .connecting = status, !recovering else { return }
        var failure = failure
        if failure.rejected, !mayNotReplace, failure.peerPID == 0, let located = locatedPeer() {
            failure.peerPID = located
        }
        let reason = failure.reason
        attemptInFlight = false
        closeSocket()
        if let peer = attemptLog.record(failure) {
            logger.error("rejected helper \(HostPeerIdentity.describe(pid: peer), privacy: .public); this app is \(HostPeerIdentity.describe(pid: getpid()), privacy: .public)")
        }
        if failure.rejected, failure.peerPID > 0, let identity = recovery?.identify(failure.peerPID) {
            attemptLog.note(identity)
        }
        if failure.rejected, let recovery, !recoveryUsed, !mayNotReplace, recovery.replacesAtOnce(attemptLog.failure()) {
            beginRecovery(attemptLog.failure())
            return
        }
        nudge()
        let uptime = clock.uptime
        let elapsed: TimeInterval = (uptime - (firstAttemptAt ?? uptime)) / .seconds(1)
        let retryNow = readySeen
        readySeen = false
        let delay = retryNow ? 0 : retry.delay(afterAttempt: attempts)
        attempts += 1
        if !retry.delays.isEmpty, elapsed + delay > retry.bound { askForPatience() }
        guard !retry.delays.isEmpty, elapsed + delay <= retry.bound + patience, retryNow || !singleAttempt else {
            logger.notice("terminal helper: \(self.attemptLog.summary(elapsed: elapsed), privacy: .public)")
            if beginRecovery(cycleFailure()) { return }
            fail(.unavailable(reason))
            return
        }
        if failure.silent, !isDelayed { reportDelay() }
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

    /// After a lost connection the last error says little: whatever it was,
    /// the lost helper may still hold the programs in use.
    private func cycleFailure() -> HostConnectFailure {
        let failure = attemptLog.failure(kind: mayNotReplace ? .unresponsive : nil)
        lastCycleFailure = failure
        logger.notice("terminal helper: the cycle ended \(failure.kind.rawValue, privacy: .public)")
        return failure
    }

    private func askForPatience() {
        guard let recovery, !recoveryUsed, !patienceAsked, !mayNotReplace, attemptLog.sawRejection else { return }
        patienceAsked = true
        patience = recovery.patience(for: attemptLog.failure())
        guard patience > 0 else { return }
        logger.notice("terminal helper: waiting \(self.patience, privacy: .public)s more for it to switch to this version")
        if !isDelayed { reportDelay() }
    }

    /// Hands the failure to the recovery once per process. The status stays
    /// `.connecting`, so queued frames and list requests keep waiting for
    /// the helper that replaces this one.
    @discardableResult
    private func beginRecovery(_ failure: HostConnectFailure) -> Bool {
        guard let recovery, !recoveryUsed, !mayNotReplace else { return false }
        recoveryUsed = true
        recovering = true
        attemptInFlight = false
        closeSocket()
        retryTask?.cancel()
        retryTask = nil
        generation += 1
        let current = generation
        let peers = failure.rejectedPeers.sorted().map(String.init).joined(separator: ",")
        let reasons = failure.reasonCounts.sorted { $0.key < $1.key }.map { "\($0.key) x\($0.value)" }.joined(separator: ", ")
        logger.notice("replacing the terminal helper (\(failure.kind.rawValue, privacy: .public); peers \(peers.isEmpty ? "none" : peers, privacy: .public); \(reasons, privacy: .public))")
        let fallback: Status = .unavailable(failure.lastReason)
        let cancellation = HostRecoveryCancellation()
        recoveryCancellation = cancellation
        recovery.recover(failure, cancellation: cancellation) { [weak self] replaced in
            guard let self else { return }
            queue.async { self.recovered(replaced, generation: current, fallback: fallback) }
        }
        return true
    }

    private func recovered(_ replaced: Bool, generation current: Int, fallback: Status) {
        guard current == generation else { return }
        recovering = false
        recoveryCancellation = nil
        guard case .connecting = status else { return }
        guard replaced else {
            fail(fallback)
            return
        }
        logger.notice("terminal helper replaced; connecting again")
        beginCycle()
        attempt()
    }

    private func cancelRecovery() {
        recoveryCancellation?.cancel()
        recoveryCancellation = nil
        recovering = false
        generation += 1
        logger.notice("terminal helper ready during its replacement; replacement cancelled, connecting again")
        beginCycle()
        attempt()
    }

    // MARK: - Reconnecting

    /// The connected helper went away. With Terminal Sessions in it (or a
    /// list request, whose nil answer would make the restore pass start new
    /// shells), connect again and attach them: their programs may well run
    /// on. Every other loss fails as before.
    private func lost(_ reason: String) {
        guard case .connected = status, !askedToShutDown, !retry.delays.isEmpty, !(attachments.isEmpty && listWaiters.isEmpty) else {
            if case .connected = status, !askedToShutDown { mayNotReplace = true }
            if case .connecting = status, reconnectingSince != nil {
                attemptFailed(reason)
            } else {
                fail(.unavailable(reason))
            }
            return
        }
        logger.notice("terminal helper connection lost (\(reason, privacy: .public)); connecting again for \(self.attachments.count, privacy: .public) terminals")
        mayNotReplace = true
        keepUnsent()
        closeSocket()
        let since = reconnectingSince
        let attemptsSoFar = attempts
        setStatus(.connecting)
        beginCycle()
        for id in attachments.keys {
            attachments[id]?.isReattaching = true
            handlers[id]?.onLink(.reattaching)
        }
        if let since {
            // Lost again before everything was back: the same limit, and no
            // immediate attempt, so a helper that keeps failing isn't hammered.
            firstAttemptAt = since
            attempts = attemptsSoFar
            attemptFailed(reason)
        } else {
            reconnectingSince = firstAttemptAt
            limitReconnect()
            attempt()
        }
    }

    /// Sorts what the socket didn't take. Input goes back to its Terminal
    /// Session, which waits for the helper's answer before it sends any.
    private func keepUnsent() {
        var held: [HostMessage] = []
        var untaken: [UUID: Int] = [:]
        var stillOwed: [HostMessage] = []
        for (index, frame) in outgoing.enumerated() {
            switch frame.message {
            // Input before it belonged to an earlier Terminal Session.
            case .create(let create): untaken[create.sessionID] = nil
            case .attach(let id, _): untaken[id] = nil
            case .input(let id, let bytes):
                if index > 0 || outgoingOffset == 0 { untaken[id, default: 0] += bytes.count }
            case .resize: held.append(frame.message)
            case .close, .detach, .forget, .kill, .setMetadata, .restoreComplete: stillOwed.append(frame.message)
            default: break
            }
        }
        for (id, count) in untaken { attachments[id]?.unconfirmed.takeBack(count) }
        owed = stillOwed + owed
        let waitingLists = waitingForConnection.count { $0.message == .listSessions }
        let lists = Array(repeating: HostMessage.listSessions, count: max(0, listWaiters.count - waitingLists))
        // Input still waiting behind a frame that has just opened its
        // Terminal Session, up to where another one begins.
        var passed: Set<UUID> = []
        let waiting = waitingForConnection.filter {
            switch $0.message {
            case .input(let id, let bytes) where attachments[id] != nil && !passed.contains(id):
                attachments[id]?.unconfirmed.append(bytes, isSent: false)
                return false
            case .create(let create): passed.insert(create.sessionID)
            case .attach(let id, _), .close(let id), .detach(let id), .forget(let id): passed.insert(id)
            default: break
            }
            return true
        }
        waitingForConnection = (lists + held).map { ($0, nil) } + waiting
    }

    /// The limit for a whole reconnect, inside which each attempt has its own.
    private func limitReconnect() {
        guard let since = reconnectingSince else { return }
        let bound = Duration.seconds(retry.bound)
        let left = bound - (clock.uptime - since)
        let clock = clock
        reconnectLimitTask = Task { [weak self] in
            await clock.sleep(uptime: left)
            guard let self, !Task.isCancelled else { return }
            self.queue.async {
                guard self.reconnectingSince == since, case .connecting = self.status else { return }
                self.generation += 1
                _ = self.cycleFailure()
                self.fail(.unavailable("The terminal helper didn't answer."))
            }
        }
    }

    private func endReconnect() {
        reconnectingSince = nil
        reconnectLimitTask?.cancel()
        reconnectLimitTask = nil
    }

    /// Also waits for the lists: a helper that fails on each one would
    /// otherwise get a fresh limit, and an immediate attempt, every time.
    private func endReconnectIfAttached() {
        guard isConnected, reconnectingSince != nil, listWaiters.isEmpty, !attachments.values.contains(where: \.isReattaching) else { return }
        endReconnect()
    }

    /// After `helloAck`: what the last connection still owed, the Terminal
    /// Sessions it had, then what waited. Each step stops when this
    /// connection is lost too, and the rest stays for the next one.
    private func sendAfterConnecting() {
        while isConnected, !owed.isEmpty { write(owed.removeFirst()) }
        for (id, attachment) in attachments.sorted(by: { $0.value.order < $1.value.order }) where isConnected {
            // BattyHost attaches when it already has the id.
            write(attachment.create.map { .create($0) } ?? .attach(sessionID: id))
        }
        while isConnected, !waitingForConnection.isEmpty { write(waitingForConnection.removeFirst().message) }
        endReconnectIfAttached()
    }

    private var connectedPID: pid_t? {
        if case .connected(let pid, _, _) = status { pid } else { nil }
    }

    private var isConnected: Bool {
        if case .connected = status { true } else { false }
    }

    /// The helper has answered for this Terminal Session. After a reconnect
    /// that says how much input it has, and the rest follows.
    private func opened(_ id: UUID, inputReceived: UInt64?, isStarting: Bool = false) {
        if attachments[id]?.isReattaching == true { resumeInput(id, received: inputReceived, isStarting: isStarting) }
        endReconnectIfAttached()
    }

    private func resumeInput(_ id: UUID, received: UInt64?, isStarting: Bool) {
        guard var attachment = attachments[id] else { return }
        attachment.isReattaching = false
        // Another process: what the lost one got ended with it.
        let isSameHelper = attachment.sentTo == nil || attachment.sentTo == connectedPID
        let resumption = attachment.unconfirmed.resume(received: received, isStarting: isStarting, isSameHelper: isSameHelper)
        if case .lost(midLine: true) = resumption { attachment.lineGuard.arm(at: clock.uptime) }
        attachments[id] = attachment
        switch resumption {
        case .send(let frames):
            if !frames.isEmpty {
                logger.notice("sending input again session=\(id, privacy: .public) bytes=\(frames.reduce(0) { $0 + $1.count }, privacy: .public)")
            }
            for bytes in frames { deliverInput(bytes, to: id) }
        case .lost(let midLine):
            logger.notice("input may be missing session=\(id, privacy: .public) received=\(received.map(String.init) ?? "unknown", privacy: .public) midLine=\(midLine, privacy: .public)")
            handlers[id]?.onLink(.inputLost)
        }
    }

    private func forgetAttachment(_ id: UUID) {
        attachments.removeValue(forKey: id)
        endReconnectIfAttached()
    }

    package func register(_ sessionID: UUID, handler: @escaping Handler, onLink: @escaping @Sendable (LinkEvent) -> Void = { _ in }) {
        queue.async { self.handlers[sessionID] = Registration(handler: handler, onLink: onLink) }
    }

    package func unregister(_ sessionID: UUID) {
        queue.async { [self] in
            handlers.removeValue(forKey: sessionID)
            if attachments[sessionID] != nil { forgetAttachment(sessionID) }
        }
    }

    /// `data` in order and without anything between its frames, so a
    /// connection lost in the middle of it can't take only its beginning.
    func sendInput(_ data: Data, to sessionID: UUID) {
        queue.async { [self] in
            guard !data.isEmpty else { return }
            if attachments[sessionID]?.lineGuard.holdsBack(data, at: clock.uptime) == true {
                logger.notice("Return kept back session=\(sessionID, privacy: .public)")
                handlers[sessionID]?.onLink(.inputLost)
                return
            }
            var offset = 0
            while offset < data.count {
                let end = min(offset + HostFrame.maxDataChunk, data.count)
                deliverInput(data.subdata(in: offset..<end), to: sessionID)
                offset = end
            }
        }
    }

    /// Waits for the helper's answer while the Terminal Session is being
    /// attached again: only then is it known what goes before it.
    private func deliverInput(_ bytes: Data, to id: UUID) {
        if attachments[id]?.isReattaching == true {
            attachments[id]?.unconfirmed.append(bytes, isSent: false)
        } else {
            deliver(.input(sessionID: id, bytes))
        }
    }

    /// Sends now when connected, after `helloAck` while connecting. Returns
    /// false, on the queue, when it can't be sent at all.
    package func send(_ message: HostMessage, onFailure: (@Sendable () -> Void)? = nil) {
        queue.async { self.deliver(message, onFailure: onFailure) }
    }

    private func deliver(_ message: HostMessage, onFailure: (@Sendable () -> Void)? = nil) {
        // Attached again anyway, also while the new connection's answer is on
        // its way: a second one would send the screen twice.
        if case .attach(let id, _) = message, attachments[id]?.isReattaching == true { return }
        switch status {
        case .connected:
            write(message)
        case .connecting:
            waitingForConnection.append((message, onFailure))
        default:
            onFailure?()
        }
    }

    /// Waits for the connection while connecting; nil when it can't be
    /// asked or the connection is lost first.
    package func listSessions(_ completion: @escaping @Sendable ([HostSessionInfo]?) -> Void) {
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
    package func flushPending(timeout: TimeInterval = 1) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let result = HostFlushResult()
        queue.async { [self] in
            if fd >= 0 { flush() }
            result.set(outgoing.isEmpty && owed.isEmpty && waitingForConnection.isEmpty && !attachments.values.contains { $0.isReattaching && $0.unconfirmed.hasUnsent })
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else { return false }
        return result.value
    }

    /// Debug: every Terminal Session in the helper closes and it exits.
    package func shutdownHelper() {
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
                lost("The terminal helper closed the connection.")
            }
            return
        }
        let frames: [HostFrame]
        do {
            frames = try decoder.append(Data(buffer[0..<count]))
        } catch {
            lost("The terminal helper sent a bad frame: \(error)")
            return
        }
        heartbeat?.received()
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
            endAttempt()
            singleAttempt = false
            statusLock.withLock { publishedKeepsAllInput = ack.keepsAllInput ?? false }
            logger.info("connected to helper pid=\(ack.helperPID, privacy: .public) version=\(ack.helperVersion, privacy: .public)")
            setStatus(.connected(helperPID: ack.helperPID, helperVersion: ack.helperVersion, protocolVersion: ack.protocolVersion))
            askedToShutDown = false
            mayNotReplace = false
            startHeartbeat()
            sendAfterConnecting()
        case .error(let error) where error.code == .protocolMismatch:
            logger.error("helper protocol mismatch: \(error.message, privacy: .public)")
            // This helper passed the code-signing check: never replace it from
            // the app (#0965); its replacement monitor handles an update.
            fail(.versionMismatch(helper: nil, app: protocolVersion), closeNow: false)
        case .error(let error):
            if let id = error.sessionID {
                handleError(error, for: id)
            } else {
                logger.error("helper error \(error.code.rawValue, privacy: .public): \(error.message, privacy: .public)")
            }
        case .sessions(let list):
            guard !listWaiters.isEmpty else { return }
            listWaiters.removeFirst()(list)
            endReconnectIfAttached()
        case .heartbeat:
            confirmInput()
        case .created(let id, _, let received):
            let isStarting = attachments[id]?.create != nil
            attachments[id]?.create = nil
            handlers[id]?.handler(message)
            opened(id, inputReceived: received, isStarting: isStarting)
        case .attach(let id, _), .detach(let id), .close(let id), .forget(let id),
             .output(let id, _), .snapshot(let id, _), .input(let id, _), .setMetadata(let id, _), .kill(let id, _):
            handlers[id]?.handler(message)
        case .attached(let info):
            handlers[info.id]?.handler(message)
            opened(info.id, inputReceived: info.inputReceived)
        case .exited(let exited):
            forgetAttachment(exited.sessionID)
            handlers[exited.sessionID]?.handler(message)
        case .resize(let resize):
            handlers[resize.sessionID]?.handler(message)
        case .create(let create):
            handlers[create.sessionID]?.handler(message)
        case .hello, .listSessions, .shutdown, .restoreComplete:
            break
        }
    }

    private func handleError(_ error: HostErrorReply, for id: UUID) {
        guard error.code == .unknownSession || error.code == .spawnFailed else {
            handlers[id]?.handler(.error(error))
            return
        }
        guard attachments[id] != nil else {
            // Its Tab was told already: this answers a later frame, such as
            // the size sent behind an attach that failed.
            logger.notice("helper error for a terminal that isn't attached: \(error.message, privacy: .public)")
            return
        }
        forgetAttachment(id)
        var error = error
        // The helper was started anew: its programs are gone, also that of a
        // restored Tab first shown after that.
        if error.code == .unknownSession {
            logger.notice("attach refused: \(error.message, privacy: .public)")
            error.message = Self.lostMessage
        }
        handlers[id]?.handler(.error(error))
    }

    private static let lostMessage = "Lost the terminal helper."

    private func write(_ message: HostMessage) {
        guard fd >= 0 else { return }
        let message = noted(message)
        outgoing.append(OutgoingFrame(message: message, data: message.encoded()))
        flush()
    }

    /// Follows what goes to the helper, and names the input stream in what
    /// opens a Terminal Session.
    private func noted(_ message: HostMessage) -> HostMessage {
        switch message {
        case .create(var create):
            openAttachment(create.sessionID)
            create.inputStream = inputStream(of: create.sessionID)
            attachments[create.sessionID]?.create = create
            return .create(create)
        case .attach(let id, _):
            openAttachment(id)
            return .attach(sessionID: id, inputStream: inputStream(of: id))
        case .input(let id, let bytes):
            attachments[id]?.unconfirmed.append(bytes, isSent: true)
            attachments[id]?.sentTo = connectedPID
        case .heartbeat:
            markInput()
        case .close(let id), .detach(let id), .forget(let id):
            if attachments[id] != nil { forgetAttachment(id) }
        case .shutdown:
            askedToShutDown = true
        default:
            break
        }
        return message
    }

    private func inputStream(of id: UUID) -> HostInputStream? {
        attachments[id].map { HostInputStream(id: $0.inputStream, isNew: $0.unconfirmed.sent == 0) }
    }

    /// Not before a `create` is answered: the helper may hold the input for a
    /// shell that waits for an older one to close (#1123), and drops it with
    /// the connection.
    private func markInput() {
        var mark: [UUID: UInt64] = [:]
        for attachment in attachments.values where !attachment.isReattaching && attachment.create == nil {
            mark[attachment.inputStream] = attachment.unconfirmed.end
        }
        heartbeatMarks.append(mark)
    }

    private func confirmInput() {
        guard !heartbeatMarks.isEmpty else { return }
        let mark = heartbeatMarks.removeFirst()
        for (id, attachment) in attachments {
            if let position = mark[attachment.inputStream] { attachments[id]?.unconfirmed.confirm(upTo: position) }
        }
    }

    private func openAttachment(_ id: UUID) {
        guard attachments[id] == nil else { return }
        attachments[id] = Attachment(order: nextAttachment)
        nextAttachment += 1
    }

    private func flush() {
        while fd >= 0, !outgoing.isEmpty {
            let written = outgoing[0].data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + outgoingOffset, $0.count - outgoingOffset) }
            if written > 0 {
                outgoingOffset += written
                if outgoingOffset == outgoing[0].data.count {
                    outgoing.removeFirst()
                    outgoingOffset = 0
                }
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
            lost("Writing to the terminal helper failed (errno \(errno)).")
            return
        }
        writeSource?.cancel()
        writeSource = nil
    }

    private func closeSocket() {
        endAttempt()
        writeSource?.cancel()
        writeSource = nil
        readSource?.cancel()
        readSource = nil
        fd = -1
        outgoing.removeAll()
        outgoingOffset = 0
        heartbeatTask?.cancel()
        heartbeatTask = nil
        heartbeat = nil
        heartbeatMarks.removeAll()
    }

    private func fail(_ newStatus: Status, closeNow: Bool = true) {
        logger.notice("terminal helper connection: \(String(describing: newStatus), privacy: .public)")
        endAttempt()
        if closeNow { closeSocket() }
        if case .connecting = status, attemptLog.sawSilence { singleAttempt = true }
        retryTask?.cancel()
        retryTask = nil
        endReconnect()
        attachments.removeAll()
        owed.removeAll()
        setStatus(newStatus)
        let unsent = waitingForConnection
        waitingForConnection.removeAll()
        unsent.forEach { $0.onFailure?() }
        let waiters = listWaiters
        listWaiters.removeAll()
        waiters.forEach { $0(nil) }
        let lost = HostMessage.error(HostErrorReply(code: .unknownSession, message: Self.lostMessage))
        for registration in handlers.values { registration.handler(lost) }
    }

    private func setStatus(_ newStatus: Status) {
        status = newStatus
        if case .connecting = newStatus {} else {
            readyObservation?.cancel()
            readyObservation = nil
            attemptInFlight = false
            readySeen = false
            delayedHandlers.removeAll()
        }
        statusLock.withLock {
            publishedStatus = newStatus
            if case .connected = newStatus {} else { publishedKeepsAllInput = false }
        }
        if self === Self.shared {
            if case .connected(let pid, _, _) = newStatus {
                HostProcessIdentity.helperPID = pid
            } else {
                HostProcessIdentity.helperPID = nil
            }
            HostProcessIdentity.protectedHelperPID = Self.protectedHelperPID(newStatus, before: HostProcessIdentity.protectedHelperPID)
        }
        statusObservers.forEach { $0(newStatus) }
    }

    /// Stays while the connection is made again: that helper still runs the
    /// user's programs.
    package static func protectedHelperPID(_ status: Status, before: pid_t?) -> pid_t? {
        switch status {
        case .connected(let pid, _, _): pid
        case .connecting: before
        default: nil
        }
    }

    // MARK: - Heartbeat

    private func startHeartbeat() {
        heartbeat = HeartbeatMonitor(interval: .seconds(heartbeatInterval), missLimit: 3)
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
        let now = clock.uptime
        if monitor.isDead(at: now) {
            // This check can run before the read of an answer that already
            // arrived, when this process itself stood still. The read source
            // takes what waits, and a closed socket, next.
            guard !socketHasInput() else { return }
            let silence: TimeInterval = monitor.silence(at: now) / .seconds(1)
            logger.error("terminal helper: no answer for \(silence, format: .fixed(precision: 1), privacy: .public)s")
            lost("The terminal helper stopped answering.")
            return
        }
        if monitor.due(at: now) {
            monitor.sent(at: now)
            heartbeat = monitor
            write(.heartbeat)
        }
    }

    private func socketHasInput() -> Bool {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&descriptor, 1, 0) > 0
    }
}

/// Settings' main-actor view of the client.
@MainActor
@Observable
package final class HostClientStatusModel {
    package static let shared = HostClientStatusModel(client: .shared)

    package private(set) var status: HostClient.Status = .disabled
    package private(set) var sessions: [HostSessionInfo] = []
    @ObservationIgnored package let client: HostClient
    @ObservationIgnored private var observing = false

    package init(client: HostClient) {
        self.client = client
    }

    /// Starts mirroring status; idempotent. Called from a Settings action
    /// or at launch, never from `body`.
    package func observe() {
        guard !observing else { return }
        observing = true
        client.observeStatus { [weak self] status in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.status = status } }
        }
    }

    package func refresh() {
        observe()
        client.listSessions { [weak self] list in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.sessions = list ?? [] } }
        }
    }
}
