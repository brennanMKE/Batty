// GitStatusPaneContent.swift

import BattyServe
import BelfryProtocol
import CoreServices
import Darwin
import Foundation
import Observation
import os
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GitStatusPaneContent")

// MARK: - Injectable seams

/// Watches the folders of one `GitWatchPlan` and reports the changes its
/// filter lets through, at most once per coalesced burst. Production
/// conformer: `GitRepositoryWatcher`. A test double (in `BattyKitTests`)
/// records the calls without touching the filesystem.
public protocol GitStatusWatching: AnyObject, Sendable {
    nonisolated func start()
    nonisolated func stop()
    /// The same folders, with another branch or upstream. Also allowed before
    /// `start`.
    nonisolated func update(filter: GitWatchFilter)
}

/// Makes the watcher for a plan. The event number is from before the scan the
/// plan came from; the watcher reports every change since then.
public typealias GitStatusWatcherFactory = @MainActor (
    GitWatchPlan, FSEventStreamEventId, @escaping @MainActor (GitWatchEvent) -> Void
) -> any GitStatusWatching

/// The result of one scan: either the resolved path is not a git
/// repository, a raw scan the caller composes (with
/// `GitStatusPorcelainParser`) into a `GitStatusSnapshot`, or the scan ran
/// but its output could not be trusted (review round 1, B1 — `git status`'s
/// stdout was not decodable as UTF-8). The last case exists specifically so
/// that failure surfaces as a visible, distinct state rather than silently
/// falling back to an empty string and reporting a clean working tree for a
/// repository that is not actually clean.
public nonisolated enum GitStatusScanResult: Sendable, Equatable {
    case notARepository
    case snapshot(GitStatusRawScan)
    case scanFailed(String)
}

/// Everything one scan produces before parsing: the porcelain stdout, plus
/// the cheap one-time-shaped `rev-parse`/marker-file facts
/// (`docs/design/git-status-view.md` §1, §4). Re-derived on every scan
/// rather than cached after the first success — a deliberate simplification
/// from the design's "run once at setup" optimization; see this issue's
/// `## Gotchas` for why that's an acceptable trade (these are cheap
/// `rev-parse` calls and `FileManager` existence checks, not `git status`
/// itself, so the extra cost per refresh is negligible).
public nonisolated struct GitStatusRawScan: Sendable, Equatable {
    public var statusOutput: String
    public var operationMarker: GitOperationMarker
    public var submoduleParentName: String?
    public var isWorktree: Bool
    /// The repository's working-tree root, from `git rev-parse
    /// --show-toplevel` (review round 3, R1). `git status --porcelain=v2`
    /// always reports paths relative to this directory, regardless of
    /// what `-C` was given — a fact the pre-round-3 code missed entirely,
    /// treating the resolved (possibly-subdirectory) `directoryPath` as
    /// the base for every porcelain path it read back. This field is the
    /// correct base for `diff(atPath:)` and for building an absolute file
    /// URL from a `GitStatusFileEntry.path`; `repoName` is derived from
    /// its last path component, not `directoryPath`'s.
    public var repositoryToplevel: String
    /// Raw stdout of `git worktree list --porcelain -z`; `nil` when that call
    /// failed, which never fails the scan.
    public var worktreeListOutput: String?
    /// The folders to watch, as real paths.
    public var watchPlan: GitWatchPlan

    /// Without a `watchPlan`, that of a plain checkout at `repositoryToplevel`.
    public init(statusOutput: String, operationMarker: GitOperationMarker, submoduleParentName: String?, isWorktree: Bool, repositoryToplevel: String, worktreeListOutput: String? = nil, watchPlan: GitWatchPlan? = nil) {
        self.statusOutput = statusOutput
        self.operationMarker = operationMarker
        self.submoduleParentName = submoduleParentName
        self.isWorktree = isWorktree
        self.repositoryToplevel = repositoryToplevel
        self.worktreeListOutput = worktreeListOutput
        let gitFolder = repositoryToplevel + "/.git"
        self.watchPlan = watchPlan ?? .repository(top: repositoryToplevel, gitFolder: gitFolder, commonFolder: gitFolder)
    }
}

/// Runs `git status` (and the cheap shape checks) against a directory and
/// reports the result, off the main thread. Production conformer:
/// `ProcessGitStatusScanner`, spawning the user's real `git` resolved via
/// the app's `PATH` with `UserToolPath`'s directories appended
/// (`docs/design/git-status-view.md` §4). A test double (in
/// `BattyKitTests`) returns canned results with no subprocess.
public protocol GitStatusScanning: Sendable {
    nonisolated func scan(atPath path: String) async -> GitStatusScanResult
    /// Fetches one file's diff for the inline diff peek
    /// (`docs/design/git-status-view.md` §2.4), with the contract a server's
    /// `git/1` `diff` has: a rename pairs `file` with its `origPath`, an
    /// untracked file shows against nothing, a binary file is `.binary`, and
    /// the text stops at `GitService.maxDiffBytes`, at a line end. An
    /// untracked folder (`file` ends in `/`) has no diff. Every failure is
    /// `.unavailable`, never nil.
    nonisolated func diff(atPath path: String, file: String, origPath: String?, untracked: Bool, staged: Bool) async -> GitDiffPeek
    /// Sends `SIGTERM` to every subprocess currently in flight (a scan, a
    /// diff, or both at once — `diff(atPath:)` can run alongside a scan),
    /// without waiting for any of them to exit. Used by `setVisible(false)`
    /// — hiding carries no synchronous teardown requirement
    /// (`docs/pane-view-lifecycle.md` §5).
    nonisolated func terminateIfRunning()
    /// Sends `SIGTERM` to every subprocess currently in flight, then hands
    /// the bounded wait for them to actually exit — and the `SIGKILL`
    /// escalation if the bound is hit — to a background task rather than
    /// blocking the caller (#0422). The caller (`tearDown()`) still lands
    /// its own state-machine transition and returns immediately after
    /// `SIGTERM` is sent; the deferred task is what proves the bounded
    /// wait actually happened, verifiable via the `ProcessGitStatusScanner`
    /// internal test seam, not a log line
    /// (`docs/pane-view-lifecycle.md` §5's exception for exactly this
    /// case). Mirrors `LMStudioDashboardPaneContent.scheduleTeardownReap`
    /// (#0354) — same shape, applied to this kind's own subprocess.
    nonisolated func terminateAndWaitBriefly()
    /// Blocks the calling thread until every reap `terminateAndWaitBriefly()`
    /// has deferred so far has actually completed, escalating to `SIGKILL`
    /// exactly as the deferred task would on the same bound. Only
    /// `GitStatusPaneContent`'s `DeferredTeardownWaiting` conformance calls
    /// this, and only from the app-quit path
    /// (`WindowRuntime.tearDownAllPaneContentSynchronouslyForQuit()`) —
    /// see that protocol's doc comment for why quitting can't rely on the
    /// detached task alone. A required requirement, not a defaulted no-op:
    /// a scanner double with no deferred work (`RecordingScanner`) still
    /// implements it (as a counted no-op) so a test can pin that the quit
    /// path actually reaches this call.
    nonisolated func waitForPendingTeardownSynchronously()
}

