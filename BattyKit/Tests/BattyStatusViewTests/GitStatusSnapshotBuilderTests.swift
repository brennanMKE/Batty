// GitStatusSnapshotBuilderTests.swift

@testable import BattyHostTestSupport
import BelfryProtocol
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

private nonisolated struct FixedScanner: GitStatusScanning {
    let result: GitStatusScanResult

    func scan(atPath path: String) async -> GitStatusScanResult { result }
    func diff(atPath path: String, file: String, origPath: String?, untracked: Bool, staged: Bool) async -> GitDiffPeek { .unavailable(nil) }
    func terminateIfRunning() {}
    func terminateAndWaitBriefly() {}
    func waitForPendingTeardownSynchronously() {}
}

private nonisolated final class NoWatcher: GitStatusWatching, Sendable {
    func start() {}
    func stop() {}
    func update(filter: GitWatchFilter) {}
}

/// Records each question asked of the disk and whether it came from the main
/// thread. The first one can be held until the test opens the gate.
private nonisolated final class DiskLog: @unchecked Sendable {
    let entered = AsyncMailbox<String>()
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var holdsNext: Bool
    private var _paths: [String] = []
    private var _onMain = false

    init(holdsFirst: Bool = false) { holdsNext = holdsFirst }

    var paths: [String] { lock.withLock { _paths } }
    var wasOnMain: Bool { lock.withLock { _onMain } }

    func ask(_ path: String) {
        let holds = lock.withLock { () -> Bool in
            _paths.append(path)
            if Thread.isMainThread { _onMain = true }
            defer { holdsNext = false }
            return holdsNext
        }
        entered.put(path)
        // The bound only ends a run that already failed.
        if holds { _ = gate.wait(timeout: .now() + TestBounds.hangGuard) }
    }

    func open() { gate.signal() }
}

@MainActor
struct GitStatusSnapshotBuilderTests {
    private nonisolated static let worktreeList = [
        "worktree /repos/main", "HEAD abc", "branch refs/heads/main", "",
        "worktree /repos/gone", "HEAD abc", "detached", "prunable gitdir file points to non-existent location", "",
        "worktree /repos/there", "HEAD abc", "detached", "prunable", "",
        "worktree /repos/fine", "HEAD abc", "detached", "", "",
    ].joined(separator: "\u{0}")

    private nonisolated static func scan(_ records: [String] = [], marker: GitOperationMarker = .none) -> GitStatusScanResult {
        .snapshot(GitStatusRawScan(
            statusOutput: (["# branch.head main"] + records).joined(separator: "\u{0}"), operationMarker: marker,
            submoduleParentName: nil, isWorktree: false, repositoryToplevel: "/repos/main", worktreeListOutput: worktreeList))
    }

    private func builder(links: DiskLog = DiskLog(), files: DiskLog = DiskLog()) -> GitStatusSnapshotBuilder {
        var builder = GitStatusSnapshotBuilder()
        builder.resolveLinks = { links.ask($0); return $0 }
        builder.fileExists = { files.ask($0); return $0 == "/repos/there" }
        return builder
    }

    private func source(_ builder: GitStatusSnapshotBuilder) -> LocalGitStatusSource {
        LocalGitStatusSource(scanner: FixedScanner(result: Self.scan()), snapshotBuilder: builder,
                             watcherFactory: { _, _, _ in NoWatcher() }, clock: TestClock())
    }

    @Test func nothingIsParsedOnTheMainThread() async {
        let links = DiskLog()
        let source = self.source(builder(links: links))
        defer { source.stop() }
        var states: [GitStatusPaneState] = []
        source.start(path: "/repos/main", paused: false, onState: { states.append($0) }, onRefreshing: { _ in })
        await source.refresh()
        guard case .snapshot(let snapshot)? = states.last else { Issue.record("no snapshot"); return }
        #expect(snapshot.worktrees.first?.isCurrent == true)
        #expect(links.paths.contains("/repos/gone"))
        #expect(!links.wasOnMain)
    }

    @Test func aHeldLinkReadDoesNotHoldTheMainActor() async {
        let links = DiskLog(holdsFirst: true)
        let source = self.source(builder(links: links))
        defer { source.stop() }
        let states = AsyncMailbox<GitStatusPaneState>()
        source.start(path: "/repos/main", paused: false, onState: { states.put($0) }, onRefreshing: { _ in })
        #expect(await links.entered.next() != nil)
        // The disk doesn't answer, and this still runs.
        #expect(states.buffered.isEmpty)
        #expect(source.handledScanResultCount == 0)
        links.open()
        guard case .snapshot? = await states.next() else { Issue.record("no snapshot"); return }
    }

    @Test func hidingWhileItIsBuiltDropsTheResult() async {
        let links = DiskLog(holdsFirst: true)
        let source = self.source(builder(links: links))
        defer { source.stop() }
        var states: [GitStatusPaneState] = []
        let handled = AsyncMailbox<Int>()
        source.onScanResultHandledForTesting = { handled.put($0) }
        source.start(path: "/repos/main", paused: false, onState: { states.append($0) }, onRefreshing: { _ in })
        #expect(await links.entered.next() != nil)
        source.setPaused(true)
        links.open()
        #expect(await handled.next() == 1)
        #expect(states.isEmpty)
    }

    @Test func aMergeCountsEveryConflict() {
        let records = (0..<GitService.maxListEntries + 5).map {
            "u UU N... 100644 100644 100644 100644 aaa bbb ccc \($0)"
        }
        guard case .snapshot(let snapshot) = builder().build(Self.scan(records, marker: .merge), path: "/repos/main").state else {
            Issue.record("no snapshot")
            return
        }
        #expect(snapshot.operationState == .merge(conflictCount: GitService.maxListEntries + 5))
        #expect(snapshot.conflicted.count == GitService.maxListEntries)
        #expect(snapshot.omitted == GitStatusOmittedCounts(conflicted: 5))
    }

    // MARK: Prunable worktrees

    private func worktrees(files: DiskLog) -> [GitWorktreeEntry] {
        guard case .snapshot(let snapshot) = builder(files: files).build(Self.scan(), path: "/repos/main").state else { return [] }
        return snapshot.worktrees
    }

    @Test func aPrunableWorktreesFolderIsCheckedOnce() {
        let files = DiskLog()
        let worktrees = self.worktrees(files: files)
        #expect(files.paths.sorted() == ["/repos/gone", "/repos/there"])
        #expect(worktrees.filter(\.folderIsMissing).map(\.path) == ["/repos/gone"])
    }

    @Test func aWorktreeThatIsNotPrunableIsNotChecked() {
        let files = DiskLog()
        let fine = worktrees(files: files).first { $0.path == "/repos/fine" }
        #expect(fine?.folderIsMissing == false)
        #expect(!files.paths.contains("/repos/fine"))
        #expect(!files.paths.contains("/repos/main"))
    }

    @Test func theCheckIsOffTheMainThread() async {
        let files = DiskLog()
        let source = self.source(builder(files: files))
        defer { source.stop() }
        source.start(path: "/repos/main", paused: false, onState: { _ in }, onRefreshing: { _ in })
        await source.refresh()
        #expect(files.paths.contains("/repos/gone"))
        #expect(!files.wasOnMain)
    }
}
