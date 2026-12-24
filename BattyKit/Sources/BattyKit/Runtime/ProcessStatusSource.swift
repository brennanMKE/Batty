// ProcessStatusSource.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProcessStatusSource")

/// The observed state one Process Status sample produces. A remote source
/// fills `lastSampleAt` with its server's sample time.
public struct ProcessStatusSample: Equatable, Sendable {
    public var runState: ProcessStatusPaneContent.RunState
    public var snapshot: ProcessStatusPaneContent.Snapshot?
    public var lastSampleAt: Date?
    public var lastSeenAt: Date?
    public var hasNoSelection: Bool

    public init(
        runState: ProcessStatusPaneContent.RunState,
        snapshot: ProcessStatusPaneContent.Snapshot?,
        lastSampleAt: Date?,
        lastSeenAt: Date?,
        hasNoSelection: Bool
    ) {
        self.runState = runState
        self.snapshot = snapshot
        self.lastSampleAt = lastSampleAt
        self.lastSeenAt = lastSeenAt
        self.hasNoSelection = hasNoSelection
    }
}

/// Where a Process Status Pane's samples come from. `ProcessStatusPaneContent`
/// publishes whatever its source delivers; the source owns resolving the
/// target and sampling it.
///
/// Contract (the same as `SystemMetricsSource`):
/// - `start` is called once. It stores `onSample`. Unpaused, it begins
///   sampling and delivers one sample promptly; paused, it does no work and
///   holds no resources until resumed.
/// - `setPaused(true)` stops all periodic work, and a value already in flight
///   is never delivered. `setPaused(false)` resumes with one fresh delivery.
///   Both are idempotent.
/// - `refresh()` asks for one delivery now and returns after it has been
///   delivered, or at once when paused or stopped.
/// - `stop()` is final, synchronous and idempotent. Nothing is delivered after
///   it returns.
/// - Every delivery is a main-actor call of `onSample`, never made from
///   `body`, `onAppear`, geometry or focus callbacks
///   (`docs/swiftui-observation-rules.md`).
/// - `interval` is a request: a local source ticks at it, a remote one asks
///   its server for it.
///
/// Process Status adds:
/// - Each delivery is the whole current state, not a diff. A tick that
///   changes nothing delivers equal values.
/// - Resuming does not deliver once the target has tombstoned (`.exited`):
///   there is nothing left to sample.
/// - `retarget` while paused stores the target, resets the state and delivers
///   nothing. While running, it delivers one sample of the new target at once.
@MainActor
public protocol ProcessStatusSource: AnyObject {
    func start(
        target: ProcessStatusPaneContent.Target?,
        interval: Duration,
        paused: Bool,
        onSample: @escaping @MainActor (ProcessStatusSample) -> Void
    )
    func setPaused(_ paused: Bool)
    func retarget(_ target: ProcessStatusPaneContent.Target?, seedPid: pid_t?)
    /// Retargets to `.pinned(child.id)`, expecting that child's identity: if
    /// the pid now names another process, the target ends as `.exited`
    /// without sampling it. Paused and running behave as in `retarget`.
    func pin(child: ProcessInspector.ChildProcess)
    /// Retargets to `.pinned(process.id)` for a row of `runningProcesses()`.
    /// A server's source also expects the row's start time. A requirement,
    /// not extension-only, so that version dispatches dynamically.
    func pin(process: ProcessInspector.RunningProcess)
    func refresh() async
    func stop()
    /// The pid a `.followingName` target currently follows; nil otherwise.
    /// Synchronous because `retarget(_:seedPid:)` sets it while paused,
    /// without a delivery.
    var followedPid: pid_t? { get }
    /// A `.pinned` target's identity, recorded when the pin first resolves
    /// (or given as a restored pin) and cleared on retarget. Synchronous for
    /// the same reason as ``followedPid``.
    var pinnedIdentity: ProcessInspector.ListedIdentity? { get }

