// GitStatusSource.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GitStatusSource")

/// Where a Git Status Pane's state comes from. `GitStatusPaneContent`
/// publishes whatever its source delivers; the source owns the producing work.
///
/// Contract (the same shape as `SystemMetricsSource`):
/// - `start` is called once. It stores both callbacks. Unpaused, it starts
///   watching and delivers one state promptly; paused, it does no work and
///   holds no watcher until resumed.
/// - `setPaused(true)` releases all watching and periodic work, and a scan
///   already in flight is never delivered. `setPaused(false)` resumes with one
///   fresh scan. Both are idempotent.
/// - `refresh()` asks for one delivery now and returns after it has been
///   delivered, or at once when paused or stopped.
/// - `retarget(path:)` points the source at a new folder. Unpaused, it drops
///   the in-flight work and delivers a fresh state for the new path; paused,
///   it only records the path.
/// - `stop()` is final, synchronous and idempotent. Nothing is delivered after
///   it returns.
/// - `diff` is a request; failures come back as `.unavailable`.
/// - Every delivery is a main-actor call, never made from `body`, `onAppear`,
///   geometry or focus callbacks (`docs/swiftui-observation-rules.md`).
/// - The delivered type is Batty's own `GitStatusPaneState`; a remote source
///   maps wire types onto it.
/// - Deferred teardown is not part of the protocol: a source that defers a
///   subprocess reap also conforms to `DeferredTeardownWaiting`.
@MainActor
public protocol GitStatusSource: AnyObject {
    func start(
        path: String,
        paused: Bool,
        onState: @escaping @MainActor (GitStatusPaneState) -> Void,
        onRefreshing: @escaping @MainActor (Bool) -> Void
    )
    func setPaused(_ paused: Bool)
    func refresh() async
    func retarget(path: String)
    func stop()
    func diff(atPath path: String, entry: GitStatusFileEntry, staged: Bool) async -> GitDiffPeek
}

/// Watches and scans a folder on this Mac with a `GitStatusWatching` and a
/// `GitStatusScanning`. Pausing releases the watcher and debounce timer to
/// true zero, not merely pausing them; resuming re-acquires the watcher and
/// forces exactly one scan; `stop()` releases everything synchronously,
/// idempotently, before returning (`docs/pane-view-lifecycle.md` §6).
@MainActor
public final class LocalGitStatusSource: GitStatusSource {
    private let scanner: any GitStatusScanning
    private let watcherFactory: (String, @escaping @MainActor () -> Void) -> any GitStatusWatching
    /// Debounce window (`docs/design/git-status-view.md` §4: 400ms).
    /// Injectable so `GitStatusPaneContentTests` can exercise real
    /// debounce-coalescing behavior without a real 400ms wait per test.
    private let debounceNanoseconds: UInt64
    /// `#0428`/`#0430`: where the debounce (and any future deferred or
    /// periodic work this type starts) gets its notion of time, so a test
    /// can drive it explicitly instead of waiting on real time to pass
    /// (`AGENTS.md` "Asynchronous tests"). Defaults to the real clock, the
    /// same defaulted-real-value shape `scanner`/`watcherFactory` already
    /// use.
    private let clock: SchedulingClock

    private var path = ""
    private var onState: (@MainActor (GitStatusPaneState) -> Void)?
    private var onRefreshing: (@MainActor (Bool) -> Void)?
    private var isPaused = true
    private var isStopped = false
    private var watcher: (any GitStatusWatching)?
    private var debounceTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var isScanning = false
    private var pendingRescanRequested = false

    /// Testability hook only (`internal`, reached via `@testable import` in
    /// `BattyKitTests`) — counts every `handleScanResult` call, including
    /// ones the generation/phase guard below discards. Read alongside
    /// `onScanResultHandledForTesting` below: the count is what a test
    /// reads, the callback is what tells it *when* to read it.
    private(set) var handledScanResultCount = 0

    /// `#0430`: fired right at the top of `handleScanResult`, immediately
    /// after `handledScanResultCount` increments and before the
    /// generation/phase guard that can discard a stale result — the
    /// production-side half of the scan-handled completion signal
    /// (`docs/async-test-seams.md` §4's "callback / continuation" shape).
    /// Production exposes only the event itself; the bounded wait for a
    /// specific count lives entirely in `BattyKitTests` (a `ResumeOnce` +
    /// cancellable `DispatchWorkItem`, mirroring `ChildProcessReadiness`),
    /// not here — a production type has no business owning a `Task.sleep`
    /// hang-guard for a test's own timeout. `internal`, not `private`, so
    /// `GitStatusPaneContentTests` can install it via `@testable import`.
    /// `nil` in production (nothing ever sets it there): reading a `nil`
    /// callback changes no production behavior at all.
    var onScanResultHandledForTesting: ((Int) -> Void)?

    /// Bumped on every `activate`/`suspend` so a debounce/scan `Task`
    /// scheduled before a pause, resume or retarget can recognize it's stale
    /// and decline to act on a result nobody wants anymore.
    private var generation = 0

