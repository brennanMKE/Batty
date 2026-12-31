// GitStatusWatchingTests.swift

@testable import BattyHostTestSupport
import CoreServices
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport
@testable import BattyServe

private nonisolated final class FakeWatcher: GitStatusWatching, @unchecked Sendable {
    let plan: GitWatchPlan
    let since: FSEventStreamEventId
    let onEvent: @MainActor (GitWatchEvent) -> Void
    private(set) var filter: GitWatchFilter?
    private(set) var starts = 0
    private(set) var stops = 0

    init(plan: GitWatchPlan, since: FSEventStreamEventId, onEvent: @escaping @MainActor (GitWatchEvent) -> Void) {
        self.plan = plan
        self.since = since
        self.onEvent = onEvent
    }

    func start() { starts += 1 }
    func stop() { stops += 1 }
    func update(filter: GitWatchFilter) { self.filter = filter }
}

private nonisolated final class ScriptedScanner: GitStatusScanning, @unchecked Sendable {
    private let lock = NSLock()
    private var _scans = 0
    private var _result: GitStatusScanResult
    private var _onScan: (@Sendable (Int) async -> Void)?

    init(_ result: GitStatusScanResult) { _result = result }

    var scans: Int { lock.withLock { _scans } }
    var result: GitStatusScanResult {
        get { lock.withLock { _result } }
        set { lock.withLock { _result = newValue } }
    }
    var onScan: (@Sendable (Int) async -> Void)? {
        get { lock.withLock { _onScan } }
        set { lock.withLock { _onScan = newValue } }
    }

    func scan(atPath path: String) async -> GitStatusScanResult {
        let count = lock.withLock { () -> Int in
            _scans += 1
            return _scans
        }
        await onScan?(count)
        return result
    }

    func diff(atPath path: String, file: String, origPath: String?, untracked: Bool, staged: Bool) async -> GitDiffPeek { .unavailable(nil) }
    func terminateIfRunning() {}
    func terminateAndWaitBriefly() {}
    func waitForPendingTeardownSynchronously() {}
}

/// A source with fakes around it. The event number goes up by one for each
/// time it is read, starting at 100.
@MainActor
private final class WatchingHarness {
    let clock = TestClock()
    let scanner: ScriptedScanner
    let handled = AsyncMailbox<Int>()
    private(set) var watchers: [FakeWatcher] = []
    private(set) var states: [GitStatusPaneState] = []
    private(set) var refreshing: [Bool] = []
    private var nextEventID: FSEventStreamEventId = 100
    private(set) var source: LocalGitStatusSource!

    init(_ result: GitStatusScanResult) {
        scanner = ScriptedScanner(result)
        source = LocalGitStatusSource(
            scanner: scanner,
            watcherFactory: { [unowned self] plan, since, onEvent in
                let watcher = FakeWatcher(plan: plan, since: since, onEvent: onEvent)
                watchers.append(watcher)
                return watcher
            },
            currentEventID: { [unowned self] in
                defer { nextEventID += 1 }
                return nextEventID
            },
            clock: clock)
        source.onScanResultHandledForTesting = { [handled] in handled.put($0) }
    }

    /// Starts at `path` and waits for the first scan.
    func start(path: String = "/repo", paused: Bool = false) async {
        source.start(path: path, paused: paused, onState: { [unowned self] in states.append($0) },
                     onRefreshing: { [unowned self] in refreshing.append($0) })
        if !paused { #expect(await handled.next() != nil) }
    }

    /// Sends a change and lets time pass until its scan is done.
    func scanAfter(_ event: GitWatchEvent) async {
        watchers.last?.onEvent(event)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(1)) == 1)
        #expect(await handled.next() != nil)
    }
}

private nonisolated func scan(branch: String = "main", upstream: String? = nil, changed: [String] = [],
                              plan: GitWatchPlan = repositoryPlan) -> GitStatusScanResult {
    var lines = ["# branch.oid abc", "# branch.head \(branch)"]
    if let upstream { lines += ["# branch.upstream \(upstream)", "# branch.ab +0 -0"] }
    lines += changed.map { "1 .M N... 100644 100644 100644 aaa bbb \($0)" }
    return .snapshot(GitStatusRawScan(
        statusOutput: lines.joined(separator: "\u{0}"), operationMarker: .none, submoduleParentName: nil, isWorktree: false,
        repositoryToplevel: plan.filesRoot, watchPlan: plan))
}

