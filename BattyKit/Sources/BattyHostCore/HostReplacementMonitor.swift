// HostReplacementMonitor.swift

import Darwin
import Foundation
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
}

/// Validates a candidate against a requirement; `errSecSuccess` (0) or the
/// failing OSStatus.
public nonisolated protocol CandidateRequirementChecking: Sendable {
    func check(path: String, requirement: String) -> OSStatus
}

public nonisolated enum HandoffProbeResult: Equatable, Sendable {
    case reply(HostHandoffProbeReply)
    /// It ran but gave no usable answer: timed out or printed something
    /// else. A pre-#0716 BattyHost does this.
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
    public var missingGrace: TimeInterval = 30
    public var probeTimeout: TimeInterval = 5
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
        case shutdownIncompatible(old: Int, new: [Int]?)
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
    private var missingSince: Duration?
    private var execPendingPath: String?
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
        guard let path = execPendingPath, !finished, !readiness().helloClients else { return }
        execPendingPath = nil
        decideExec(path: path)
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
        execPendingPath = nil
        switch inspector.inspect(identity) {
        case .unchanged:
            missingSince = nil
            watcher?.rearm()
            onDecision(.keepRunning(.unchanged))
        case .missing:
            let since = missingSince ?? scheduler.uptime
            missingSince = since
            if scheduler.uptime - since >= .seconds(policy.missingGrace) {
                logger.error("executable missing for \(self.policy.missingGrace, privacy: .public)s")
                giveUp(new: nil)
            } else {
                scheduleCheck(in: policy.debounce)
            }
        case .replaced(let cdhash):
            missingSince = nil
            watcher?.rearm()
            replaced(cdhash: cdhash)
        }
    }

    private func replaced(cdhash: Data?) {
        let requirement = identity.candidateRequirement ?? ""
        let status = checker.check(path: identity.path, requirement: requirement)
        guard status == 0 else {
            logger.error("replacement fails the code-signing requirement (OSStatus \(status, privacy: .public)); not exec'ing")
            onDecision(.keepRunning(.requirementFailed(status)))
            return
        }
        logger.notice("replacement detected cdhash=\(cdhash?.map { String(format: "%02x", $0) }.joined() ?? "?", privacy: .public); probing")
        probing = true
        probedCDHash = cdhash
        let path = identity.path
        prober.probe(path: path, timeout: policy.probeTimeout) { [weak self] result in
            guard let self else { return }
            queue.async { self.probed(result, path: path) }
        }
    }

    private func probed(_ result: HandoffProbeResult, path: String) {
        probing = false
        guard !finished else { return }
        switch result {
        case .spawnFailed(let code):
            logger.notice("probe couldn't start (errno \(code, privacy: .public)); retrying")
            scheduleCheck(in: policy.debounce)
        case .noAnswer(let why):
            logger.error("replacement gave no handoff versions (\(why, privacy: .public)): treated as incompatible")
            giveUp(new: nil)
        case .reply(let reply):
            guard reply.isCompatible(current: HostHandoffVersion.current) else {
                logger.error("replacement reads handoff \(reply.handoffReadable, privacy: .public), this host writes \(HostHandoffVersion.current, privacy: .public): incompatible")
                giveUp(new: reply.handoffReadable)
                return
            }
            if readiness().isEmpty {
                finish(.exitNow)
            } else if readiness().helloClients {
                logger.notice("exec deferred until the connected app leaves")
                execPendingPath = path
            } else {
                decideExec(path: path)
            }
        }
    }

    /// The requirement was checked before the probe, but the file can be
    /// replaced again while probing or while the exec is deferred, so it is
    /// checked once more right before the masters are handed to it.
    private func decideExec(path: String) {
        if readiness().isEmpty {
            finish(.exitNow)
            return
        }
        guard case .replaced(let cdhash) = inspector.inspect(identity), cdhash == probedCDHash else {
            logger.notice("executable changed since the probe; checking again")
            scheduleCheck(in: policy.debounce)
            return
        }
        let status = checker.check(path: path, requirement: identity.candidateRequirement ?? "")
        guard status == 0 else {
            logger.error("replacement fails the code-signing requirement at exec (OSStatus \(status, privacy: .public)); not exec'ing")
            onDecision(.keepRunning(.requirementFailed(status)))
            return
        }
        finish(.exec(path: path))
    }

    private func giveUp(new: [Int]?) {
        finish(readiness().isEmpty ? .exitNow : .shutdownIncompatible(old: HostHandoffVersion.current, new: new))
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
