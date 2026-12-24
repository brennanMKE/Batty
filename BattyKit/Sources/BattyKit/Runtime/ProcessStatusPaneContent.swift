// ProcessStatusPaneContent.swift

import Foundation
import Observation

/// Model-owned `PaneContentLifecycle` conformer for a `.processStatus`
/// Pane (`#0305`), hung off `PaneRuntime` the way `TabRuntime.terminal`
/// hangs off `TabRuntime` (`docs/design/process-status-view.md` §0) so
/// `WindowRuntime.closePane`/`hidePane`/`showPane` can drive its lifecycle
/// directly rather than relying on SwiftUI view teardown
/// (`docs/pane-view-lifecycle.md` §5).
///
/// Publishes what an injected `ProcessStatusSource` delivers
/// (`LocalProcessStatusSource`, this Mac's process table, by default). The
/// source resolves the target and samples it; this type owns the target the
/// user chose, the on-demand disclosures and the lifecycle. With a `server`,
/// a `RemoteProcessStatusSource` feeds it and `remoteStatus` reports the
/// connection.
@Observable
public final class ProcessStatusPaneContent: PaneContentLifecycle, RemoteViewStatusReporting {
    /// Which process this pane tracks (`docs/design/process-status-view.md`
    /// §2). Chosen at creation and changed only via ``retarget(to:)`` —
    /// never an implicit rebind.
    public enum Target: Equatable, Sendable {
        /// A literal pid, frozen for the pane's life. Tombstones on exit
        /// (`ESRCH`); never guesses a successor.
        case pinned(pid_t)
        /// Re-resolved every tick from the named Tab's `foregroundPID`.
        /// Tombstones only when the Tab itself disappears (the lookup
        /// misses), not when a single command within it exits.
        case followingTab(UUID)
        /// Mode C. The exact `ProcessInspector.RunningProcess.name` the
        /// picker showed (`bsdName`, at most 31 characters). Resolves to the
        /// first same-uid process with that name under
        /// `RunningProcess.listOrder`, and re-resolves each time the one
        /// being shown exits, for the Pane's life. Never tombstones.
        case followingName(String)
    }

    /// What the view renders for the current tick. Each case is a real
    /// kernel signal (`ESRCH`/`EPERM`/a tab-lookup miss), not an inferred
    /// guess (`docs/design/process-status-view.md` §1.4).
    ///
    /// `.exited` carries no timestamp of its own (review round 1, B5) —
    /// the design specifies showing "the timestamp of the last successful
    /// sample," which is `lastSeenAt`, not the instant this
    /// process detected the exit. The two can differ by up to one refresh
    /// interval, and for a pid that was already dead the very first time
    /// it was sampled, there is no successful sample to date at all.
    /// Carrying `Date()` here (as an earlier draft did) asserted a fact
    /// (`"Process exited at <time>"`) this type never actually observed.
    ///
    /// `.unavailable` (#0356) is the third real kernel signal
    /// `ProcessInspector.SampleFailure` can hand back —
    /// `.unexpected(errno:)`, an errno the design's spike never
    /// encountered and so never assigned a first-class state to. Flipped
    /// on the very first such failure, exactly like `.exited`/
    /// `.permissionDenied` above: the periodic sampling `Task` keeps
    /// retrying every tick regardless (nothing here cancels it — same as
    /// `.permissionDenied`), so a transient errno self-heals back to
    /// `.running` on the next successful sample, and a persistent one
    /// stays visibly `.unavailable` rather than freezing under a chip that
    /// keeps claiming `.running` over data that stopped moving.
    public enum RunState: Equatable, Sendable {
        case running
        case exited
        case permissionDenied
        case unavailable
        /// Mode C only: no process currently matches the followed name. Not
        /// an error; the sampling loop keeps running and re-enumerates each
        /// tick, and the last `snapshot` is kept.
        case waiting
    }

    /// One tick's worth of core metrics plus the identity fields
    /// (resolved alongside them, refreshed only when they change) —
    /// bundled together because the view renders them as one header/
    /// metrics unit regardless of which changed most recently.
    public struct Snapshot: Equatable, Sendable {
        public var pid: pid_t
        public var name: String
        /// The enumerator's `bsdName` for `pid`, read when the pid changes.
        /// Differs from `name` (`proc_name`), and survives `.exited` so
        /// follow-by-name stays offerable after the process is gone.
        public var listedName: String?
        public var executablePath: String?
        public var commandLine: String?
        public var cpuPercent: Double?
        public var physFootprintBytes: UInt64?
        public var residentBytes: UInt64?
        public var threadCount: Int?
        public var openFileCount: Int?
        /// A server cut `commandLine` at its limit.
        public var commandLineTruncated = false
        /// What `physFootprintBytes` measures; a server may send another figure.
        public var memoryMetric: MemoryMetric = .physFootprint
        /// The process's working directory, read with each sample; nil when
        /// unknown or unreadable.
        public var workingDirectory: String? = nil
    }

