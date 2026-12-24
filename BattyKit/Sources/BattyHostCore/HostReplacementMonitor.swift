// HostReplacementMonitor.swift

import Darwin
import Foundation
import HostProtocol
import os

nonisolated private let logger = Logger(subsystem: HostLogging.subsystem, category: "HostReplacementMonitor")

public nonisolated enum ReplacementInspection: Equatable, Sendable {
    case unchanged
    case missing
    case replaced(cdhash: Data?)
}

/// Looks at the file the helper was started from.
public nonisolated protocol ReplacementInspecting: Sendable {
    func inspect(_ identity: HostExecutableIdentity) -> ReplacementInspection
    /// Where this process's own file is now, or nil when it was deleted.
    func currentPath(_ identity: HostExecutableIdentity) -> String?
}

/// Validates a candidate against a requirement; `errSecSuccess` (0) or the
/// failing OSStatus.
public nonisolated protocol CandidateRequirementChecking: Sendable {
    func check(path: String, requirement: String) -> OSStatus
}

public nonisolated enum HandoffProbeResult: Equatable, Sendable {
    case reply(HostHandoffProbeReply)
    /// It ran but gave no usable answer: timed out or printed something
    /// else. Every public BattyHost answers, so it is most likely slow: a
    /// busy Mac, or macOS checking a new app for the first time.
    case noAnswer(String)
    /// It couldn't be started (the install may still be in progress).
    case spawnFailed(Int32)
}

/// Runs `<candidate> --handoff-versions`.
public nonisolated protocol HandoffProbing: Sendable {
    func probe(path: String, timeout: TimeInterval, completion: @escaping @Sendable (HandoffProbeResult) -> Void)
}

/// The raw file-system watch behind the monitor. Kept small so another
/// watcher can stand in for it.
public nonisolated protocol ReplacementWatching: Sendable {
    /// Call on the monitor's queue.
    func start(onEvent: @escaping @Sendable () -> Void)
    /// Reopen the watches on what the paths resolve to now.
    func rearm()
    /// Watch the executable at `path` as well, from now on.
    func follow(path: String)
}

extension HostVnodeWatcher: ReplacementWatching {}

public nonisolated struct LiveReplacementInspector: ReplacementInspecting {
    public init() {}

    public func inspect(_ identity: HostExecutableIdentity) -> ReplacementInspection {
        guard let file = HostExecutableFileInfo.read(path: identity.path) else { return .missing }
        if file.device == identity.device, file.inode == identity.inode { return .unchanged }
        let cdhash = HostStaticCodeSigningInfo.read(path: identity.path)?.cdhash
        if let cdhash, cdhash == identity.cdhash { return .unchanged }
        return .replaced(cdhash: cdhash)
    }

    public func currentPath(_ identity: HostExecutableIdentity) -> String? {
        HostExecutableLocation.current(pid: getpid(), device: identity.device, inode: identity.inode)
    }
}

public nonisolated struct LiveCandidateRequirementCheck: CandidateRequirementChecking {
    public init() {}

    public func check(path: String, requirement: String) -> OSStatus {
        HostStaticCodeRequirementCheck.check(path: path, requirement: requirement)
    }
}

public nonisolated struct HostReplacementPolicy: Sendable {
    public var debounce: TimeInterval = 1
    /// Delay for `.clientConnected` and `.nudge`: they come from a running
    /// app, so the install that launched it is already complete.
    public var promptDelay: TimeInterval = 0
    /// How long the app must be missing before the helper looks where it
    /// went, and how long it looks once per `debounce` for it to come back.
    public var missingGrace: TimeInterval = 30
    /// The pace of looking after that.
    public var missingInterval: TimeInterval = 30
    /// How long a removed app keeps its terminals with no client connected,
    /// so that trashing one version and downloading another loses nothing.
    public var removedGrace: TimeInterval = 3600
    /// For the first question and the ones after it; the last one repeats.
    public var probeTimeouts: [TimeInterval] = [5, 15, 30, 60]
    /// Between a question that got no answer and the next one.
    public var probeDelays: [TimeInterval] = [1, 5, 30, 60]
    public var execAttempts = 3
    /// After the monitor has finished without replacing this process, an
    /// app trigger this long after it checks once more (#0965).
    public var retryAfterFinish: TimeInterval = 60

    public init() {}
}