    public init(
        scanner: any GitStatusScanning = ProcessGitStatusScanner(),
        watcherFactory: @escaping (String, @escaping @MainActor () -> Void) -> any GitStatusWatching = { path, onEvent in
            FSEventsGitStatusWatcher(path: path, onEvent: onEvent)
        },
        debounceNanoseconds: UInt64 = 400_000_000,
        clock: SchedulingClock = SystemClock()
    ) {
        self.scanner = scanner
        self.watcherFactory = watcherFactory
        self.debounceNanoseconds = debounceNanoseconds
        self.clock = clock
    }

    public func start(
        path: String,
        paused: Bool,
        onState: @escaping @MainActor (GitStatusPaneState) -> Void,
        onRefreshing: @escaping @MainActor (Bool) -> Void
    ) {
        guard !isStopped else { return }
        self.path = path
        self.onState = onState
        self.onRefreshing = onRefreshing
        isPaused = paused
        if !paused {
            activate()
        }
    }

    public func setPaused(_ paused: Bool) {
        guard !isStopped, paused != isPaused else { return }
        isPaused = paused
        if paused {
            suspend(waitForInFlightScan: false)
        } else {
            activate()
        }
    }

    public func refresh() async {
        guard !isStopped, !isPaused else { return }
        requestScan()
        // Loops so a coalesced rescan that `handleScanResult` starts is
        // awaited too.
        while isScanning, let task = scanTask {
            await task.value
        }
    }