private nonisolated let repositoryPlan = GitWatchPlan.repository(top: "/repo", gitFolder: "/repo/.git", commonFolder: "/repo/.git")
private nonisolated let linkedPlan = GitWatchPlan.repository(top: "/other", gitFolder: "/repo/.git/worktrees/other", commonFolder: "/repo/.git")

@MainActor
struct GitStatusWatchingTests {
    // MARK: What is watched

    @Test func watchesTopGitAndCommonFolderAfterTheFirstScan() async {
        let harness = WatchingHarness(scan(branch: "topic", upstream: "origin/topic", plan: linkedPlan))
        defer { harness.source.stop() }
        await harness.start(path: "/other/sub")
        #expect(harness.watchers.map(\.plan) == [linkedPlan])
        #expect(harness.watchers.last?.starts == 1)
        #expect(harness.watchers.last?.filter == GitWatchFilter(plan: linkedPlan, branch: "topic", upstream: "origin/topic"))
    }

    @Test func streamsStartFromBeforeTheScan() async {
        let harness = WatchingHarness(scan())
        defer { harness.source.stop() }
        await harness.start()
        #expect(harness.watchers.map(\.since) == [100])
    }

    @Test func anEqualPlanKeepsTheStreams() async {
        let harness = WatchingHarness(scan())
        defer { harness.source.stop() }
        await harness.start()
        harness.scanner.result = scan(branch: "topic", upstream: "origin/topic", changed: ["a.txt"])
        await harness.scanAfter(.git)
        #expect(harness.watchers.count == 1)
        #expect(harness.watchers.last?.starts == 1)
        #expect(harness.watchers.last?.stops == 0)
        #expect(harness.watchers.last?.filter == GitWatchFilter(plan: repositoryPlan, branch: "topic", upstream: "origin/topic"))
    }

    @Test func aNewUpstreamCountsAfterUpdate() async throws {
        let harness = WatchingHarness(scan())
        defer { harness.source.stop() }
        await harness.start()
        let ref = "/repo/.git/refs/remotes/origin/main"
        #expect(try #require(harness.watchers.last?.filter).event(path: ref, flags: 0, in: .git) == nil)
        harness.scanner.result = scan(upstream: "origin/main")
        await harness.scanAfter(.git)
        #expect(try #require(harness.watchers.last?.filter).event(path: ref, flags: 0, in: .git) == .git)
    }

    @Test func showingAgainStartsFromTheLastPlan() async {
        let harness = WatchingHarness(scan(upstream: "origin/main"))
        defer { harness.source.stop() }
        await harness.start()
        harness.source.setPaused(true)
        harness.source.setPaused(false)
        // Before the scan has returned.
        #expect(harness.watchers.map(\.plan) == [repositoryPlan, repositoryPlan])
        #expect(harness.watchers.last?.since == 101)
        #expect(harness.watchers.last?.starts == 1)
        #expect(harness.watchers.last?.filter?.upstream == "origin/main")
        #expect(await harness.handled.next() != nil)
        #expect(harness.watchers.count == 2)
        #expect(harness.scanner.scans == 2)
    }

    /// Git may also say this when it can't run, so a later change anywhere in
    /// the checkout has to bring the list back.
    @Test func aPlanStaysWhenGitNamesNoRepositoryAnyMore() async {
        let harness = WatchingHarness(scan(plan: linkedPlan))
        defer { harness.source.stop() }
        await harness.start(path: "/other")
        harness.scanner.result = .notARepository
        await harness.scanAfter(.files)
        #expect(harness.states.last == .notARepository(path: "/other"))
        #expect(harness.watchers.map(\.plan) == [linkedPlan])
        #expect(harness.watchers.first?.stops == 0)
        harness.scanner.result = scan(plan: linkedPlan)
        await harness.scanAfter(.files)
        guard case .snapshot? = harness.states.last else { Issue.record("no snapshot"); return }
    }

    /// A change to the new branch alone, made after git read it and before the
    /// filter knew it, wasn't reported.
    @Test func aNewBranchIsScannedOnceMore() async {
        let harness = WatchingHarness(scan())
        defer { harness.source.stop() }
        await harness.start()
        #expect(!harness.source.hasPendingScanForTesting)
        harness.scanner.result = scan(branch: "topic")
        await harness.scanAfter(.git)
        #expect(harness.source.hasPendingScanForTesting)
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(await harness.handled.next() == 3)
        #expect(!harness.source.hasPendingScanForTesting)
    }