    // On-demand reads: one-shot, never periodic, and independent of
    // pause/retarget/stop (a paused or stopped source still answers). `nil`
    // means the read failed (a dead or unreadable pid, a failed table walk),
    // never an empty answer. They return on the main actor; the caller, not
    // the source, discards an answer for a pid it no longer shows.
    func openFiles(pid: pid_t) async -> [ProcessInspector.OpenFileDescriptor]?
    func children(pid: pid_t) async -> [ProcessInspector.ChildProcess]?
    func runningProcesses() async -> [ProcessInspector.RunningProcess]?
    /// `openFiles(pid:)` with how many there were in all; a server caps its
    /// answer. Requirements, not extension-only, so a source's own version
    /// dispatches dynamically.
    func openFileListing(pid: pid_t) async -> ProcessStatusListing<ProcessInspector.OpenFileDescriptor>?
    func childListing(pid: pid_t) async -> ProcessStatusListing<ProcessInspector.ChildProcess>?
}

/// An on-demand answer and its total, which is larger than `items.count`
/// when the source capped the answer.
public struct ProcessStatusListing<Element> {
    public var items: [Element]
    public var totalCount: Int

    public init(items: [Element], totalCount: Int) {
        self.items = items
        self.totalCount = totalCount
    }

    /// How many the answer left out.
    public var moreCount: Int { max(0, totalCount - items.count) }
}

extension ProcessStatusListing: Equatable where Element: Equatable {}

extension ProcessStatusSource {
    public func pin(process: ProcessInspector.RunningProcess) {
        retarget(.pinned(process.id), seedPid: nil)
    }

    public func openFileListing(pid: pid_t) async -> ProcessStatusListing<ProcessInspector.OpenFileDescriptor>? {
        await openFiles(pid: pid).map { ProcessStatusListing(items: $0, totalCount: $0.count) }
    }

    public func childListing(pid: pid_t) async -> ProcessStatusListing<ProcessInspector.ChildProcess>? {
        await children(pid: pid).map { ProcessStatusListing(items: $0, totalCount: $0.count) }
    }
}

/// Samples this Mac's process table through `ProcessInspector`.
///
/// Samples only what the design's spike proved obtainable via libproc for
/// a same-uid target, at a 1-second cadence: CPU% (delta-computed),
/// memory footprint, thread count, open-file count. No subprocess, no
/// Mach task port — every call in `ProcessInspector` is synchronous and
/// sub-millisecond, so the sampling loop runs directly on this type's own
/// actor (MainActor, this package's default isolation) with no dispatch
/// hop.
@MainActor
public final class LocalProcessStatusSource: ProcessStatusSource {
    private enum Resolution {
        case pid(pid_t)
        /// A pid found by re-enumerating this tick after a loss; its sample must not re-enumerate.
        case successorPid(pid_t)
        case noSelection
        case sourceTabGone
        case waitingForName
        /// The process-table walk failed, so nothing is known and the tick changes nothing.
        case lookupFailed
        /// A pin's expected process is gone, or its pid now names another process.
        case pinnedProcessReplaced
    }

    /// A pin kept from before Batty quit, with the identity it was captured
    /// with; nil when the pin never resolved or its process had ended.
    public struct RestoredPin: Equatable, Sendable {
        public var identity: ProcessInspector.ListedIdentity?

        public init(identity: ProcessInspector.ListedIdentity?) {
            self.identity = identity
        }
    }