// MARK: - Production scanner

/// Real `git`-subprocess-backed conformer of `GitStatusScanning`. Spawns
/// `git` via `/usr/bin/env` so it resolves through the app's `PATH`, with
/// `UserToolPath`'s directories appended for tools git itself spawns — the user's
/// real `git`, config, and hooks
/// (`docs/design/git-status-view.md` §4's "consistency with the terminal
/// the user is already looking at" reasoning).
public nonisolated final class ProcessGitStatusScanner: GitStatusScanning, @unchecked Sendable {
    /// `stdoutData` is kept raw (not eagerly decoded to `String`) so a
    /// caller that needs to *know* whether decoding failed — the status
    /// scan does, per B1's "make that a failure state" — can distinguish
    /// "decode failed" from "decoded to an empty string" instead of both
    /// collapsing to `""` via a silent `?? ""`.
    private struct ProcessOutcome {
        var exitCode: Int32
        var stdoutData: Data
        var stderr: String
        /// git wrote more than the `stdoutLimit` `run` was given.
        var stdoutCapped = false
        /// The `deadline` `run` was given passed and git was killed.
        var timedOut = false
    }

    /// Keyed by identity, not a single slot: `changeDirectory(to:)` can
    /// suspend one scan (fire-and-forget `terminate()`, no wait) and start
    /// a new one before the old subprocess has actually exited, and
    /// `diff(atPath:)` can run alongside a scan (or alongside another
    /// diff, on a quick hide/show), so more than one `run()` call can be
    /// in flight on this scanner at once. Each `run()` removes only its
    /// own entry on exit, so an older call's completion can never clobber
    /// a still-running one's entry.
    private let lock = NSLock()
    private var activeProcesses: [ObjectIdentifier: Process] = [:]

    /// Bound on how long `terminateAndWaitBriefly()`'s deferred reap (or
    /// `waitForPendingTeardownSynchronously()`, on the quit path) waits for
    /// a signaled subprocess to actually exit before escalating to
    /// `SIGKILL` (#0422). Fixed at construction — injectable via `init` so
    /// a test can pick a short bound (the wait itself runs on
    /// `teardownClock`), but not mutable afterward (nothing needs to change
    /// it mid-lifetime, and a `let` rules that out at compile time). Matches
    /// `LMStudioDashboardPaneContent.teardownWaitBound`'s role (#0354).
    public let teardownWaitBound: TimeInterval

    /// `(process, label)` pairs backing `pendingReapTasks`, keyed by the
    /// process's identity — kept separately so
    /// `waitForPendingTeardownSynchronously()` can re-run the same bounded
    /// wait/`SIGKILL` synchronously on the calling thread for the quit
    /// path, which cannot rely on the detached tasks below ever getting
    /// scheduled before the whole app process exits. Each entry is removed
    /// by its own reap task on completion (`scheduleTeardownReap`) as well
    /// as by the two snapshot-and-clear call sites below, so this does not
    /// grow unbounded across a scanner's lifetime even though `tearDown()`
    /// itself is normally called once. Guarded by `lock`, same as
    /// `activeProcesses` — `terminateAndWaitBriefly()` can be called from
    /// more than one thread's worth of overlapping teardown in principle,
    /// even though production call sites are all main-actor.
    private var pendingReaps: [ObjectIdentifier: (process: Process, label: String)] = [:]
    /// Detached reap tasks `terminateAndWaitBriefly()` has scheduled, keyed
    /// the same way as `pendingReaps` — kept so
    /// `awaitPendingTeardownReapsForTesting()` can await them
    /// deterministically instead of polling `Process.isRunning` on a fixed
    /// sleep.
    private var pendingReapTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    /// Where `scheduleTeardownReap` registers a pending reap so
    /// `applicationWillTerminate` can drain it even after this scanner's
    /// pane has left `AppStateStore.windows` (#0425). Defaults to the
    /// process-wide singleton; a test injects a fresh instance so it can't
    /// observe another test's pending reaps.
    private let teardownReapRegistry: PendingTeardownReapRegistry
    /// `#0428`: lets a test hold the deferred reap closed so
    /// `terminateAndWaitBriefly()` returning while the child is still alive
    /// and the gate is still closed proves the wait was really moved off
    /// the caller, structurally — not by timing the call
    /// (`ProcessGitStatusScannerTests
    /// .terminateAndWaitBrieflyReturnsImmediatelyEvenWhenTheProcessIgnoresSIGTERM`).
    /// Defaults to the always-open production gate, the same
    /// defaulted-real-value shape `teardownReapRegistry` already uses.
    private let reapGate: TeardownReapGate
    /// The clock the `SIGTERM` → `SIGKILL` grace period of `teardownWaitBound`
    /// runs on (`docs/async-test-seams.md` §1), for both the deferred reap
    /// and the quit path. Defaults to the real clock; a test injects
    /// `TestClock` and advances it instead of waiting out the bound.
    private let teardownClock: SchedulingClock

    private let childEnvironment: [String: String]

    /// The clock a diff's deadline runs on, and the deadline itself
    /// (`GitService.scanTimeoutSeconds`, the server's figure).
    private let diffClock: SchedulingClock
    private let diffTimeout: Duration
    /// Whether macOS's own `git` has the developer tools it needs.
    private let hasDeveloperTools: @Sendable () -> Bool

    public init(teardownWaitBound: TimeInterval = 0.3, teardownReapRegistry: PendingTeardownReapRegistry = .shared, reapGate: TeardownReapGate = OpenTeardownReapGate(), teardownClock: SchedulingClock = SystemClock(), environment: [String: String] = ProcessInfo.processInfo.environment, toolDirectories: [String] = UserToolPath.standardDirectories, diffClock: SchedulingClock = SystemClock(), diffTimeout: Duration = .seconds(GitService.scanTimeoutSeconds), hasDeveloperTools: @escaping @Sendable () -> Bool = ProcessGitStatusScanner.developerToolsAreSelected) {
        self.childEnvironment = UserToolPath.environment(base: environment, appending: toolDirectories)
        self.teardownWaitBound = teardownWaitBound
        self.teardownReapRegistry = teardownReapRegistry
        self.reapGate = reapGate
        self.teardownClock = teardownClock
        self.diffClock = diffClock
        self.diffTimeout = diffTimeout
        self.hasDeveloperTools = hasDeveloperTools
    }

    public func scan(atPath path: String) async -> GitStatusScanResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                continuation.resume(returning: self.performScan(atPath: path))
            }
        }
    }

    public func diff(atPath path: String, file: String, origPath: String?, untracked: Bool, staged: Bool) async -> GitDiffPeek {
        if file.hasSuffix("/") { return .unavailable(nil) }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                continuation.resume(returning: self.performDiff(atPath: path, file: file, origPath: origPath, untracked: untracked, staged: staged))
            }
        }
    }

    /// Mirrors Belfry's `GitScanner.diff`, except that an untracked file is
    /// taken from the scan's own status rather than asked of `ls-files`.
    private func performDiff(atPath path: String, file: String, origPath: String?, untracked: Bool, staged: Bool) -> GitDiffPeek {
        // `--literal-pathspecs`: without it a file name containing `*` or
        // `?` globs instead of naming exactly that file.
        var arguments = ["--no-optional-locks", "--literal-pathspecs", "-C", path, "diff"]
        let options = ["--no-ext-diff", "--no-textconv", "--no-color"]
        let againstNothing = untracked && !staged
        if againstNothing {
            arguments += ["--no-index"] + options + ["--", "/dev/null", file]
        } else {
            arguments += options
            if staged { arguments.append("--cached") }
            if origPath != nil { arguments.append("-M") }
            arguments += ["--", file]
            if let origPath { arguments.append(origPath) }
        }
        let outcome = run(arguments, stdoutLimit: GitService.maxDiffBytes, deadline: diffTimeout)
        if outcome.timedOut {
            return .unavailable(GitStatusRemoteText.localDiffTimedOut)
        }
        // `--no-index` exits 1 when the files differ; on an error it exits 1
        // too, but prints nothing.
        let differs = againstNothing && outcome.exitCode == 1 && !outcome.stdoutData.isEmpty
        guard outcome.exitCode == 0 || differs || outcome.stdoutCapped else {
            return .unavailable(nil)
        }
        return Self.diffPeek(outcome.stdoutData, capped: outcome.stdoutCapped)
    }

    /// Belfry's `answer` rule: at most `GitService.maxDiffBytes`, cut at the
    /// last line end when git wrote more; binary when git printed a
    /// "Binary files … differ" line (content lines always start with a marker).
    static func diffPeek(_ data: Data, capped: Bool) -> GitDiffPeek {
        var kept = data.prefix(GitService.maxDiffBytes)
        let truncated = capped || data.count > kept.count
        if truncated, let end = kept.lastIndex(of: UInt8(ascii: "\n")) {
            kept = kept[...end]
        }
        guard let text = String(data: kept, encoding: .utf8) else { return .unavailable(nil) }
        if GitDiffLines(text, limit: .max).shown.contains(where: { $0.hasPrefix("Binary files ") && $0.hasSuffix(" differ") }) {
            return .binary
        }
        return .text(text, truncated: truncated)
    }

    public func terminateIfRunning() {
        for process in snapshotActiveProcesses() where process.isRunning {
            ProcessSignal.send(SIGTERM, to: process)
        }
    }

    public func terminateAndWaitBriefly() {
        let processes = snapshotActiveProcesses().filter { $0.isRunning }
        guard !processes.isEmpty else { return }
        for process in processes {
            ProcessSignal.send(SIGTERM, to: process)
        }
        // #0422: `SIGTERM` above is synchronous; the bounded wait for it to
        // actually take effect (and the `SIGKILL` escalation if it
        // doesn't) is not — each process gets its own detached reap task
        // rather than blocking this call's caller (the main actor, via
        // `GitStatusPaneContent.tearDown()`) for up to 0.3s, once, no
        // matter how many subprocesses were in flight (the prior shared-
        // deadline behavior). One task per process also means an unrelated
        // slow process no longer extends how long a fast one is waited on
        // — there is no shared deadline left to extend.
        for process in processes {
            scheduleTeardownReap(for: process, label: "git")
        }
    }

    /// Blocks the calling thread (the quit path) until each pending reap
    /// has finished, rather than relying on the detached tasks ever being
    /// scheduled before the app process exits.
    public func waitForPendingTeardownSynchronously() {
        for (process, label) in snapshotAndClearPendingReaps() {
            TeardownReaper.reapBlocking(process, bound: teardownWaitBound, label: label, clock: teardownClock, logger: logger, logPrefix: "teardown")
        }
    }

    private func scheduleTeardownReap(for process: Process, label: String) {
        let bound = teardownWaitBound
        let id = ObjectIdentifier(process)
        let registry = teardownReapRegistry
        let gate = reapGate
        let clock = teardownClock
        let token = registry.register(process: process, label: label, bound: bound, clock: clock)
        lock.lock()
        pendingReaps[id] = (process, label)
        let task = Task.detached(priority: .utility) { [weak self] in
            await gate.waitUntilOpen()
            await TeardownReaper.reap(process, bound: bound, label: label, clock: clock, logger: logger, logPrefix: "teardown")
            registry.deregister(token)
            // Entries are pruned here, on the reap's own completion, rather
            // than only at the two snapshot-and-clear call sites below — a
            // scanner that outlives more than one `terminateAndWaitBriefly()`
            // call (a pane whose `tearDown()` somehow ran more than once, or
            // a future caller this method doesn't have today) would
            // otherwise grow these dictionaries without bound. Harmless if
            // `self` is already gone (nothing left to clean) or the entry
            // was already removed by a snapshot-and-clear call that raced
            // this completion.
            self?.removePendingReap(id: id)
        }
        pendingReapTasks[id] = task
        lock.unlock()
    }

    private func removePendingReap(id: ObjectIdentifier) {
        lock.lock()
        pendingReaps.removeValue(forKey: id)
        pendingReapTasks.removeValue(forKey: id)
        lock.unlock()
    }

    // MARK: - Test support

    /// Awaits every reap task scheduled by `terminateAndWaitBriefly()` so
    /// far, then clears the pending dictionaries. `internal`, not
    /// `private`, so `ProcessGitStatusScannerTests` can observe the
    /// "eventually killed/reaped" half of #0422's fix deterministically
    /// instead of polling `Process.isRunning` on a fixed sleep. Mirrors
    /// `LMStudioDashboardPaneContent.awaitPendingTeardownReapsForTesting()`
    /// (#0354). Never called from production code.
    func awaitPendingTeardownReapsForTesting() async {
        for task in snapshotAndClearPendingReapTasks() {
            await task.value
        }
    }

    /// `NSLock.lock()`/`unlock()` are unavailable from `async` contexts
    /// (compiler-enforced, to keep a suspension point from ever landing
    /// mid-critical-section) — this synchronous helper is the seam that
    /// lets `awaitPendingTeardownReapsForTesting()` (`async`) share the
    /// same snapshot-and-clear logic without violating that rule.
    private func snapshotAndClearPendingReapTasks() -> [Task<Void, Never>] {
        lock.lock()
        defer { lock.unlock() }
        let tasks = Array(pendingReapTasks.values)
        pendingReapTasks.removeAll()
        pendingReaps.removeAll()
        return tasks
    }

    /// Same snapshot-and-clear shape as `snapshotAndClearPendingReapTasks()`
    /// but returning the `(process, label)` pairs instead of the tasks —
    /// what `waitForPendingTeardownSynchronously()` (not `async`, so it has
    /// no need to route through the `async`-only helper above) needs.
    private func snapshotAndClearPendingReaps() -> [(process: Process, label: String)] {
        lock.lock()
        defer { lock.unlock() }
        let reaps = Array(pendingReaps.values)
        pendingReaps.removeAll()
        pendingReapTasks.removeAll()
        return reaps
    }

    // MARK: - Off-main-thread scan implementation

    private func performScan(atPath path: String) -> GitStatusScanResult {
        guard gitIsInstalled() else {
            logger.error("scan: git isn't installed")
            return .scanFailed(GitStatusRemoteText.gitNotInstalled)
        }
        // `--path-format=absolute` (review round 1, B2) is load-bearing for
        // `isWorktree`, not cosmetic. Without it, `--git-dir` prints a path
        // relative to the invocation's cwd (`.git` from the repo root,
        // `../../.git` from a subdirectory two levels down) while
        // `--git-common-dir` — verified on git 2.50.1 — always prints the
        // *same* relative-or-absolute form the working-tree-root case
        // happens to produce for `--git-dir` (`.git`), so a plain-checkout
        // pane split off a terminal `cd`'d into any subdirectory of the
        // repo (the common case — `SplitTree.makePane` inherits the
        // source's cwd) compared two *differently shaped* strings for the
        // same directory and reported a false "Worktree" badge. Forcing
        // both to absolute makes the comparison meaningful: equal for a
        // plain checkout regardless of which subdirectory it was resolved
        // from, unequal only for an actual linked worktree (verified: a
        // linked worktree's `--git-dir` is `<main>/.git/worktrees/<name>`
        // while `--git-common-dir` is `<main>/.git`, absolute or not).
        // `--show-toplevel` (review round 3, R1) is load-bearing, not
        // cosmetic: `git status --porcelain=v2` always reports paths
        // relative to the repository's working-tree root, regardless of
        // what `-C` was given — a fact the pre-round-3 code missed
        // entirely, treating `directoryPath` (which can be a subdirectory
        // of the repo — the common case for a pane split off a terminal
        // `cd`'d below the root) as that base. Measured, same repo, only
        // `directoryPath` differing: from the root, a file's diff was 166
        // bytes and its file URL existed; from a subdirectory, the same
        // file's diff came back empty and the URL didn't exist, because
        // `directoryPath + entry.path` silently doubled the subdirectory
        // into the path. `repositoryToplevel` below is the fix's payload;
        // `GitStatusPaneContent.repositoryToplevelOrDirectoryPath` and the
        // view's `absoluteFileURL(for:)` are what consume it.
        //
        // **Field order is deliberate, not incidental (review round 3's
        // order caveat).** `--show-superproject-working-tree` prints
        // *nothing at all* — not even a blank line — outside a submodule,
        // so whichever flag comes after it shifts position depending on
        // submodule-ness. Placing `--show-toplevel` *before* it keeps
        // `lines[3]` fixed regardless; only the always-last, always-
        // conditionally-present superproject line needs the `lines.count
        // > 4` guard below.
        let shape = run([
            "-C", path, "rev-parse", "--path-format=absolute",
            "--is-inside-work-tree", "--git-dir", "--git-common-dir",
            "--show-toplevel", "--show-superproject-working-tree",
        ], locale: "C")
        guard shape.exitCode == 0 else { return Self.shapeFailure(exitCode: shape.exitCode, stderr: shape.stderr) }
        guard let shapeText = String(data: shape.stdoutData, encoding: .utf8) else {
            logger.error("scan: git rev-parse output was not valid UTF-8")
            return .scanFailed("git rev-parse produced output that could not be decoded as UTF-8")
        }
        let lines = shapeText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 4, lines[0] == "true" else { return .notARepository }
        let gitDir = lines[1]
        let gitCommonDir = lines[2]
        let toplevel = lines[3]
        let superprojectPath = lines.count > 4 ? lines[4] : ""

        let isWorktree = gitDir != gitCommonDir
        let submoduleParentName = superprojectPath.isEmpty ? nil : (superprojectPath as NSString).lastPathComponent
        let operationMarker = Self.detectOperationMarker(absoluteGitDir: gitDir)

        // `-z` (review round 1, B1) disables porcelain v2's path quoting
        // entirely and switches every record's terminator to NUL — see
        // `GitStatusPorcelainParser`'s own doc comment for why the
        // un-quoted line-based parsing this replaced was a real defect,
        // not a style choice.
        let status = run(["--no-optional-locks", "-C", path, "status", "--porcelain=v2", "--branch", "--show-stash", "-z"])
        guard status.exitCode == 0 else {
            // Review round 3, R2: a `git status` that fails on a *real*
            // repository (a corrupt index, a permissions problem) must not
            // report `.notARepository` — that is a specific, different
            // claim ("this directory isn't a repo at all") this scan has
            // no basis for once `rev-parse` already confirmed
            // `is-inside-work-tree == true` above. `.scanFailed` — added
            // in round 1 for exactly this "don't silently lie about the
            // tree" class — is the honest answer, carrying the stderr
            // this function already captures but, before this fix, only
            // logged.
            logger.error("scan: git status failed exit=\(status.exitCode, privacy: .public) stderr=\(status.stderr, privacy: .public)")
            let message = status.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .scanFailed(message.isEmpty ? "git status exited \(status.exitCode)" : message)
        }
        // A path byte sequence that isn't valid UTF-8 must surface as a
        // visible failure, not silently decode to "" and report a clean
        // working tree for a repository that is not actually clean
        // (review round 1, B1's second finding).
        guard let statusOutput = String(data: status.stdoutData, encoding: .utf8) else {
            logger.error("scan: git status output was not valid UTF-8")
            return .scanFailed("git status produced output that could not be decoded as UTF-8")
        }

        var worktreeListOutput: String?
        let worktrees = run(["-C", path, "worktree", "list", "--porcelain", "-z"])
        if worktrees.exitCode == 0, let text = String(data: worktrees.stdoutData, encoding: .utf8) {
            worktreeListOutput = text
        } else {
            logger.error("scan: git worktree list failed exit=\(worktrees.exitCode, privacy: .public) stderr=\(worktrees.stderr, privacy: .public)")
        }

        return .snapshot(GitStatusRawScan(
            statusOutput: statusOutput,
            operationMarker: operationMarker,
            submoduleParentName: submoduleParentName,
            isWorktree: isWorktree,
            repositoryToplevel: toplevel,
            worktreeListOutput: worktreeListOutput,
            watchPlan: .repository(
                top: Self.realPath(toplevel), gitFolder: Self.realPath(gitDir), commonFolder: Self.realPath(gitCommonDir))
        ))
    }

    /// Without the developer tools `/usr/bin/git` only opens macOS's dialog to
    /// install them, and would again at each scan, so it isn't started then.
    private func gitIsInstalled() -> Bool {
        let folders = (childEnvironment["PATH"] ?? "").split(separator: ":")
        guard let git = folders.lazy.map({ "\($0)/git" }).first(where: FileManager.default.isExecutableFile) else { return false }
        return git != "/usr/bin/git" || hasDeveloperTools()
    }

    /// `xcode-select -p` fails when no developer folder is there, and never
    /// opens a dialog.
    public static func developerToolsAreSelected() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["-p"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return true }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Why `rev-parse` failed. Git exits with 128 for a folder without a
    /// repository, but also for one it refuses because another user owns it,
    /// so only its text, in English, tells. A folder that is gone isn't a
    /// repository either. Everything else is git's own trouble.
    static func shapeFailure(exitCode: Int32, stderr: String) -> GitStatusScanResult {
        let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only the last line that starts so is git's reason; a warning or a
        // path before it may hold anything.
        let reason = message.split(separator: "\n").last { $0.hasPrefix("fatal: ") }?.dropFirst("fatal: ".count) ?? ""
        let isGone = reason.hasPrefix("cannot change to ") && reason.hasSuffix(": No such file or directory")
        if reason.hasPrefix("not a git repository") || reason.hasSuffix("must be run in a work tree") || isGone {
            return .notARepository
        }
        logger.error("scan: git rev-parse failed exit=\(exitCode, privacy: .public) stderr=\(message, privacy: .private)")
        return .scanFailed(message.isEmpty ? "git rev-parse exited \(exitCode)" : message)
    }

    /// Git keeps the letter case a folder was opened with; FSEvents doesn't.
    private static func realPath(_ path: String) -> String {
        StaticFilePathResolver.realPath(path) ?? path
    }

    private static func detectOperationMarker(absoluteGitDir: String) -> GitOperationMarker {
        let fm = FileManager.default
        let dir = absoluteGitDir as NSString
        if fm.fileExists(atPath: dir.appendingPathComponent("rebase-merge"))
            || fm.fileExists(atPath: dir.appendingPathComponent("rebase-apply")) {
            return .rebase
        }
        if fm.fileExists(atPath: dir.appendingPathComponent("CHERRY_PICK_HEAD")) {
            return .cherryPick
        }
        if fm.fileExists(atPath: dir.appendingPathComponent("MERGE_HEAD")) {
            return .merge
        }
        return .none
    }

    /// `stdoutLimit` keeps at most that many bytes, plus one to tell that git
    /// wrote more. `deadline`, on `diffClock`, kills git once it passes.
    /// `locale` is only for a command that runs none of the user's own
    /// programs: a filter that `git status` starts would inherit it and could
    /// treat text differently.
    private func run(_ arguments: [String], stdoutLimit: Int? = nil, deadline: Duration? = nil, locale: String? = nil) -> ProcessOutcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.environment = locale.map { childEnvironment.merging(["LC_ALL": $0]) { $1 } } ?? childEnvironment
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        addActiveProcess(process)
        defer { removeActiveProcess(process) }

        do {
            try process.run()
        } catch {
            logger.error("run: failed to launch git \(arguments.joined(separator: " "), privacy: .private): \(String(describing: error), privacy: .public)")
            return ProcessOutcome(exitCode: -1, stdoutData: Data(), stderr: "\(error)")
        }

        let killedAtDeadline = OSAllocatedUnfairLock(initialState: false)
        var deadlineTask: Task<Void, Never>?
        if let deadline {
            let clock = diffClock
            deadlineTask = Task.detached(priority: .utility) {
                await clock.sleep(for: deadline)
                guard !Task.isCancelled, process.isRunning else { return }
                // SIGKILL, not SIGTERM: a git that is stuck (on a lock, a
                // network filesystem, a permission prompt) may never act on
                // a polite signal, and the peek must not wait on it.
                killedAtDeadline.withLock { $0 = true }
                ProcessSignal.send(SIGKILL, to: process)
            }
        }

        // Read fully before waiting: a pipe's buffer can fill while the
        // child blocks on a full write and the parent blocks on
        // waitUntilExit(), a classic Process deadlock. Reading to EOF first
        // (which happens when the child exits and closes its end) avoids it.
        //
        // #0512: both pipes must be drained *concurrently*, not one after
        // the other. Draining stdout to EOF first still deadlocks whenever
        // the child fills stderr's buffer (64 KB on Darwin) before closing
        // stdout — git itself is quiet on stderr, but a configured
        // fsmonitor or credential helper need not be. Two queues, joined
        // before waitUntilExit(), close that case while keeping this
        // function synchronous for its callers.
        let group = DispatchGroup()
        nonisolated(unsafe) var outData = Data()
        nonisolated(unsafe) var errData = Data()
        nonisolated(unsafe) var capped = false
        let drainQueue = DispatchQueue(label: "co.sstools.Batty.git-status-drain", attributes: .concurrent)
        drainQueue.async(group: group) {
            let handle = stdoutPipe.fileHandleForReading
            guard let stdoutLimit else {
                outData = handle.readDataToEndOfFile()
                return
            }
            // Past the cap git is asked to stop, but the pipe is still read
            // to EOF and the rest thrown away: a child blocked on a full
            // pipe would never see the signal's effect, and never exit.
            while let chunk = try? handle.read(upToCount: 64 << 10), !chunk.isEmpty {
                guard !capped else { continue }
                outData.append(chunk.prefix(stdoutLimit + 1 - outData.count))
                if outData.count > stdoutLimit {
                    capped = true
                    ProcessSignal.send(SIGTERM, to: process)
                }
            }
        }
        drainQueue.async(group: group) {
            errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        }
        group.wait()
        process.waitUntilExit()
        deadlineTask?.cancel()

        // The flag alone could be set by a deadline that fired just as git
        // exited on its own; only a git that actually died of the signal
        // timed out.
        let timedOut = killedAtDeadline.withLock { $0 } && process.terminationReason == .uncaughtSignal
        return ProcessOutcome(
            exitCode: process.terminationStatus,
            stdoutData: outData,
            // Only a message to show or log, so broken bytes in a path may be
            // replaced here (unlike in stdout).
            stderr: String(decoding: errData, as: UTF8.self),
            stdoutCapped: capped,
            timedOut: timedOut
        )
    }

    /// Testability hook only (`internal`, reached via `@testable import` in
    /// `BattyKitTests`) — lets a test register a real, independently-spawned
    /// `Process` (e.g. `/bin/sleep`) as if it were mid-`run()`, so overlap
    /// and compare-and-clear behavior can be exercised deterministically
    /// without racing an actual `git` subprocess's short, nondeterministic
    /// duration.
    func addActiveProcess(_ process: Process) {
        lock.lock()
        activeProcesses[ObjectIdentifier(process)] = process
        lock.unlock()
    }

    /// Testability hook only — see `addActiveProcess(_:)`.
    func removeActiveProcess(_ process: Process) {
        lock.lock()
        activeProcesses.removeValue(forKey: ObjectIdentifier(process))
        lock.unlock()
    }

    private func snapshotActiveProcesses() -> [Process] {
        lock.lock()
        defer { lock.unlock() }
        return Array(activeProcesses.values)
    }
}