    public enum MemoryMetric: Equatable, Sendable {
        case physFootprint
        /// Linux proportional set size.
        case pss
        case rss
        /// A figure this build doesn't know, by the server's name for it.
        case other(String)
    }


    /// What an on-demand disclosure section (`openFilesState`/
    /// `childProcessesState`) has to show. `#0357`: collapsing "never
    /// asked," "asked, kernel refused," and "asked, here is the real
    /// (possibly empty) answer" into a plain array via `?? []` is exactly
    /// the honesty bug that issue fixed — a value this type never actually
    /// measured must never render as a measured `0`. Not `Sendable`
    /// (unlike this file's other nested types): `OpenFileDescriptor`/
    /// `ChildProcess`'s `Equatable` conformances are synthesized under this
    /// package's `MainActor` default isolation, and the compiler will not
    /// let an isolated conformance satisfy a `Sendable`-constrained generic
    /// parameter — moot anyway, since this state only ever lives on the
    /// `@MainActor`-isolated `ProcessStatusPaneContent`.
    public enum DisclosureContent<Value: Equatable>: Equatable {
        /// Never requested — the collapsed `DisclosureGroup` hasn't been
        /// expanded yet since this pid was last (re)targeted.
        case notLoaded
        /// Requested, and the underlying `ProcessInspector` call returned
        /// `nil` — the pid is gone (`ESRCH`) or unreadable (`EPERM`), not a
        /// genuine empty result.
        case unavailable
        /// Requested, and this is the real answer — `loaded([])` is a
        /// legitimate "none" distinct from `.unavailable`.
        case loaded(Value)
    }

    public private(set) var target: Target?
    public private(set) var runState: RunState = .running
    /// The latest sample — kept, untouched, when `runState` moves to
    /// `.exited` or `.unavailable` (#0356), so the view can show "what it
    /// was," not a blank space (design §3.5's tombstone banner; #0356's
    /// unavailable banner reuses the same shape). `.exited`'s displayed
    /// time (`lastSeenAt`) is therefore the real
    /// last-successful-sample instant, never a fabricated one (review
    /// round 1, B5). **`.permissionDenied` is different**: the local
    /// source's permission-denied branch *replaces* `snapshot` with a freshly-resolved,
    /// identity-only `Snapshot` (all metrics `nil`) rather than leaving
    /// the prior one in place.
    public private(set) var snapshot: Snapshot?
    /// When the latest successful (or permission-denied) sample was taken.
    /// Written every tick, so unobserved; `lastSeenAt` is the observed copy
    /// the stale-state banners read. Kept out of `Snapshot` so an idle
    /// tick's equal `Snapshot` write does not notify.
    @ObservationIgnored private(set) var lastSampleAt: Date?
    /// `lastSampleAt` as of the most recent entry into `.exited`,
    /// `.waiting` or `.unavailable` — the "last seen" time their banners
    /// show. Repeated stale ticks write the same value, which does not
    /// notify.
    public private(set) var lastSeenAt: Date?
    /// `true` when no target resolves at all — no pinned pid, no
    /// followable terminal Tab (§2's "No process selected" state).
    /// Distinct from `runState`, which describes a *resolved* target's
    /// condition.
    public private(set) var hasNoSelection: Bool
    /// The Open Files disclosure's content (`#0357`). `.notLoaded` until
    /// ``loadOpenFiles()`` runs at least once for the currently-sampled
    /// pid; reset to `.notLoaded` on ``retarget(to:)`` and whenever a
    /// successful sample reports a different pid than the previous one
    /// (mode B's followed pid can change tick to tick — a cached listing
    /// from the *previous* foreground process must not be shown as if it
    /// belonged to the current one).
    public private(set) var openFilesState: DisclosureContent<[ProcessInspector.OpenFileDescriptor]> = .notLoaded
    /// The Child Processes disclosure's content (`#0357`) — same reset
    /// rules as ``openFilesState``.
    public private(set) var childProcessesState: DisclosureContent<[ProcessInspector.ChildProcess]> = .notLoaded
    /// How many open files a server left out of ``openFilesState``'s list.
    /// Always 0 for this Mac. Reset with the state.
    public private(set) var openFilesMoreCount = 0
    /// Same as ``openFilesMoreCount``, for ``childProcessesState``.
    public private(set) var childProcessesMoreCount = 0
    /// The server this Pane reads; nil for this Mac.
    public let server: RemoteServerRef?
    /// Nil for this Mac. Written from the source's start and retarget and
    /// from gateway events, never from view code. Recorded while hidden too.
    public private(set) var remoteStatus: RemoteViewStatus?
    /// Whether the Open Files `DisclosureGroup` is expanded. Owned here,
    /// not by the view's `@State` (review round 1, B1): the view binds to
    /// this directly, so `receive` can see it. When a delivered sample
    /// changes the pid — including the fresh sample a running source
    /// delivers immediately inside ``retarget(to:)`` —
    /// `refreshDisclosuresForNewPid()` resets ``openFilesState`` to
    /// `.notLoaded` and, if this is still `true`, reloads it right there
    /// instead of leaving the `DisclosureGroup`'s body stuck on "Loading…"
    /// until the user happens to collapse and re-expand it — an
    /// `onChange(of:)` on a view-local `@State` bool only fires on a flip,
    /// which a pid change underneath an already-expanded section never
    /// produces.
    public private(set) var isOpenFilesExpanded = false
    /// Same ownership rule as ``isOpenFilesExpanded``.
    public private(set) var isChildrenExpanded = false