    private let tabLookup: (UUID) -> TabRuntime?
    /// Injectable so `ProcessStatusPaneContentTests` can drive
    /// `.failure(.unexpected(errno:))` deterministically (#0356) — no live
    /// process reliably produces that errno, so tests inject it instead of
    /// hunting for one. Defaults to the real `ProcessInspector.coreMetrics`,
    /// following the same protocol/closure-with-a-real-default seam
    /// `GitStatusPaneContent` already uses for `scanner`/`watcherFactory`.
    private let coreMetricsProvider: @MainActor (pid_t) -> Result<ProcessInspector.CoreMetrics, ProcessInspector.SampleFailure>
    /// `#0428`: the sampler's own notion of time. Injectable so
    /// `ProcessStatusPaneLifecycleWiringTests` can drive the periodic
    /// sampling loop with a `TestClock` — advancing it explicitly instead
    /// of waiting on a real interval. Defaults to the real `SystemClock`.
    /// `#0431`: also the timestamp ``cpuPercent(for:)`` feeds
    /// `ProcessCPUDeltaTracker` as `at:`, so `ProcessStatusPaneContentTests`'
    /// CPU% tests can control that interval explicitly too, instead of
    /// bracketing it with `Date()`.
    private let clock: SchedulingClock
    /// Resolves a followed name to a pid, or reports that the walk failed.
    /// Defaults to the real enumerator; injectable so tests can script which
    /// process appears and disappears, and when the walk fails.
    private let nameResolver: @MainActor (String) -> ProcessInspector.NameLookup
    /// Reads a pid's enumerator name and start time. Injectable so tests can
    /// script PID reuse; defaults to the real `bsdInfo` read.
    private let identityReader: @MainActor (pid_t) -> ProcessInspector.ListedIdentity?
    /// Read once per successful sample. Injectable so tests can script a
    /// change of folder; defaults to the real `proc_pidinfo` read.
    private let workingDirectoryReader: @MainActor (pid_t) -> String?
    /// Read for a pinned pid whose identity can't be read.
    private let processTable: any ProcessTableReading

    private var target: ProcessStatusPaneContent.Target?
    private var state = ProcessStatusSample(runState: .running, snapshot: nil, lastSampleAt: nil, lastSeenAt: nil, hasNoSelection: true)
    private var onSample: (@MainActor (ProcessStatusSample) -> Void)?
    private var interval: Duration = .seconds(1)
    private var isPaused = true
    private var isStopped = false

    /// The process currently resolved for a `.followingName` target. `identity`
    /// is nil when it could not be read at resolution time, which disables the
    /// reuse check for that process. Cleared when the process is lost and on
    /// every ``retarget(_:seedPid:)``.
    private struct FollowedProcess {
        var pid: pid_t
        var identity: ProcessInspector.ListedIdentity?
    }
    private var followed: FollowedProcess?
    /// A `.pinned` target's identity, read the first time the pin resolves,
    /// or given as a restored pin or by `pin(child:)`. Cleared by ``retarget(_:seedPid:)``.
    public private(set) var pinnedIdentity: ProcessInspector.ListedIdentity?
    private var pinnedIdentityRead = false
    /// The pinned process as its first resolve found it. Set also when its
    /// identity can't be read, as for another user's process.
    private var pinnedStamp: ProcessStamp?
    /// Set for a restored pin and by `pin(child:)`: the first resolve checks the pid still names
    /// the stored process, by name and start time. Every later resolve of any pin compares the
    /// start time.
    private var verifiesPinnedIdentity = false
    /// Applied by ``start(target:interval:paused:onSample:)`` when its target
    /// is `.pinned`.
    private let restoredPin: RestoredPin?
    private var samplingTask: Task<Void, Never>?
    /// `#0314` merge: the pid-keyed CPU-delta baseline (review round 1,
    /// B2 — mode B's followed pid changes tick to tick, and delta-ing
    /// process B's current CPU time against process A's previous sample
    /// produces a meaningless bogus value) is the shared
    /// `ProcessCPUDeltaTracker` (`ProcessCPUDeltaTracker.swift`, #0314),
    /// fed one `ProcessSample` at a time here. A pid absent from one call's
    /// `samples` simply doesn't appear in the tracker's next internal
    /// baseline, which is exactly "reset on pid change" for a
    /// single-sample-per-tick caller like this one.
    private var cpuTracker = ProcessCPUDeltaTracker()
    /// The errno last logged at `.error` for the current `.unavailable`
    /// run — lets `sample(pid:)` tell "just became unavailable" and "the
    /// failure reason itself changed" (both worth an `.error` line) apart
    /// from "same failure, same tick as before" (logged at `.debug`
    /// instead, so a stuck pane doesn't spam Console.app once per second).
    /// Only cleared on recovery (the `.success` branch), not on every other
    /// way out of `.unavailable` — that's sufficient because every other
    /// exit (a retarget back to `.running`, or a later sample landing
    /// on `.exited`/`.permissionDenied`) already changes `runState` away
    /// from `.unavailable`, so the `.unexpected` branch's own
    /// `runState != .unavailable` check logs at `.error` on the next
    /// failure regardless of whatever errno is left over in this property.
    private var lastUnavailableErrno: Int32?