    public func retarget(path: String) {
        guard !isStopped else { return }
        suspend(waitForInFlightScan: false)
        self.path = path
        if !isPaused {
            activate()
        }
    }

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        suspend(waitForInFlightScan: true)
        onState = nil
        onRefreshing = nil
    }

    public func diff(atPath path: String, entry: GitStatusFileEntry, staged: Bool) async -> GitDiffPeek {
        guard let text = await scanner.diff(atPath: path, relativeFilePath: entry.path, staged: staged) else {
            return .unavailable(nil)
        }
        return .text(text, truncated: false)
    }

    // MARK: Activation / suspension

    private func activate() {
        generation += 1
        if watcher == nil {
            let acquired = watcherFactory(path) { [weak self] in
                self?.scheduleDebouncedRefresh()
            }
            acquired.start()
            watcher = acquired
        }
        requestScan()
    }

    private func suspend(waitForInFlightScan: Bool) {
        generation += 1
        watcher?.stop()
        watcher = nil
        debounceTask?.cancel()
        debounceTask = nil
        scanTask?.cancel()
        scanTask = nil
        pendingRescanRequested = false
        isScanning = false
        if waitForInFlightScan {
            scanner.terminateAndWaitBriefly()
        } else {
            scanner.terminateIfRunning()
        }
    }

    private func scheduleDebouncedRefresh() {
        guard !isPaused, !isStopped else { return }
        let requestGeneration = generation
        debounceTask?.cancel()
        let duration = Duration.nanoseconds(Int64(debounceNanoseconds))
        let clock = clock
        debounceTask = Task { [weak self] in
            await clock.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.requestScanIfCurrent(generation: requestGeneration)
        }
    }

    private func requestScanIfCurrent(generation requestGeneration: Int) {
        guard generation == self.generation else { return }
        requestScan()
    }

    private func requestScan() {
        guard !isPaused, !isStopped else { return }
        if isScanning {
            pendingRescanRequested = true
            return
        }
        isScanning = true
        onRefreshing?(true)
        let path = path
        let requestGeneration = generation
        scanTask = Task { [weak self] in
            let result = await self?.scanner.scan(atPath: path)
            self?.handleScanResult(result, generation: requestGeneration)
        }
    }

    private func handleScanResult(_ result: GitStatusScanResult?, generation resultGeneration: Int) {
        handledScanResultCount += 1
        onScanResultHandledForTesting?(handledScanResultCount)
        guard resultGeneration == generation, !isPaused, !isStopped else { return }
        isScanning = false
        onRefreshing?(false)
        guard let result else { return }

        switch result {
        case .notARepository:
            onState?(.notARepository(path: path))
        case .scanFailed(let message):
            onState?(.scanFailed(message))
        case .snapshot(let raw):
            let parsed = GitStatusPorcelainParser.parse(raw.statusOutput)
            let operationState: GitRepositoryOperationState
            switch raw.operationMarker {
            case .none: operationState = .none
            case .rebase: operationState = .rebase
            case .cherryPick: operationState = .cherryPick
            case .merge: operationState = .merge(conflictCount: parsed.conflicted.count)
            }
            let worktrees = GitWorktreeListParser.ordered(
                GitWorktreeListParser.parse(raw.worktreeListOutput ?? ""),
                currentPath: raw.repositoryToplevel
            )
            logger.info("scan: worktrees=\(worktrees.count, privacy: .public) current=\(worktrees.first(where: \.isCurrent)?.path ?? "none", privacy: .private)")
            let snapshot = GitStatusSnapshot(
                repoName: (raw.repositoryToplevel as NSString).lastPathComponent,
                repositoryToplevel: raw.repositoryToplevel,
                branch: parsed.branch,
                detachedSHA: parsed.isDetached ? String((parsed.oid ?? "").prefix(7)) : nil,
                ahead: parsed.ahead,
                behind: parsed.behind,
                hasUpstream: parsed.hasUpstream,
                stashCount: parsed.stashCount,
                submoduleParentName: raw.submoduleParentName,
                isWorktree: raw.isWorktree,
                operationState: operationState,
                conflicted: parsed.conflicted,
                staged: parsed.staged,
                unstaged: parsed.unstaged,
                untracked: parsed.untracked,
                worktrees: worktrees
            )
            onState?(.snapshot(snapshot))
        }

        if pendingRescanRequested {
            pendingRescanRequested = false
            requestScan()
        }
    }

    // MARK: - Test support

    /// Test-only (`internal`, via `@testable import`): true only when
    /// nothing is currently scheduled or acquired — no watcher, no pending
    /// debounce `Task`, no in-flight scan `Task`. A synchronous, structural
    /// "did this call kick anything off" check, meant to be asserted
    /// immediately after a call expected to be a total no-op.
    ///
    /// Only meaningful when nothing has run yet (fresh content) or
    /// everything was already released (`suspend()` nils all three): once a
    /// scan has ever completed, `scanTask` holds a finished-but-non-nil
    /// `Task` forever (nothing nils it back to `nil` on success — only a
    /// fresh `suspend()` does), so this reads `true` regardless of a
    /// no-op's correctness in that case. `generationForTesting` below is
    /// the check that still works then.
    ///
    /// **Scope limit (round 1/2/3 review):** this — and
    /// `generationForTesting` — only catch a regression whose extra work is
    /// *assigned to one of this type's own tracked properties* (`watcher`,
    /// `debounceTask`, `scanTask`), synchronously, at the point the
    /// property is set — regardless of whether the `Task`'s body has
    /// actually started running yet. A companion `clock.pendingCount == 0`
    /// check some tests also make is narrower still, not a superset of
    /// this one: `TestClock` only registers a sleeper once a `Task`'s body
    /// actually reaches `await clock.sleep(for:)`, so a `Task` that hasn't
    /// been scheduled to run yet — tracked or not — has registered nothing
    /// yet, and `pendingCount == 0` can't distinguish "correctly did
    /// nothing" from "scheduled something that hasn't started." A raw,
    /// untracked `Task { self.activate() }` — assigned to none of
    /// `watcher`/`debounceTask`/`scanTask` — bypasses every seam entirely
    /// and cannot be observed without waiting on real time, which
    /// `AGENTS.md` forbids; that gap is accepted, not closed regardless of
    /// whether it happens to route through `clock`. See `issues/0430.md`'s
    /// round 2 notes for the mutation this issue's tests actually exercise
    /// instead.
    var hasNoScheduledOrAcquiredWorkForTesting: Bool {
        watcher == nil && debounceTask == nil && scanTask == nil
    }

    /// Test-only (`internal`, via `@testable import`): whether a debounce
    /// `Task` is currently pending, checked independently of `watcher`/
    /// `scanTask` — a legitimate prior scan leaves `scanTask` non-nil
    /// forever (see `hasNoScheduledOrAcquiredWorkForTesting`'s own doc
    /// comment), which makes that combined check useless for a test that
    /// needs to confirm *no new debounce* was scheduled by a later,
    /// expected-no-op call (round 2 review, B7:
    /// `redundantShowDoesNotDoubleAcquireOrDoubleRefresh`).
    var hasPendingDebounceForTesting: Bool {
        debounceTask != nil
    }

    /// Test-only (`internal`, via `@testable import`): the current
    /// activation generation, bumped by every `activate()`/`suspend()`/
    /// `retarget(path:)` call. Lets a test pin that a call expected to
    /// be a no-op (a redundant `setVisible(true)`) truly didn't
    /// re-activate, synchronously — even once a prior scan has already
    /// left `scanTask` non-nil, which is what makes
    /// `hasNoScheduledOrAcquiredWorkForTesting` alone insufficient there.
    var generationForTesting: Int { generation }

    // Deliberately no `deinit` cleanup: release happens synchronously in
    // `stop()` (`docs/pane-view-lifecycle.md` §5, the #0289 lesson), and a
    // `@MainActor` class's `deinit` runs nonisolated here, so it couldn't touch
    // `watcher`/`scanTask` anyway.
}

/// `stop()`'s SIGTERM is synchronous, but the bounded wait for it to take
/// effect (and the SIGKILL escalation if it doesn't) is deferred to a
/// background task (`ProcessGitStatusScanner`'s reap, #0422), so `stop()`
/// returning is not, by itself, proof that wait has finished. That's fine for
/// every ordinary caller, the whole point is not blocking them on it, except
/// quitting the app, where the process can exit before a detached task ever
/// runs; see `DeferredTeardownWaiting`'s doc comment.
extension LocalGitStatusSource: DeferredTeardownWaiting {
    func waitForDeferredTeardown() {
        scanner.waitForPendingTeardownSynchronously()
    }
}