/// Decides what a helper does when its executable is replaced on disk
/// (#0716): exec the new image with its state, exit, shut its Terminal
/// Sessions down, or keep running. Everything runs on `queue`.
public nonisolated final class HostReplacementMonitor: @unchecked Sendable {
    public enum Trigger: String, Sendable {
        case fileEvent
        case clientConnected
        case nudge
    }

    public enum KeepReason: Equatable, Sendable {
        case unchanged
        case requirementFailed(OSStatus)
        case execFailed
    }

    public enum Decision: Equatable, Sendable {
        case exec(path: String)
        case exitNow
        /// Nothing else is possible: end every terminal, and tell the user.
        case endTerminals(HostEndReason)
        case keepRunning(KeepReason)
    }

    private let identity: HostExecutableIdentity
    private let queue: DispatchQueue
    private let scheduler: any HostScheduling
    private let inspector: any ReplacementInspecting
    private let checker: any CandidateRequirementChecking
    private let prober: any HandoffProbing
    private let watcher: (any ReplacementWatching)?
    private let policy: HostReplacementPolicy
    private let readiness: @Sendable () -> HostSupervisor.HandoffReadiness
    private let onDecision: @Sendable (Decision) -> Void

    private var pendingCheck: HostScheduledWork?
    /// This and the other times here are the scheduler's `uptime`.
    private var pendingDeadline: Duration?
    private var probing = false
    /// Where the app went, once it was missing from its own place.
    private var followed: HostExecutableIdentity?
    /// The last look that found no app, and how long it has been gone in all.
    private var missingAt: Duration?
    private var missingFor: Duration = .zero
    /// The same, for the time with no client connected.
    private var aloneAt: Duration?
    private var aloneFor: Duration = .zero
    /// A look counts for at most this much, whatever the clock says.
    private static let longestLook: Duration = .seconds(60)
    private var execPending: HostExecutableIdentity?
    /// The next step ends terminals and waits until no client is connected.
    private var waitsForClient = false
    /// Questions in a row that the candidate didn't answer.
    private var unanswered = 0
    private var probedCDHash: Data?
    private var execFailures = 0
    private var finished = false
    private var finishedAt: Duration?
    private var finishedBy: Decision?
    private var armed = false
    private var lastIgnoredState: String?

    public init(identity: HostExecutableIdentity, queue: DispatchQueue, scheduler: any HostScheduling, inspector: any ReplacementInspecting = LiveReplacementInspector(), checker: any CandidateRequirementChecking = LiveCandidateRequirementCheck(), prober: any HandoffProbing, watcher: (any ReplacementWatching)?, policy: HostReplacementPolicy = HostReplacementPolicy(), readiness: @escaping @Sendable () -> HostSupervisor.HandoffReadiness, onDecision: @escaping @Sendable (Decision) -> Void) {
        self.identity = identity
        self.queue = queue
        self.scheduler = scheduler
        self.inspector = inspector
        self.checker = checker
        self.prober = prober
        self.watcher = watcher
        self.policy = policy
        self.readiness = readiness
        self.onDecision = onDecision
    }

    /// An unsigned or ad-hoc helper can't hit the stale-signature failure,
    /// so nothing is armed for it.
    public var isArmed: Bool {
        queue.sync { armed }
    }

    /// For the log and tests. Call on `queue`.
    public var stateDescription: String {
        guard armed else { return "unarmed" }
        guard finished else { return "watching" }
        return "finished (\(finishedBy.map { String(describing: $0) } ?? "?"))"
    }

    public func start() {
        queue.async { [self] in
            guard identity.candidateRequirement != nil else {
                logger.notice("not team-signed: replacement monitor off")
                return
            }
            armed = true
            watcher?.start { [weak self] in self?.trigger(.fileEvent) }
            logger.info("watching \(self.identity.path, privacy: .public) for replacement")
        }
    }

    public func trigger(_ trigger: Trigger) {
        queue.async { [self] in
            if armed, finished, trigger != .fileEvent, canRetryAfterFinish() {
                logger.notice("trigger \(trigger.rawValue, privacy: .public) \(self.policy.retryAfterFinish, privacy: .public)s or more after \(self.stateDescription, privacy: .public): checking again")
                reopen()
            }
            guard armed, !finished else {
                let state = stateDescription
                if state != lastIgnoredState {
                    lastIgnoredState = state
                    logger.notice("trigger \(trigger.rawValue, privacy: .public) ignored: \(state, privacy: .public)")
                }
                return
            }
            let delay = trigger == .fileEvent ? policy.debounce : policy.promptDelay
            if scheduleCheck(in: delay) {
                logger.info("trigger \(trigger.rawValue, privacy: .public): check in \(delay, privacy: .public)s")
            }
        }
    }

    /// Call on `queue` when a client closes.
    public func clientClosed() {
        guard !finished, !readiness().helloClients else { return }
        if let candidate = execPending {
            execPending = nil
            decideExec(candidate)
        } else if waitsForClient || missingAt != nil {
            scheduleCheck(in: policy.promptDelay)
        }
    }

    /// Call on `queue` when an `.exitNow` decision didn't exit because
    /// something is held now: decide again from what is on disk.
    public func reconsider() {
        guard armed else { return }
        logger.notice("exit refused; checking again")
        reopen()
        scheduleCheck(in: policy.debounce)
    }

    /// A successful exec replaces this process, so `.exec` is never reopened.
    private func canRetryAfterFinish() -> Bool {
        guard let finishedAt, finishedBy != nil else { return false }
        if case .exec? = finishedBy { return false }
        return scheduler.uptime - finishedAt >= .seconds(policy.retryAfterFinish)
    }

    private func reopen() {
        finished = false
        finishedAt = nil
        finishedBy = nil
        execFailures = 0
        lastIgnoredState = nil
    }

    /// Call on `queue` when an `exec` decision's exec returned.
    public func execFailed() {
        execFailures += 1
        finished = false
        if execFailures >= policy.execAttempts {
            logger.error("exec failed \(self.execFailures, privacy: .public) times; keeping running")
            finish(.keepRunning(.execFailed))
            markFinished(.keepRunning(.execFailed))
            return
        }
        scheduleCheck(in: policy.debounce)
    }

    /// Schedules a check `delay` from now unless one is already due no later,
    /// so a later trigger never postpones a pending check. Returns whether
    /// the deadline moved.
    @discardableResult
    private func scheduleCheck(in delay: TimeInterval) -> Bool {
        let deadline = scheduler.uptime + .seconds(delay)
        if pendingCheck != nil, let pendingDeadline, pendingDeadline <= deadline { return false }
        pendingCheck?.cancel()
        pendingDeadline = deadline
        pendingCheck = scheduler.schedule(after: delay, on: queue) { [weak self] in
            self?.check()
        }
        return true
    }

    private func check() {
        pendingCheck = nil
        pendingDeadline = nil
        guard armed, !finished else { return }
        guard !probing else {
            scheduleCheck(in: policy.debounce)
            return
        }
        // A deferred exec is only good for the candidate it probed; this
        // check decides again from what is on disk now.
        execPending = nil
        waitsForClient = false
        let (place, inspection) = look()
        switch inspection {
        case .unchanged:
            found()
            unanswered = 0
            onDecision(.keepRunning(.unchanged))
        case .missing:
            unanswered = 0
            missing()
        case .replaced(let cdhash):
            found()
            if cdhash != probedCDHash { unanswered = 0 }
            replaced(by: place, cdhash: cdhash)
        }
    }

    /// The app's own place comes first, then the one it was moved to.
    private func look() -> (place: HostExecutableIdentity, inspection: ReplacementInspection) {
        let inspection = inspector.inspect(identity)
        guard inspection == .missing, let followed else { return (identity, inspection) }
        return (followed, inspector.inspect(followed))
    }

    private func found() {
        missingAt = nil
        missingFor = .zero
        aloneAt = nil
        aloneFor = .zero
        watcher?.rearm()
    }

    /// The user moved or removed the app, or is in the middle of replacing
    /// it. Nothing ends while a client is connected or while the app is
    /// somewhere else on this Mac.
    private func missing() {
        let now = scheduler.uptime
        if let missingAt { missingFor += min(Self.longestLook, now - missingAt) }
        missingAt = now
        if readiness().helloClients {
            aloneAt = nil
            aloneFor = .zero
        } else {
            if let aloneAt { aloneFor += min(Self.longestLook, now - aloneAt) }
            aloneAt = now
        }
        guard missingFor >= .seconds(policy.missingGrace) else {
            scheduleCheck(in: policy.debounce)
            return
        }
        if let path = inspector.currentPath(identity), !HostExecutableLocation.isInTrash(path) {
            logger.notice("the app moved; following it to \(path, privacy: .public)")
            followed = identity.moved(to: path)
            watcher?.follow(path: path)
            found()
            onDecision(.keepRunning(.unchanged))
            return
        }
        if aloneFor >= .seconds(policy.removedGrace) {
            logger.error("executable missing for \(self.policy.removedGrace, privacy: .public)s with no client")
            end(.appRemoved)
            return
        }
        scheduleCheck(in: policy.missingInterval)
    }

    private func replaced(by place: HostExecutableIdentity, cdhash: Data?) {
        let requirement = identity.candidateRequirement ?? ""
        let status = checker.check(path: place.path, requirement: requirement)
        guard status == 0 else {
            logger.error("replacement fails the code-signing requirement (OSStatus \(status, privacy: .public)); not exec'ing")
            onDecision(.keepRunning(.requirementFailed(status)))
            return
        }
        logger.notice("replacement detected cdhash=\(cdhash?.map { String(format: "%02x", $0) }.joined() ?? "?", privacy: .public); probing")
        probing = true
        probedCDHash = cdhash
        let timeout = Self.step(unanswered, of: policy.probeTimeouts)
        prober.probe(path: place.path, timeout: timeout) { [weak self] result in
            guard let self else { return }
            queue.async { self.probed(result, candidate: place) }
        }
    }

    private static func step(_ index: Int, of values: [TimeInterval]) -> TimeInterval {
        values.isEmpty ? 5 : values[min(index, values.count - 1)]
    }

    private func probed(_ result: HandoffProbeResult, candidate: HostExecutableIdentity) {
        probing = false
        guard !finished else { return }
        switch result {
        case .spawnFailed(let code):
            logger.notice("probe couldn't start (errno \(code, privacy: .public)); retrying")
            scheduleCheck(in: policy.debounce)
        case .noAnswer(let why):
            let delay = Self.step(unanswered, of: policy.probeDelays)
            unanswered += 1
            logger.error("replacement gave no handoff versions (\(why, privacy: .public)); terminals keep running, asking again in \(delay, privacy: .public)s")
            scheduleCheck(in: delay)
        case .reply(let reply):
            unanswered = 0
            guard reply.isCompatible(current: HostHandoffVersion.current) else {
                logger.error("replacement reads handoff \(reply.handoffReadable, privacy: .public), this host writes \(HostHandoffVersion.current, privacy: .public): incompatible")
                end(.incompatible(old: HostHandoffVersion.current, new: reply.handoffReadable))
                return
            }
            if readiness().isEmpty {
                finish(.exitNow)
            } else if readiness().helloClients {
                logger.notice("exec deferred until the connected app leaves")
                execPending = candidate
            } else {
                decideExec(candidate)
            }
        }
    }

    /// The requirement was checked before the probe, but the file can be
    /// replaced again while probing or while the exec is deferred, so it is
    /// checked once more right before the masters are handed to it.
    private func decideExec(_ candidate: HostExecutableIdentity) {
        if readiness().isEmpty {
            finish(.exitNow)
            return
        }
        guard case .replaced(let cdhash) = inspector.inspect(candidate), cdhash == probedCDHash else {
            logger.notice("executable changed since the probe; checking again")
            scheduleCheck(in: policy.debounce)
            return
        }
        let status = checker.check(path: candidate.path, requirement: identity.candidateRequirement ?? "")
        guard status == 0 else {
            logger.error("replacement fails the code-signing requirement at exec (OSStatus \(status, privacy: .public)); not exec'ing")
            onDecision(.keepRunning(.requirementFailed(status)))
            return
        }
        finish(.exec(path: candidate.path))
    }

    /// The last resort. Never while Batty is connected, with the terminals
    /// in use; it checks again once the client has left.
    private func end(_ reason: HostEndReason) {
        let ready = readiness()
        if ready.isEmpty {
            finish(.exitNow)
        } else if ready.helloClients {
            logger.notice("terminals keep running until the connected app leaves")
            waitsForClient = true
        } else {
            finish(.endTerminals(reason))
        }
    }

    private func markFinished(_ decision: Decision) {
        finished = true
        finishedAt = scheduler.uptime
        finishedBy = decision
    }

    private func finish(_ decision: Decision) {
        if case .keepRunning = decision {} else { markFinished(decision) }
        pendingCheck?.cancel()
        pendingCheck = nil
        pendingDeadline = nil
        onDecision(decision)
    }
}