// MARK: - GitStatusPaneContent

/// Read-only, live view state for a `.gitStatus` Pane
/// (`docs/design/git-status-view.md`). Model-owned — hung off
/// `PaneRuntime.content` (cast at the read site, `PaneView.nonTerminalContent`)
/// the way `TabRuntime.terminal` hangs off a Tab
/// (`docs/pane-view-lifecycle.md` §5's "the conformer is model-owned,
/// not view-owned") — so it survives SwiftUI view churn and is reachable
/// from `WindowRuntime.hidePane`/`showPane`/`tearDownNonTerminalContent`
/// without depending on any view's lifetime.
///
/// Publishes what an injected `GitStatusSource` delivers
/// (`LocalGitStatusSource` by default). Conforms to `PaneContentLifecycle`
/// via a `PaneLifecycleController` (`docs/pane-view-lifecycle.md` §6):
/// `setUp` starts the source paused or unpaused, `setVisible` pauses and
/// resumes it, and `tearDown()` stops it. With a `server`, a
/// `RemoteGitStatusSource` feeds it and `remoteStatus` reports the connection.
@Observable
public final class GitStatusPaneContent: PaneContentLifecycle, RemoteViewStatusReporting {
    /// Frozen at creation (`docs/design/git-status-view.md` §1) — the only
    /// way this changes is `changeDirectory(to:)`, an explicit user action
    /// via the "Change Directory…" picker. One exception: a server Pane made
    /// before its remote Tab reported a folder starts empty and takes the
    /// first reported one (`adoptReportedFolder(_:)`).
    public private(set) var directoryPath: String