    @Test func aFailedScanKeepsThePlan() async {
        let harness = WatchingHarness(scan())
        defer { harness.source.stop() }
        await harness.start()
        harness.scanner.result = .scanFailed("bad index")
        await harness.scanAfter(.git)
        #expect(harness.watchers.count == 1)
        #expect(harness.watchers.last?.stops == 0)

        let failedFirst = WatchingHarness(.scanFailed("bad index"))
        defer { failedFirst.source.stop() }
        await failedFirst.start()
        #expect(failedFirst.watchers.map(\.plan) == [.folder("/repo")])
    }

    @Test func aNewFolderForgetsTheOldPlan() async {
        let harness = WatchingHarness(scan())
        defer { harness.source.stop() }
        await harness.start()
        harness.scanner.result = scan(plan: linkedPlan)
        harness.source.retarget(path: "/other")
        #expect(harness.watchers.count == 1)
        #expect(harness.watchers.last?.stops == 1)
        #expect(await harness.handled.next() != nil)
        #expect(harness.watchers.last?.plan == linkedPlan)
    }

    @Test func hidingStopsBothStreams() async {
        let harness = WatchingHarness(scan())
        defer { harness.source.stop() }
        await harness.start()
        harness.watchers.last?.onEvent(.files)
        #expect(await harness.clock.waitForSleepers(1))
        harness.source.setPaused(true)
        #expect(harness.watchers.last?.stops == 1)
        #expect(harness.clock.pendingCount == 0)
        // One that was already on its way.
        harness.watchers.last?.onEvent(.git)
        #expect(!harness.source.hasPendingScanForTesting)
        #expect(harness.scanner.scans == 1)
    }

    // MARK: When git is asked

    /// Each scan changes a file in the watched folder, as `core.fsmonitor`
    /// may. A minute of it.
    @Test func aScanThatWakesItsOwnWatcherIsBounded() async {
        let harness = WatchingHarness(scan())
        defer { harness.source.stop() }
        await harness.start()
        harness.scanner.onScan = { [weak harness] _ in await harness?.watchers.last?.onEvent(.files) }
        harness.watchers.last?.onEvent(.files)
        for _ in 0..<600 {
            guard await harness.clock.waitForSleepers(1) else { Issue.record("no scan is due"); return }
            await harness.clock.advance(by: .milliseconds(100))
        }
        #expect(harness.scanner.scans > 5)
        #expect(harness.scanner.scans <= 20)
    }

    /// FSEvents' own latency is 0.15 s, so a busy folder reports this often.
    @Test func gitStatusScansWhileFilesKeepChanging() async {
        let harness = WatchingHarness(scan())
        defer { harness.source.stop() }
        await harness.start()
        for _ in 0..<200 {
            harness.watchers.last?.onEvent(.files)
            guard await harness.clock.waitForSleepers(1) else { Issue.record("no scan is due"); return }
            if await harness.clock.advance(by: .milliseconds(150)) > 0 {
                #expect(await harness.handled.next() != nil)
            }
        }
        #expect(harness.scanner.scans >= 5)
    }

    @Test func aChangeDuringAScanCausesOneMore() async {
        let harness = WatchingHarness(scan())
        defer { harness.source.stop() }
        harness.scanner.onScan = { [weak harness] count in
            if count == 2 { await harness?.watchers.last?.onEvent(.git) }
        }
        await harness.start()
        await harness.scanAfter(.git)
        #expect(await harness.clock.waitForSleepers(1))
        #expect(await harness.clock.advance(by: .seconds(1)) == 1)
        #expect(await harness.handled.next() == 3)
        #expect(!harness.source.hasPendingScanForTesting)
    }

    // MARK: Less work on screen

    @Test func anEqualResultIsNotPublished() async {
        let scanner = ScriptedScanner(scan(changed: ["a.txt"]))
        let content = GitStatusPaneContent(
            directoryPath: "/repo", scanner: scanner,
            watcherFactory: { FakeWatcher(plan: $0, since: $1, onEvent: $2) }, clock: TestClock())
        defer { content.tearDown() }
        content.setUp(visible: true)
        await content.source.refresh()
        guard case .snapshot(let first) = content.state else { Issue.record("no snapshot"); return }
        await content.source.refresh()
        guard case .snapshot(let second) = content.state else { Issue.record("no snapshot"); return }
        #expect(second.updatedAt == first.updatedAt)
        scanner.result = scan(changed: ["a.txt", "b.txt"])
        await content.source.refresh()
        guard case .snapshot(let third) = content.state else { Issue.record("no snapshot"); return }
        #expect(third.unstaged.count == 2)
    }