    public var lifecyclePhase: PaneLifecyclePhase { controller.phase }

    private let controller = PaneLifecycleController()
    /// Sampling cadence (design: 1 second), passed to the source as a
    /// request. Injectable so tests can exercise the periodic-resume/
    /// periodic-suspend behavior without a real 1s wait per test.
    private let samplingInterval: Duration
    @ObservationIgnored private let source: any ProcessStatusSource

    @ObservationIgnored var followedPid: pid_t? { source.followedPid }
    /// A `.pinned` target's identity, as the source recorded it. Read when a
    /// layout is captured.
    @ObservationIgnored public var pinnedIdentity: ProcessInspector.ListedIdentity? { source.pinnedIdentity }
    /// A server `.pinned` target's process. Read when a layout is captured.
    @ObservationIgnored var remotePinnedProcess: RemotePinnedProcess? { (source as? RemoteProcessStatusSource)?.pinnedProcess }

    public typealias RestoredPin = LocalProcessStatusSource.RestoredPin

    private var localSource: LocalProcessStatusSource? { source as? LocalProcessStatusSource }

    /// Testability hook only (`internal`, reached via `@testable import`
    /// in `BattyKitTests`) — lets a test assert the local source's sampling
    /// `Task` is actually gone after hide/teardown, not merely that
    /// observable state stopped changing. `false` for any other source.
    var isSamplingTaskAlive: Bool { localSource?.isSamplingTaskAlive ?? false }

    /// Testability hook only (`internal`) — every test that cares about the
    /// periodic sampler's cadence injects its own value (short to observe a
    /// tick quickly, or far longer than the test can run to guarantee no
    /// tick lands during it), rather than exercising the production
    /// `.seconds(1)` default timing-wise. `ProcessStatusPaneContentTests`
    /// reads this once, on a default-initialized instance, to catch a
    /// regression to the default argument instantly rather than relying on
    /// any real wait to notice.
    var samplingIntervalForTesting: Duration { samplingInterval }

    /// Testability hook only (`internal`) — forces one sample of the local
    /// source synchronously, so a test can control exactly when a sample
    /// happens (e.g. immediately after a real busy-loop or a real spawned
    /// process's exit) instead of waiting on the 1s timer or going through
    /// `setVisible`, which resets the CPU baseline.
    func sampleNowForTesting() {
        localSource?.sampleNowForTesting()
    }

    /// Testability hook only (`internal`) — the local source's CPU% delta
    /// for a synthetic `ProcessSample` (`LocalProcessStatusSource.cpuPercent(for:)`).
    func cpuPercent(for sample: ProcessSample) -> Double? {
        localSource?.cpuPercent(for: sample)
    }