    public private(set) var state: GitStatusPaneState = .loading
    public private(set) var isRefreshing = false

    /// Which row has its inline diff peek open, and the diff text once
    /// loaded. `docs/design/git-status-view.md`
    /// §2.4: selecting a different file replaces the peek rather than
    /// stacking multiple.
    public private(set) var selection: GitStatusSelection?
    public private(set) var diffPeek: GitDiffPeek?
    public private(set) var isDiffLoading = false

    /// The diff text, when the peek holds text.
    public var diffText: String? {
        if case .text(let text, _) = diffPeek { return text }
        return nil
    }

    /// The server this Pane reads; nil for this Mac.
    public let server: RemoteServerRef?

    /// Nil for this Mac. Written from `setUp` (model construction), from the
    /// source's calls and from gateway events, never from view code. Recorded
    /// while hidden too: it is still true when the Pane is shown again.
    public private(set) var remoteStatus: RemoteViewStatus?

    private let controller = PaneLifecycleController()
    public var lifecyclePhase: PaneLifecyclePhase { controller.phase }

    @ObservationIgnored let source: any GitStatusSource
    @ObservationIgnored private var diffTask: Task<Void, Never>?

    /// Bumped whenever `diffTask` is dropped, so its late answer is too.
    @ObservationIgnored private var diffReadID = 0
    /// `diffTask` has another read to do.
    @ObservationIgnored private var isDiffReadDue = false