    /// `tabLookup` has no default: resolving a `.followingTab` target —
    /// including one chosen later through ``retarget(_:seedPid:)``, which
    /// reuses this same closure — depends entirely on it. A nil-returning
    /// lookup tombstones every such target as `.sourceTabGone`.
    ///
    /// `restoredPin`, with a `.pinned` start target, says the pin was kept
    /// from before Batty quit. The first resolve shows the process only while
    /// its pid still has the stored identity, because the pid may have been
    /// reused while Batty was closed; a pin stored with no identity can't be
    /// checked, so it ends without sampling.
    public init(
        restoredPin: RestoredPin? = nil,
        tabLookup: @escaping (UUID) -> TabRuntime?,
        coreMetricsProvider: @escaping @MainActor (pid_t) -> Result<ProcessInspector.CoreMetrics, ProcessInspector.SampleFailure> = ProcessInspector.coreMetrics,
        clock: SchedulingClock = SystemClock(),
        nameResolver: @escaping @MainActor (String) -> ProcessInspector.NameLookup = ProcessInspector.firstSameUserProcess(named:),
        identityReader: @escaping @MainActor (pid_t) -> ProcessInspector.ListedIdentity? = ProcessInspector.listedIdentity(pid:),
        workingDirectoryReader: @escaping @MainActor (pid_t) -> String? = ProcessInspector.workingDirectory(pid:),
        processTable: any ProcessTableReading = SystemProcessTable()
    ) {
        self.processTable = processTable
        self.tabLookup = tabLookup
        self.workingDirectoryReader = workingDirectoryReader
        self.coreMetricsProvider = coreMetricsProvider
        self.clock = clock
        self.nameResolver = nameResolver
        self.identityReader = identityReader
        self.restoredPin = restoredPin
    }

    // MARK: - ProcessStatusSource

    public var followedPid: pid_t? { followed?.pid }

    public func start(
        target: ProcessStatusPaneContent.Target?,
        interval: Duration,
        paused: Bool,
        onSample: @escaping @MainActor (ProcessStatusSample) -> Void
    ) {
        guard !isStopped else { return }
        self.target = target
        self.interval = interval
        self.onSample = onSample
        state.hasNoSelection = target == nil
        if case .pinned = target, let restoredPin {
            pinnedIdentity = restoredPin.identity
            pinnedIdentityRead = true
            verifiesPinnedIdentity = true
        }
        if !paused {
            setPaused(false)
        }
    }

    public func setPaused(_ paused: Bool) {
        guard !isStopped, paused != isPaused else { return }
        isPaused = paused
        if paused {
            stopSampling()
        } else {
            startSampling()
        }
    }

    /// `seedPid` applies to `.followingName` only: when that pid is alive and
    /// listed under the followed name, it is followed first, ahead of the
    /// enumerator's first match.
    public func retarget(_ newTarget: ProcessStatusPaneContent.Target?, seedPid: pid_t?) {
        retarget(newTarget, seedPid: seedPid, expecting: nil)
    }

    public func pin(child: ProcessInspector.ChildProcess) {
        retarget(.pinned(child.id), seedPid: nil, expecting: child.listedIdentity)
    }