    public init(target: Target?, samplingInterval: Duration = .seconds(1), source: any ProcessStatusSource,
                server: RemoteServerRef? = nil) {
        self.target = target
        self.hasNoSelection = target == nil
        self.samplingInterval = samplingInterval
        self.source = source
        self.server = server
        if let remote = source as? RemoteProcessStatusSource {
            remote.onStatus = { [weak self] status in self?.receive(status: status) }
        }
        // Started here, paused, rather than in `setUp`: a source can deliver
        // before `setUp` (`sampleNowForTesting()`), and starting paused does
        // no work.
        source.start(target: target, interval: samplingInterval, paused: true, onSample: { [weak self] sample in
            self?.receive(sample)
        })
    }

    /// A Pane that follows `target` on `server`: a pid or name there, or the
    /// remote terminal of a Tab `tabLookup` finds.
    public convenience init(
        server: RemoteServerRef,
        target: Target?,
        tabLookup: @escaping (UUID) -> TabRuntime?,
        restoredPin: RemotePinnedProcess? = nil,
        samplingInterval: Duration = .seconds(1),
        data: any RemoteDataSubscribing = GatewayRemoteData.shared
    ) {
        self.init(
            target: target,
            samplingInterval: samplingInterval,
            source: RemoteProcessStatusSource(server: server, remoteTab: { tabLookup($0)?.remote },
                                              restoredPin: restoredPin, data: data),
            server: server
        )
    }

    /// `tabLookup` has no default: resolving a `.followingTab` target —
    /// including one chosen later through ``retarget(to:)``, which reuses
    /// this same closure rather than taking a fresh one — depends entirely
    /// on it. A nil-returning lookup tombstones every such target as
    /// `.sourceTabGone`, so every caller must supply a real one, even a
    /// target that will never invoke it (`.pinned`/`nil`).
    ///
    /// `restoredPin`, with a `.pinned` target, says the pin was kept from
    /// before Batty quit (see `LocalProcessStatusSource.init`).
    public convenience init(
        target: Target?,
        restoredPin: RestoredPin? = nil,
        tabLookup: @escaping (UUID) -> TabRuntime?,
        samplingInterval: Duration = .seconds(1),
        coreMetricsProvider: @escaping @MainActor (pid_t) -> Result<ProcessInspector.CoreMetrics, ProcessInspector.SampleFailure> = ProcessInspector.coreMetrics,
        clock: SchedulingClock = SystemClock(),
        nameResolver: @escaping @MainActor (String) -> ProcessInspector.NameLookup = ProcessInspector.firstSameUserProcess(named:),
        identityReader: @escaping @MainActor (pid_t) -> ProcessInspector.ListedIdentity? = ProcessInspector.listedIdentity(pid:),
        workingDirectoryReader: @escaping @MainActor (pid_t) -> String? = ProcessInspector.workingDirectory(pid:),
        processTable: any ProcessTableReading = SystemProcessTable()
    ) {
        self.init(
            target: target,
            samplingInterval: samplingInterval,
            source: LocalProcessStatusSource(
                restoredPin: restoredPin,
                tabLookup: tabLookup,
                coreMetricsProvider: coreMetricsProvider,
                clock: clock,
                nameResolver: nameResolver,
                identityReader: identityReader,
                workingDirectoryReader: workingDirectoryReader,
                processTable: processTable
            )
        )
    }

    // MARK: - PaneContentLifecycle

    public func setUp(visible: Bool) {
        let result = controller.apply(.setUp(visible: visible))
        guard case .applied(_, .active) = result else { return }
        source.setPaused(false)
    }

    public func setVisible(_ visible: Bool) {
        let result = controller.apply(visible ? .show : .hide)
        switch result {
        case .applied(_, .active):
            source.setPaused(false)
        case .applied(_, .suspended):
            source.setPaused(true)
        default:
            break
        }
    }

    public func tearDown() {
        let result = controller.apply(.tearDown)
        guard case .applied = result else { return }
        openFilesLoad?.cancel()
        childProcessesLoad?.cancel()
        source.stop()
    }

    /// *Reveal Executable in Finder* applies: the path is on this Mac.
    public var canRevealExecutable: Bool { server == nil && snapshot?.executablePath != nil }

    /// *Reveal in Finder* on the *Folder* row applies: the folder is on this Mac.
    public var canRevealFolder: Bool { server == nil && snapshot?.workingDirectory != nil }