    /// Ends the wait for a remote Tab's first reported folder; set by
    /// `SplitTree.makePane` for a server Pane that starts without one.
    @ObservationIgnored var cancelFolderWait: (@MainActor () -> Void)?

    /// Suggestions for the server folder sheet while it is open; nil otherwise.
    public private(set) var folderSuggestions: ServerFolderSuggestions?

    @ObservationIgnored private let suggestionData: (any RemoteDataSubscribing)?
    @ObservationIgnored private let clock: any SchedulingClock
    @ObservationIgnored private let defaults: UserDefaults
    /// A folder the person chose, recorded as used before on its first snapshot.
    @ObservationIgnored private var pendingRecentFolder: String?

    public init(directoryPath: String, source: any GitStatusSource, server: RemoteServerRef? = nil,
                suggestionData: (any RemoteDataSubscribing)? = nil, clock: any SchedulingClock = SystemClock(),
                defaults: UserDefaults = .standard) {
        self.directoryPath = directoryPath
        self.source = source
        self.server = server
        self.suggestionData = suggestionData
        self.clock = clock
        self.defaults = defaults
        if let remote = source as? RemoteGitStatusSource {
            remote.onStatus = { [weak self] status in self?.receive(status: status) }
        }
    }

    /// A Pane that reads the repository at `directoryPath` on `server`. The
    /// path is the server's, as typed; `~` is the server's home.
    public convenience init(directoryPath: String, server: RemoteServerRef,
                            data: any RemoteDataSubscribing = GatewayRemoteData.shared,
                            now: @escaping () -> Date = Date.init,
                            clock: any SchedulingClock = SystemClock(),
                            defaults: UserDefaults = .standard,
                            capabilities: @escaping @MainActor (String) -> [String]? = { RemoteServerDirectory.shared.capabilities[$0] }) {
        self.init(directoryPath: directoryPath,
                  source: RemoteGitStatusSource(server: server, data: data, now: now, capabilities: capabilities),
                  server: server, suggestionData: data, clock: clock, defaults: defaults)
    }