    /// `expecting` makes the first resolve of a `.pinned` target check the
    /// pid still names that process, as a restored pin's does.
    private func retarget(
        _ newTarget: ProcessStatusPaneContent.Target?,
        seedPid: pid_t?,
        expecting identity: ProcessInspector.ListedIdentity?
    ) {
        guard !isStopped else { return }
        stopSampling()
        target = newTarget
        followed = nil
        pinnedIdentity = identity
        pinnedIdentityRead = identity != nil
        pinnedStamp = nil
        verifiesPinnedIdentity = identity != nil
        if case .followingName(let name) = newTarget, let seedPid,
           let identity = identityReader(seedPid), identity.name == name {
            followed = FollowedProcess(pid: seedPid, identity: identity)
        }
        state = ProcessStatusSample(runState: .running, snapshot: nil, lastSampleAt: nil, lastSeenAt: nil, hasNoSelection: newTarget == nil)
        if !isPaused {
            startSampling()
        }
    }

    public func refresh() async {
        guard !isStopped, !isPaused else { return }
        performSample()
    }

    public func openFiles(pid: pid_t) async -> [ProcessInspector.OpenFileDescriptor]? {
        ProcessInspector.listOpenFileDescriptors(pid: pid)
    }

    public func children(pid: pid_t) async -> [ProcessInspector.ChildProcess]? {
        ProcessInspector.children(ofPid: pid)
    }