    @Test func theIndicatorShowsOnlyWhenAsked() async {
        let harness = WatchingHarness(scan())
        defer { harness.source.stop() }
        await harness.start()
        #expect(harness.refreshing == [true, false])
        await harness.scanAfter(.files)
        harness.source.setPaused(true)
        harness.source.setPaused(false)
        #expect(await harness.handled.next() != nil)
        #expect(harness.refreshing == [true, false])
        await harness.source.refresh()
        #expect(harness.refreshing == [true, false, true, false])
    }
}

// MARK: - Real git

private nonisolated enum WatchedGit {
    static func run(_ arguments: [String], in directory: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-c", "user.name=T", "-c", "user.email=t@example.com"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `<root>/main` with one commit and a folder `sub`, and its linked
    /// worktree `<root>/linked`.
    static func repositoryWithWorktree() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("GitStatusWatchingTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let root = StaticFilePathResolver.realPath(url.path) ?? url.path
        let main = root + "/main"
        try FileManager.default.createDirectory(atPath: main + "/sub", withIntermediateDirectories: true)
        _ = try run(["init", "-q", "-b", "main"], in: main)
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: main + "/sub/a.txt"))
        _ = try run(["add", "."], in: main)
        _ = try run(["commit", "-q", "-m", "one"], in: main)
        _ = try run(["worktree", "add", "-q", "-b", "other", root + "/linked"], in: main)
        return root
    }
}

@MainActor
struct GitStatusWatchedFoldersTests {
    @Test(arguments: ["/linked", "/main/sub"])
    func gitStatusWatchesTheGitFolderOfAWorktreeAndOfASubfolder(_ path: String) async throws {
        let root = try await Task.detached { try WatchedGit.repositoryWithWorktree() }.value
        defer { try? FileManager.default.removeItem(atPath: root) }
        var plans: [GitWatchPlan] = []
        let source = LocalGitStatusSource(watcherFactory: { plan, since, onEvent in
            plans.append(plan)
            return FakeWatcher(plan: plan, since: since, onEvent: onEvent)
        }, clock: TestClock())
        var states: [GitStatusPaneState] = []
        source.start(path: root + path, paused: false, onState: { states.append($0) }, onRefreshing: { _ in })
        await source.refresh()
        defer { source.stop() }
        guard case .snapshot? = states.last else { Issue.record("no snapshot: \(states)"); return }
        let target = root + path
        let gitFolder = try await Task.detached { try WatchedGit.run(["rev-parse", "--path-format=absolute", "--git-dir"], in: target) }.value
        let plan = try #require(plans.last)
        // A commit, `git add` or a branch switch changes only this folder.
        #expect(plan.gitRoots.contains { GitWatchPath.relative(gitFolder, to: $0) != nil }, "\(plan), git folder \(gitFolder)")
        #expect(GitWatchPath.relative(target, to: plan.filesRoot) != nil)
        #expect(GitWatchFilter(plan: plan).event(path: gitFolder + "/index", flags: 0, in: .git) == .git)
    }
}

nonisolated struct GitWatchPlanWithoutGitTests {
    @Test func aGitFolderAboveIsWatchedAlthoughGitFailed() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("GitWatchPlanWithoutGitTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        for name in ["repo/.git", "repo/sub/deep", "linked/sub", "plain/sub"] {
            try FileManager.default.createDirectory(at: url.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try Data("gitdir: ../repo/.git/worktrees/linked\n".utf8).write(to: url.appendingPathComponent("linked/.git"))
        let root = try #require(StaticFilePathResolver.realPath(url.path))
        for path in ["/repo", "/repo/sub/deep"] {
            #expect(GitStatusSnapshotBuilder.planWithoutGit(for: root + path)
                == .repository(top: root + "/repo", gitFolder: root + "/repo/.git", commonFolder: root + "/repo/.git"))
        }
        let linked = GitStatusSnapshotBuilder.planWithoutGit(for: root + "/linked/sub")
        #expect(linked.filesRoot == root + "/linked")
        #expect(GitWatchFilter(plan: linked).event(path: root + "/linked/sub/deeper", flags: 0, in: .files) == .files)
        #expect(GitStatusSnapshotBuilder.planWithoutGit(for: root + "/plain/sub") == .folder(root + "/plain/sub"))
        #expect(GitStatusSnapshotBuilder.planWithoutGit(for: root + "/gone") == .folder(root + "/gone"))
    }
}