    public convenience init(
        directoryPath: String,
        scanner: any GitStatusScanning = ProcessGitStatusScanner(),
        watcherFactory: @escaping GitStatusWatcherFactory = { plan, since, onEvent in
            GitRepositoryWatcher(plan: plan, since: since, onEvent: onEvent)
        },
        clock: SchedulingClock = SystemClock()
    ) {
        self.init(
            directoryPath: directoryPath,
            source: LocalGitStatusSource(
                scanner: scanner,
                watcherFactory: watcherFactory,
                clock: clock
            )
        )
    }

    // MARK: PaneContentLifecycle

    public func setUp(visible: Bool) {
        let result = controller.apply(.setUp(visible: visible))
        guard case .applied(_, let to) = result else { return }
        logger.info("setUp path=\(self.directoryPath, privacy: .private) visible=\(visible, privacy: .public) phase=\(to.rawValue, privacy: .public)")
        source.start(
            path: directoryPath,
            paused: to != .active,
            onState: { [weak self] in self?.receive($0) },
            onRefreshing: { [weak self] in self?.receiveRefreshing($0) }
        )
    }

    public func setVisible(_ visible: Bool) {
        let result = controller.apply(visible ? .show : .hide)
        switch result {
        case .applied(_, let to):
            logger.info("setVisible=\(visible, privacy: .public) phase=\(to.rawValue, privacy: .public)")
            if to == .active {
                source.setPaused(false)
                // A server sends nothing when the list is still the same.
                readOpenDiffAgain()
            } else if to == .suspended {
                dropDiffRead()
                isRefreshing = false
                source.setPaused(true)
            }
        case .noOp, .rejected:
            break
        }
    }