    /// The *Folder* row's text: `home` abbreviated to `~` on this Mac only,
    /// since a server's home is not this Mac's.
    public static func displayedFolder(_ path: String, isThisMac: Bool, home: String = NSHomeDirectory()) -> String {
        guard isThisMac, !home.isEmpty else { return path }
        if path == home { return "~" }
        let prefix = home.hasSuffix("/") ? home : home + "/"
        guard path.hasPrefix(prefix) else { return path }
        return "~/" + path.dropFirst(prefix.count)
    }

    /// The terminal Panes a Process Status Pane reading `server` can follow:
    /// every terminal Pane for this Mac, and only those whose active Tab is a
    /// terminal on that server otherwise.
    public static func followableTerminalPanes(_ panes: [PaneRuntime], server: RemoteServerRef?) -> [PaneRuntime] {
        let terminals = panes.filter { $0.kind == .terminal }
        guard let server else { return terminals }
        return terminals.filter { $0.activeTab?.remote?.server.pin == server.pin }
    }

    // MARK: - Delivery

    private func receive(status: RemoteViewStatus) {
        guard controller.phase != .tornDown, status != remoteStatus else { return }
        remoteStatus = status
    }

    /// Publishes one delivered sample. Equal values don't notify, so an idle
    /// tick stays silent. A pid change in the delivered snapshot resets (and,
    /// if expanded, reloads) the disclosures, which were loaded for the
    /// previous pid.
    private func receive(_ sample: ProcessStatusSample) {
        guard controller.phase != .tornDown else { return }
        let pidChanged = sample.snapshot != nil && sample.snapshot?.pid != snapshot?.pid
        hasNoSelection = sample.hasNoSelection
        runState = sample.runState
        lastSampleAt = sample.lastSampleAt
        lastSeenAt = sample.lastSeenAt
        snapshot = sample.snapshot
        if pidChanged {
            refreshDisclosuresForNewPid()
        }
    }

    // MARK: - Retargeting (§2's "Choose Process…")

    /// Resets the published state and hands the new target to the source,
    /// which re-runs identity resolution against it — the same "one-time
    /// resolution, explicit re-trigger" shape `docs/design/git-status-view.md`
    /// uses for its own retarget action. A running source delivers the new
    /// target's first sample from inside this call.
    ///
    /// `seedPid` applies to `.followingName` only: when that pid is alive and
    /// listed under the followed name, it is followed first, ahead of the
    /// enumerator's first match.
    public func retarget(to newTarget: Target?, seedPid: pid_t? = nil) {
        resetForRetarget(newTarget)
        source.retarget(newTarget, seedPid: seedPid)
    }

    private func resetForRetarget(_ newTarget: Target?) {
        target = newTarget
        hasNoSelection = newTarget == nil
        runState = .running
        snapshot = nil
        lastSampleAt = nil
        lastSeenAt = nil
        // Reset directly, not via `refreshDisclosuresForNewPid()` — there is
        // no `snapshot` yet to reload against (it was just cleared above),
        // so an immediate reload attempt here would read `.unavailable`
        // from `loadOpenFiles()`'s own nil-pid guard. The real reload (if a
        // section is expanded) happens once the source delivers a fresh
        // snapshot and `receive` sees the pid change. These writes come
        // before the source call so that delivery compares against `nil`.
        // A load still in flight for the old pid is dropped when it answers,
        // because `snapshot?.pid` no longer matches.
        openFilesState = .notLoaded
        childProcessesState = .notLoaded
        openFilesMoreCount = 0
        childProcessesMoreCount = 0
    }

    /// Leaves mode C: pins the currently resolved pid, or clears the target
    /// when none is resolved. No-op for any other target.
    public func stopFollowingName() {
        guard case .followingName = target else { return }
        retarget(to: followedPid.map { .pinned($0) })
    }

    /// §3.4's "Watch this instead" affordance on a child-process row —
    /// pivots straight to mode A pinned on that child. The source checks the
    /// pid still names the listed child, so a reused pid ends as exited.
    public func watchInstead(child: ProcessInspector.ChildProcess) {
        let newTarget = Target.pinned(child.id)
        resetForRetarget(newTarget)
        source.pin(child: child)
    }

    /// Pins a row of the "Pick a Running Process…" list. On a server, a pid
    /// that names another process by now, or later, ends as exited.
    public func pin(process: ProcessInspector.RunningProcess) {
        resetForRetarget(.pinned(process.id))
        source.pin(process: process)
    }

    // MARK: - On-demand disclosures (§1.7/§3.4 — never per-tick)