    public func runningProcesses() async -> [ProcessInspector.RunningProcess]? {
        ProcessInspector.allSameUserProcesses()
    }

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        stopSampling()
        onSample = nil
    }

    // MARK: - Test hooks

    /// Testability hook only (`internal`, reached via `@testable import`
    /// in `BattyKitTests`) — lets a test assert the sampling `Task` is
    /// actually gone after pause/stop, not merely that published state
    /// stopped changing; a leaked once-per-second-waking `Task` would
    /// otherwise go undetected.
    var isSamplingTaskAlive: Bool { samplingTask != nil }

    /// Testability hook only (`internal`) — forces one `performSample()`
    /// call synchronously, whatever the pause state, so a test can control
    /// exactly when a sample happens. Delivers while a callback is stored.
    func sampleNowForTesting() {
        performSample()
    }

    // MARK: - Sampling

    /// Starts (or resumes) the sampling loop. Guarded on `runState`
    /// *twice* — once before the immediate sample, once after (review
    /// round 1, B4): the immediate `performSample()` call below can
    /// itself discover the target is gone and tombstone mid-call, and
    /// without the second guard this function would go on to schedule a
    /// fresh periodic `Task` anyway, which would then re-detect the same
    /// exit a second time roughly a tick later — proved empirically: a
    /// pane pinned to an already-exited pid tombstoned once at the
    /// immediate sample, then again ~1s later with a *later* timestamp,
    /// silently overwriting the first (and, pre-B5-fix, correct) exit
    /// time. "Stops sampling — there is nothing left to sample" (the
    /// design's own words) means exactly that: no further `performSample`
    /// call of any kind once `.exited`.
    private func startSampling() {
        guard samplingTask == nil else { return }
        if case .exited = state.runState { return }
        performSample()
        if case .exited = state.runState { return }
        let interval = interval
        let clock = clock
        samplingTask = Task { [weak self] in
            while true {
                await clock.sleep(for: interval)
                guard let self else { return }
                if Task.isCancelled { return }
                guard !self.isPaused, !self.isStopped else { return }
                self.performSample()
            }
        }
    }

    private func stopSampling() {
        samplingTask?.cancel()
        samplingTask = nil
        cpuTracker.reset()
    }

    /// `identityReader` can't read another user's process, which a reused pid
    /// may well be; the process table can.
    private func currentStamp(of pid: pid_t) -> ProcessStamp? {
        identityReader(pid)?.stamp(pid: pid) ?? processTable.record(of: pid)?.stamp
    }

    private func resolveTarget() -> Resolution {
        switch target {
        case .pinned(let pid):
            if verifiesPinnedIdentity {
                verifiesPinnedIdentity = false
                guard let expected = pinnedIdentity, identityReader(pid) == expected else { return .pinnedProcessReplaced }
                pinnedStamp = expected.stamp(pid: pid)
            } else if !pinnedIdentityRead {
                pinnedIdentityRead = true
                pinnedIdentity = identityReader(pid)
                pinnedStamp = pinnedIdentity?.stamp(pid: pid) ?? processTable.record(of: pid)?.stamp
            } else if let pinnedStamp, let current = currentStamp(of: pid), current != pinnedStamp {
                // Only the start time: a process that execs another program
                // changes its name and stays the same process.
                return .pinnedProcessReplaced
            }
            return .pid(pid)
        case .followingTab(let tabID):
            guard let tab = tabLookup(tabID) else { return .sourceTabGone }
            guard let pid = tab.foregroundPID else { return .noSelection }
            return .pid(pid)
        case .followingName(let name):
            if let followed {
                // One `proc_pidinfo` per tick; a different start time or name
                // means the kernel recycled the pid or the process exec'd into another name.
                if let recorded = followed.identity, let current = identityReader(followed.pid), current != recorded {
                    logger.info("process-status: followed name=\(name, privacy: .public) pid=\(followed.pid, privacy: .public) was recycled or changed name, re-resolving")
                    let resolution = reresolve(name: name, lost: followed.pid)
                    if case .pid(let successor) = resolution { return .successorPid(successor) }
                    // The followed process is known to be gone, so a failed
                    // walk still means Waiting, not "nothing changed".
                    if case .lookupFailed = resolution { return .waitingForName }
                    return resolution
                }
                return .pid(followed.pid)
            }
            return resolveByName(name, excluding: nil)
        case nil:
            return .noSelection
        }
    }

    private func resolveByName(_ name: String, excluding lost: pid_t?) -> Resolution {
        let pid: pid_t
        switch nameResolver(name) {
        case .unknown: return .lookupFailed
        case .notRunning: return .waitingForName
        case .found(let found): pid = found
        }
        guard pid != lost else { return .waitingForName }
        let identity = identityReader(pid)
        // A resolved pid whose listed name differs was replaced between the
        // enumeration and this read.
        if let identity, identity.name != name { return .waitingForName }
        logger.info("process-status: followed name=\(name, privacy: .public) resolved pid=\(pid, privacy: .public)")
        followed = FollowedProcess(pid: pid, identity: identity)
        return .pid(pid)
    }

    /// The followed process is gone (or was replaced under its pid): drop it
    /// and look for a successor at once rather than a tick later.
    private func reresolve(name: String, lost: pid_t) -> Resolution {
        cpuTracker.reset()
        followed = nil
        return resolveByName(name, excluding: lost)
    }

    /// One tick: resolve, sample, then deliver the whole state once — still
    /// one delivery when a loss samples its successor in the same tick.
    private func performSample() {
        switch resolveTarget() {
        case .sourceTabGone:
            logger.info("process-status: followed tab gone, tombstoning")
            enterStaleState(.exited)
            state.hasNoSelection = false
            samplingTask?.cancel()
            samplingTask = nil
        case .pinnedProcessReplaced:
            logger.info("process-status: pinned process is gone or its pid was reused, tombstoning")
            enterStaleState(.exited)
            state.hasNoSelection = false
            samplingTask?.cancel()
            samplingTask = nil
        case .noSelection:
            state.hasNoSelection = true
        case .waitingForName:
            state.hasNoSelection = false
            enterStaleState(.waiting)
        case .lookupFailed:
            // Keep the current state; `allPids` already logged the error.
            logger.debug("process-status: name lookup failed, keeping current state")
        case .pid(let pid):
            state.hasNoSelection = false
            sample(pid: pid)
        case .successorPid(let pid):
            state.hasNoSelection = false
            sample(pid: pid, canReresolve: false)
        }
        onSample?(state)
    }

    /// `canReresolve` bounds the loss handling to one extra enumeration per
    /// tick: the successor sampled in the same tick never re-enters it.
    private func sample(pid: pid_t, canReresolve: Bool = true) {
        switch coreMetricsProvider(pid) {
        case .success(let metrics):
            if state.runState == .unavailable {
                logger.info("process-status: pid=\(pid, privacy: .public) recovered from unavailable")
            }
            // Mode B's followed pid can change tick to tick (§2); the
            // enumerator name is re-read only when it does. The content
            // resets its disclosures on the same pid change.
            let pidChanged = state.snapshot?.pid != pid
            state.runState = .running
            lastUnavailableErrno = nil
            state.lastSampleAt = clock.now
            let identity = ProcessInspector.identity(pid: pid)
            let commandLine = try? ProcessInspector.commandLine(pid: pid).get()
            let name = identity.name ?? basename(of: identity.executablePath) ?? "pid \(pid)"
            let listedName = pidChanged ? identityReader(pid)?.name : state.snapshot?.listedName
            let processSample = ProcessSample(
                pid: pid,
                name: name,
                path: identity.executablePath,
                threadCount: metrics.threadCount,
                physFootprintBytes: metrics.physFootprintBytes,
                residentSizeBytes: metrics.residentBytes,
                cpuTicksUser: metrics.cpuTicksUser,
                cpuTicksSystem: metrics.cpuTicksSystem
            )
            state.snapshot = ProcessStatusPaneContent.Snapshot(
                pid: pid,
                name: name,
                listedName: listedName,
                executablePath: identity.executablePath,
                commandLine: commandLine,
                cpuPercent: cpuPercent(for: processSample),
                physFootprintBytes: metrics.physFootprintBytes,
                residentBytes: metrics.residentBytes,
                threadCount: metrics.threadCount,
                openFileCount: metrics.openFileCount,
                workingDirectory: workingDirectoryReader(pid)
            )
        case .failure(.processNotFound):
            // Deliberately does not touch `snapshot` — the last
            // successful sample (if any) stays put, and `lastSampleAt`
            // becomes the `lastSeenAt` that `.exited` displays (B5).
            cpuTracker.reset()
            if case .followingName(let name) = target {
                logger.info("process-status: followed name=\(name, privacy: .public) pid=\(pid, privacy: .public) exited, looking for a successor")
                followed = nil
                if canReresolve, case .pid(let successor) = reresolve(name: name, lost: pid) {
                    sample(pid: successor, canReresolve: false)
                } else {
                    enterStaleState(.waiting)
                }
                return
            }
            // #0507: a `.followingTab` target must not tombstone here.
            // `resolveTarget()` reads `tab.foregroundPID`
            // and `coreMetricsProvider(pid)` runs after it, so a foreground
            // command that finishes in that window yields `ESRCH` against a
            // Tab that is still very much alive. `Target.followingTab`'s own
            // rule is that only the Tab disappearing tombstones the pane —
            // which `performSample()`'s `.sourceTabGone` branch already
            // handles. Tombstoning here was permanent: `startSampling()`
            // refuses to restart from `.exited`, so hide/show could not
            // recover and no later command in that Tab was ever followed.
            // `.waiting` is the state Mode C already uses for "target known,
            // nothing live to sample right now," and the sampling `Task` is
            // left running so the next tick re-resolves.
            if case .followingTab = target {
                logger.info("process-status: followed tab's pid=\(pid, privacy: .public) exited, waiting for the next foreground process")
                enterStaleState(.waiting)
                return
            }
            logger.info("process-status: pid=\(pid, privacy: .public) exited")
            enterStaleState(.exited)
            samplingTask?.cancel()
            samplingTask = nil
        case .failure(.permissionDenied):
            // §1.6: identity sits behind a looser permission tier than
            // metrics — `proc_pidpath` can still resolve here even though
            // `coreMetrics` just failed. `proc_name` shares metrics'
            // tier, so the name falls back to the path's basename rather
            // than a second guess, and `commandLine` (`KERN_PROCARGS2`,
            // the same tier as metrics) is never populated in this branch.
            let pidChanged = state.snapshot?.pid != pid
            state.runState = .permissionDenied
            cpuTracker.reset()
            state.lastSampleAt = clock.now
            let identity = ProcessInspector.identity(pid: pid)
            state.snapshot = ProcessStatusPaneContent.Snapshot(
                pid: pid,
                name: identity.name ?? basename(of: identity.executablePath) ?? "pid \(pid)",
                listedName: pidChanged ? identityReader(pid)?.name : state.snapshot?.listedName,
                executablePath: identity.executablePath,
                commandLine: nil,
                cpuPercent: nil,
                physFootprintBytes: nil,
                residentBytes: nil,
                threadCount: nil,
                openFileCount: nil
            )
        case .failure(.unexpected(let code)):
            // #0356: an unrecognized errno is no longer log-only. It must
            // not leave `runState`/`snapshot` untouched — that was exactly
            // the bug (the chip kept claiming `.running` over a frozen
            // sample with no evidence sampling was still working). The
            // last-known `snapshot` is deliberately left in place (not
            // cleared), matching `.exited` above: "what it was," not a
            // blank space. `cpuTracker` is reset so a later recovery
            // doesn't delta CPU time across an arbitrarily long gap of
            // skipped samples. The periodic sampling `Task` is left
            // running (no `cancel()` here, unlike the `.processNotFound`
            // branch) so a transient errno self-heals to `.running` on its
            // own next successful tick.
            //
            // Logged at `.error` only on the transition into `.unavailable`
            // (or when a persistent failure's errno itself changes) —
            // every tick of an already-`.unavailable` pane hitting the same
            // errno logs at `.debug` instead, so a stuck pane doesn't spam
            // Console.app once per second for as long as it stays broken.
            if state.runState != .unavailable || lastUnavailableErrno != code {
                logger.error("process-status: pid=\(pid, privacy: .public) unavailable — unexpected errno=\(code, privacy: .public)")
            } else {
                logger.debug("process-status: pid=\(pid, privacy: .public) still unavailable — errno=\(code, privacy: .public)")
            }
            lastUnavailableErrno = code
            enterStaleState(.unavailable)
            cpuTracker.reset()
        }
    }

    /// `#0314` merge: delegates to the shared `ProcessCPUDeltaTracker`.
    /// `internal` (not `private`) deliberately — `ProcessStatusPaneContentTests`
    /// feeds synthetic `ProcessSample`s with different pids directly to prove
    /// the cross-pid reset (review round 1, B2) through this exact
    /// integration point, rather than only indirectly through mode B,
    /// which needs a Tab with a program in front.
    func cpuPercent(for sample: ProcessSample) -> Double? {
        cpuTracker.percentages(for: [sample], at: clock.now)[sample.pid]
    }

    private func enterStaleState(_ runState: ProcessStatusPaneContent.RunState) {
        state.runState = runState
        state.lastSeenAt = state.lastSampleAt
    }

    private func basename(of path: String?) -> String? {
        guard let path else { return nil }
        return (path as NSString).lastPathComponent
    }

    // Deliberately no `deinit` cleanup: release happens synchronously in
    // `stop()` (`docs/pane-view-lifecycle.md` §5, the #0289 lesson), and a
    // `@MainActor` class's `deinit` runs nonisolated here, so it couldn't touch
    // `samplingTask` anyway.
}

private extension ProcessInspector.ListedIdentity {
    func stamp(pid: pid_t) -> ProcessStamp {
        ProcessStamp(pid: pid, startSeconds: startSeconds, startMicroseconds: startMicroseconds)
    }
}