    public func tearDown() {
        let result = controller.apply(.tearDown)
        guard case .applied = result else { return }
        logger.info("tearDown path=\(self.directoryPath, privacy: .private)")
        cancelFolderWait?()
        cancelFolderWait = nil
        endEditingServerFolder()
        dropDiffRead()
        isRefreshing = false
        source.stop()
    }

    // The phase guard backs up the source's own generation guard.
    private func receive(_ newState: GitStatusPaneState) {
        guard controller.phase == .active else { return }
        if !newState.shows(sameAs: state) { state = newState }
        followOpenRow(in: newState)
        recordRecentFolder(for: newState)
    }

    private func recordRecentFolder(for newState: GitStatusPaneState) {
        guard let folder = pendingRecentFolder else { return }
        switch newState {
        case .snapshot:
            pendingRecentFolder = nil
            if let server, folder == directoryPath {
                ServerFolderMemory.record(pin: server.pin, folder: folder, defaults: defaults)
            }
        case .notARepository, .folderMissing, .scanFailed:
            pendingRecentFolder = nil
        case .loading, .protectedFolder, .awaitingFolder:
            break
        }
    }

    private func receive(status: RemoteViewStatus) {
        guard controller.phase != .tornDown, status != remoteStatus else { return }
        remoteStatus = status
    }

    private func receiveRefreshing(_ value: Bool) {
        guard controller.phase == .active else { return }
        isRefreshing = value
    }

    /// *Refresh now* and *Try Again* show: always on this Mac, and on a server
    /// only when it offers `git.rescan`. A read-through, not stored state.
    public var offersRefresh: Bool {
        (source as? RemoteGitStatusSource)?.offersRescan ?? true
    }

    /// The rare-case "force a re-scan" button (`docs/design/git-status-view.md`
    /// §2.1) — at once, without the pause between scans.
    public func refreshNow() {
        guard lifecyclePhase == .active else { return }
        Task { [weak self, source] in
            await source.refresh()
            // A server answers with a new state only if the list changed.
            guard let self, server != nil else { return }
            readOpenDiffAgain()
        }
    }

    // MARK: Selection / diff peek

    /// Whether the row for `entry` in this group has its diff open.
    public func isSelected(_ entry: GitStatusFileEntry, staged: Bool) -> Bool {
        selection == GitStatusSelection(entry: entry, staged: staged)
    }

    public func selectEntry(_ entry: GitStatusFileEntry, staged: Bool) {
        let clicked = GitStatusSelection(entry: entry, staged: staged)
        if selection == clicked {
            clearSelection()
            return
        }
        selection = clicked
        diffPeek = nil
        isDiffLoading = true
        startDiffRead()
    }