    /// The view binds its `DisclosureGroup(isExpanded:)` directly to
    /// ``isOpenFilesExpanded`` through this setter (review round 1, B1) —
    /// an event-origin write (the user's own disclosure toggle), the
    /// routine case `docs/swiftui-observation-rules.md` describes — rather
    /// than owning a local `@State` bool the model can't see. Owning the
    /// flag here is what lets ``refreshDisclosuresForNewPid()`` reload an
    /// already-expanded section the instant the underlying pid changes,
    /// instead of only on the next manual collapse/re-expand.
    public func setOpenFilesExpanded(_ expanded: Bool) {
        guard isOpenFilesExpanded != expanded else { return }
        isOpenFilesExpanded = expanded
        guard expanded else { return }
        startOpenFilesLoad()
    }

    /// Same shape as ``setOpenFilesExpanded(_:)``.
    public func setChildProcessesExpanded(_ expanded: Bool) {
        guard isChildrenExpanded != expanded else { return }
        isChildrenExpanded = expanded
        guard expanded else { return }
        startChildProcessesLoad()
    }

    /// The load started by the last expansion or pid change; tests await it.
    @ObservationIgnored private(set) var openFilesLoad: Task<Void, Never>?
    @ObservationIgnored private(set) var childProcessesLoad: Task<Void, Never>?

    private func startOpenFilesLoad() {
        openFilesLoad = Task { [weak self] in await self?.loadOpenFiles() }
    }

    private func startChildProcessesLoad() {
        childProcessesLoad = Task { [weak self] in await self?.loadChildProcesses() }
    }

    /// `#0357`: a `nil` answer from the source (a dead or unreadable pid)
    /// becomes `.unavailable`, never a silently-masked empty array. The
    /// answer is published only if the content still shows the pid it asked
    /// about and hasn't been torn down; otherwise it is dropped, so a slow
    /// read never lands on a newer pid. Started from
    /// ``setOpenFilesExpanded(_:)`` (a user event) and from
    /// ``refreshDisclosuresForNewPid()`` (a source delivery) — never from
    /// `body`/layout. The write happens when the awaited read completes.
    public func loadOpenFiles() async {
        guard let pid = snapshot?.pid else {
            openFilesState = .unavailable
            return
        }
        let listing = await source.openFileListing(pid: pid)
        guard controller.phase != .tornDown, snapshot?.pid == pid else { return }
        openFilesState = listing.map { .loaded($0.items) } ?? .unavailable
        openFilesMoreCount = listing?.moreCount ?? 0
    }

    /// Same shape as ``loadOpenFiles()``. The local source's
    /// `children(ofPid:)` is a whole-system scan, not a call gated on the
    /// target pid's own permissions (§1.3), so it fails only when the
    /// process-table walk itself fails; that and "no pid to scan for" are
    /// the `.unavailable` cases here.
    public func loadChildProcesses() async {
        guard let pid = snapshot?.pid else {
            childProcessesState = .unavailable
            return
        }
        let listing = await source.childListing(pid: pid)
        guard controller.phase != .tornDown, snapshot?.pid == pid else { return }
        childProcessesState = listing.map { .loaded($0.items) } ?? .unavailable
        childProcessesMoreCount = listing?.moreCount ?? 0
    }

    /// The "Pick a Running Process…" list, read through the source once per
    /// open. Writes no state.
    public func runningProcesses() async -> [ProcessInspector.RunningProcess]? {
        await source.runningProcesses()
    }

    /// Resets both disclosure sections for a pid that just replaced a
    /// different one under an already-updated `snapshot` (review round 1,
    /// B1) — called only from `receive`, after `snapshot` already reflects
    /// the new pid. The reset is synchronous, so the previous pid's list is
    /// gone at once. If a section is currently expanded, starts its reload
    /// for the new pid instead of leaving its `DisclosureGroup` body stuck on
    /// "Loading…" until the user collapses and re-expands it —
    /// `onChange(of:)` on a plain bool only fires on a flip, which a pid
    /// change underneath an already-expanded section never produces.
    /// Delivery-origin, not a `body`/layout write
    /// (`docs/swiftui-observation-rules.md`); the load's `Task` carries a
    /// real async read, and its answer is dropped if the pid changes again.
    private func refreshDisclosuresForNewPid() {
        openFilesState = .notLoaded
        childProcessesState = .notLoaded
        openFilesMoreCount = 0
        childProcessesMoreCount = 0
        if isOpenFilesExpanded {
            startOpenFilesLoad()
        }
        if isChildrenExpanded {
            startChildProcessesLoad()
        }
    }
}