nonisolated struct GitRepositoryWatcherProcessTests {
    @Test(.enabled(if: SlowTests.enabled, "slow: run with ./build.sh unit --full"))
    func aCommitInALinkedWorktreeIsReported() async throws {
        let root = try WatchedGit.repositoryWithWorktree()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let linked = root + "/linked"
        guard case .snapshot(let raw) = await ProcessGitStatusScanner().scan(atPath: linked) else { Issue.record("no snapshot"); return }
        let events = AsyncMailbox<GitWatchEvent>()
        let watcher = GitRepositoryWatcher(plan: raw.watchPlan, since: FSEventsGetCurrentEventId()) { events.put($0) }
        watcher.update(filter: GitWatchFilter(plan: raw.watchPlan, branch: "other"))
        watcher.start()
        defer { watcher.stop() }
        #expect(watcher.streamCountForTesting == 2)
        // Making the worktree may still be reported; take that out first.
        watcher.flushForTesting()
        await MainActor.run {}
        for _ in events.buffered { _ = await events.next() }
        _ = try WatchedGit.run(["commit", "-q", "--allow-empty", "-m", "two"], in: linked)
        #expect(await events.next { $0 == .git } == .git)
    }
}

/// With `core.fsmonitor` on, each `git status` makes git's helper write below
/// `.git`. The whole chain: real git, real FSEvents and the real source.
@MainActor
struct GitStatusFsmonitorTests {
    @Test(.enabled(if: SlowTests.enabled, "slow: run with ./build.sh unit --full"))
    func aScanWithFsmonitorOnCausesNoOther() async throws {
        let root = try await Task.detached { try WatchedGit.repositoryWithWorktree() }.value
        let main = root + "/main"
        do {
            _ = try await Task.detached { try WatchedGit.run(["config", "core.fsmonitor", "true"], in: main) }.value
            try await expectQuiet(in: main)
        } catch {
            Issue.record(error)
        }
        // The helper outlives the scans, so it is ended by its repository.
        await Task.detached {
            _ = try? WatchedGit.run(["fsmonitor--daemon", "stop"], in: main)
            try? FileManager.default.removeItem(atPath: root)
        }.value
    }

    private func expectQuiet(in main: String) async throws {
        let clock = TestClock()
        var watcher: GitRepositoryWatcher?
        let source = LocalGitStatusSource(watcherFactory: { plan, since, onEvent in
            let made = GitRepositoryWatcher(plan: plan, since: since, onEvent: onEvent)
            watcher = made
            return made
        }, clock: clock)
        var states: [GitStatusPaneState] = []
        source.start(path: main, paused: false, onState: { states.append($0) }, onRefreshing: { _ in })
        defer { source.stop() }
        await source.refresh()
        guard case .snapshot? = states.last else { Issue.record("no snapshot: \(states)"); return }
        let streams = try #require(watcher)
        /// Returns once every change so far has reached the source.
        func deliverChanges() async {
            await Task.detached { streams.flushForTesting() }.value
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
        // Making the repository may still be reported; the next scan answers it.
        await deliverChanges()

        let cookies = main + "/.git/fsmonitor--daemon/cookies"
        for _ in 0..<3 {
            let before = try Self.changeTime(cookies)
            await source.refresh()
            // Without this the test would prove nothing.
            #expect(try Self.changeTime(cookies) != before, "git's helper wrote nothing")
            await deliverChanges()
            #expect(!source.hasPendingScanForTesting, "the scan woke its own watcher")
        }

        // The streams do report what counts.
        try Data("y\n".utf8).write(to: URL(fileURLWithPath: main + "/sub/a.txt"))
        #expect(await clock.waitForSleepers(1))
        #expect(source.hasPendingScanForTesting)
    }

    private nonisolated static func changeTime(_ path: String) throws -> Date {
        try #require(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)
    }
}