    /// The open row in a state that just came: its diff closes when the row
    /// left its group, and is read again otherwise, because the text may have
    /// changed although the list didn't.
    private func followOpenRow(in newState: GitStatusPaneState) {
        guard let selection, case .snapshot(let snapshot) = newState else { return }
        guard let row = snapshot.row(at: selection.entry.path, staged: selection.staged) else {
            clearSelection()
            return
        }
        if row != selection.entry {
            self.selection = GitStatusSelection(entry: row, staged: selection.staged)
        }
        readOpenDiffAgain()
    }

    /// Keeps the diff on screen until the new one is there. A read that is
    /// under way isn't cancelled, or a slow diff would never arrive.
    private func readOpenDiffAgain() {
        guard controller.phase == .active, selection != nil, case .snapshot = state else { return }
        if diffTask == nil {
            startDiffRead()
        } else {
            isDiffReadDue = true
        }
    }

    private func startDiffRead() {
        dropDiffRead()
        isDiffReadDue = true
        let id = diffReadID
        diffTask = Task { [weak self, source] in
            while let request = self?.nextDiffRequest(id: id) {
                let peek = await source.diff(atPath: request.path, entry: request.row.entry, staged: request.row.staged)
                self?.handleDiffResult(peek, id: id)
            }
        }
    }

    private func dropDiffRead() {
        diffTask?.cancel()
        diffTask = nil
        diffReadID += 1
        isDiffReadDue = false
    }

    private func nextDiffRequest(id: Int) -> (path: String, row: GitStatusSelection)? {
        guard id == diffReadID else { return nil }
        guard isDiffReadDue, let selection else {
            diffTask = nil
            return nil
        }
        isDiffReadDue = false
        // Review round 3, R1: `git diff`'s own path resolution follows
        // the same repo-root-relative contract `git status` does, so the
        // base directory here must be the repository toplevel, not
        // `directoryPath` (which can be a subdirectory of the repo) —
        // falling back to `directoryPath` only in the (unreachable in
        // practice) case a diff is requested before any scan has ever
        // succeeded.
        return (repositoryToplevelOrDirectoryPath, selection)
    }

    private func handleDiffResult(_ peek: GitDiffPeek, id: Int) {
        guard id == diffReadID else { return }
        if !isKeptWithoutAnswer(peek), peek != diffPeek { diffPeek = peek }
        if isDiffLoading { isDiffLoading = false }
    }

    /// A server that isn't connected, or whose subscription just ended, says
    /// nothing about the file, so the diff on screen stays, as the list does.
    /// The state that follows the next connection causes another read.
    private func isKeptWithoutAnswer(_ peek: GitDiffPeek) -> Bool {
        guard server != nil, diffPeek != nil, case .unavailable(let message) = peek else { return false }
        return message == nil || remoteStatus != .live
    }

    /// The diff request in flight, so a test awaits its answer.
    var diffTaskForTesting: Task<Void, Never>? { diffTask }

    /// `entry`'s absolute path, joined as text. Never touches this Mac's
    /// filesystem, so it suits a server path too.
    public func copyablePath(for entry: GitStatusFileEntry) -> String {
        let base = repositoryToplevelOrDirectoryPath
        return base.hasSuffix("/") ? base + entry.path : base + "/" + entry.path
    }

    /// The protected-folder warning's Continue button.
    public func confirmProtectedFolder() {
        guard lifecyclePhase == .active, case .protectedFolder = state else { return }
        (source as? RemoteGitStatusSource)?.confirmProtectedFolder()
    }

    /// The most recently observed repository toplevel, or `directoryPath`
    /// if no scan has produced a snapshot yet (review round 3, R1). Also
    /// the base the view uses for building an absolute file URL from a
    /// `GitStatusFileEntry.path` — see `GitStatusPaneView`'s context-menu
    /// actions.
    public var repositoryToplevelOrDirectoryPath: String {
        if case .snapshot(let snapshot) = state {
            return snapshot.repositoryToplevel
        }
        return directoryPath
    }

    public func clearSelection() {
        dropDiffRead()
        selection = nil
        diffPeek = nil
        isDiffLoading = false
    }

    // MARK: Retargeting ("Change Directory…")

    /// `docs/design/git-status-view.md` §1: points the source at the new
    /// path — the same "one-time resolution, explicit re-trigger" shape as
    /// creation, just user-initiated.
    public func changeDirectory(to newPath: String) {
        retarget(to: newPath, recordsRecent: true)
    }

    private func retarget(to newPath: String, recordsRecent: Bool) {
        pendingRecentFolder = recordsRecent && server != nil ? newPath : nil
        isRefreshing = false
        directoryPath = newPath
        state = .loading
        clearSelection()
        cancelFolderWait?()
        cancelFolderWait = nil
        source.retarget(path: newPath)
    }

    /// The remote Tab's first reported folder, for a Pane that started
    /// without one. Ignored once a folder is set, so a folder the person
    /// chose wins and a later `cd` doesn't retarget.
    func adoptReportedFolder(_ path: String?) {
        guard let path, !path.isEmpty, directoryPath.isEmpty, lifecyclePhase != .tornDown else { return }
        logger.info("adopt reported folder path=\(path, privacy: .private)")
        retarget(to: path, recordsRecent: false)
    }

    // MARK: Server folder suggestions

    /// Called when the server folder sheet opens. Nothing is read from the
    /// server until the field has focus.
    public func beginEditingServerFolder(initialText: String, terminalFolders: [String]) {
        guard let server, lifecyclePhase != .tornDown else { return }
        folderSuggestions?.close()
        folderSuggestions = ServerFolderSuggestions(
            server: server, initialText: initialText, terminalFolders: terminalFolders,
            recentFolders: ServerFolderMemory.recentFolders(forPin: server.pin, defaults: defaults),
            data: suggestionData ?? GatewayRemoteData.shared, clock: clock)
    }

    /// Called when the server folder sheet closes, and on teardown.
    public func endEditingServerFolder() {
        guard let suggestions = folderSuggestions else { return }
        suggestions.close()
        folderSuggestions = nil
    }
}

/// Forwards to the source when it defers a subprocess reap
/// (`LocalGitStatusSource`); `WindowRuntime` casts the Pane's content.
extension GitStatusPaneContent: DeferredTeardownWaiting {
    func waitForDeferredTeardown() {
        (source as? DeferredTeardownWaiting)?.waitForDeferredTeardown()
    }
}
