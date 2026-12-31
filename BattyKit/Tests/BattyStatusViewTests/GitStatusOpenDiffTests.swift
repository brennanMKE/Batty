// GitStatusOpenDiffTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Answers a diff with the group it was asked for. The staged one can be held
/// until the test releases it.
private final class GroupDiffSource: GitStatusSource {
    var holdsStaged = false
    private var held: CheckedContinuation<Void, Never>?
    private let asked = AsyncMailbox<Bool>()
    private var onState: (@MainActor (GitStatusPaneState) -> Void)?

    func start(path: String, paused: Bool, onState: @escaping @MainActor (GitStatusPaneState) -> Void,
               onRefreshing: @escaping @MainActor (Bool) -> Void) {
        self.onState = onState
    }
    func setPaused(_ paused: Bool) {}
    func refresh() async {}
    func retarget(path: String) {}
    func stop() {}

    func diff(atPath path: String, entry: GitStatusFileEntry, staged: Bool) async -> GitDiffPeek {
        if staged, holdsStaged {
            await withCheckedContinuation { continuation in
                held = continuation
                asked.put(true)
            }
        }
        return .text((staged ? "staged " : "unstaged ") + entry.path, truncated: false)
    }

    func waitUntilHeld() async -> Bool { await asked.next() != nil }

    func release() {
        held?.resume()
        held = nil
    }

    func deliver(_ state: GitStatusPaneState) { onState?(state) }
}

/// Holds every diff until the test answers it.
private final class HeldDiffSource: GitStatusSource {
    /// The number of each read, as it starts.
    let asked = AsyncMailbox<Int>()
    private(set) var entries: [GitStatusFileEntry] = []
    private var held: CheckedContinuation<String, Never>?
    private var onState: (@MainActor (GitStatusPaneState) -> Void)?

    func start(path: String, paused: Bool, onState: @escaping @MainActor (GitStatusPaneState) -> Void,
               onRefreshing: @escaping @MainActor (Bool) -> Void) {
        self.onState = onState
    }
    func setPaused(_ paused: Bool) {}
    func refresh() async {}
    func retarget(path: String) {}
    func stop() { answer("") }

    func diff(atPath path: String, entry: GitStatusFileEntry, staged: Bool) async -> GitDiffPeek {
        #expect(held == nil, "two reads at once")
        entries.append(entry)
        let text = await withCheckedContinuation { continuation in
            held = continuation
            asked.put(entries.count)
        }
        return .text(text, truncated: false)
    }

    func answer(_ text: String) {
        held?.resume(returning: text)
        held = nil
    }

    func deliver(_ state: GitStatusPaneState) { onState?(state) }
}

/// One changed file, and whatever diff text the test sets.
private nonisolated final class DiffTextScanner: GitStatusScanning, @unchecked Sendable {
    private let lock = NSLock()
    private var _diffText = "old"
    var diffText: String {
        get { lock.withLock { _diffText } }
        set { lock.withLock { _diffText = newValue } }
    }

    func scan(atPath path: String) async -> GitStatusScanResult {
        .snapshot(GitStatusRawScan(
            statusOutput: "# branch.head main\u{0}1 .M N... 100644 100644 100644 aaa bbb a.txt\u{0}",
            operationMarker: .none, submoduleParentName: nil, isWorktree: false, repositoryToplevel: "/repo"))
    }
    func diff(atPath path: String, file: String, origPath: String?, untracked: Bool, staged: Bool) async -> GitDiffPeek {
        .text(diffText, truncated: false)
    }
    func terminateIfRunning() {}
    func terminateAndWaitBriefly() {}
    func waitForPendingTeardownSynchronously() {}

    /// A shown Pane after its first scan.
    @MainActor func content() async -> GitStatusPaneContent {
        let content = GitStatusPaneContent(directoryPath: "/repo", scanner: self,
                                           watcherFactory: { _, _, _ in IdleWatcher() }, clock: TestClock())
        content.setUp(visible: true)
        await content.source.refresh()
        return content
    }
}

private nonisolated final class IdleWatcher: GitStatusWatching, Sendable {
    func start() {}
    func stop() {}
    func update(filter: GitWatchFilter) {}
}

@MainActor
struct GitStatusOpenDiffTests {
    private let entry = GitStatusFileEntry(path: "a.txt", statusKind: .modified)

    private func makeContent() -> (GitStatusPaneContent, GroupDiffSource) {
        let source = GroupDiffSource()
        let content = GitStatusPaneContent(directoryPath: "/repo", source: source)
        content.setUp(visible: true)
        source.deliver(.snapshot(GitStatusSnapshot(repoName: "repo", repositoryToplevel: "/repo", staged: [entry], unstaged: [entry])))
        return (content, source)
    }

    @Test func aFileWithStagedAndUnstagedChangesShowsBothDiffs() async throws {
        let (content, _) = makeContent()
        defer { content.tearDown() }
        guard case .snapshot(let snapshot) = content.state else { Issue.record("no snapshot"); return }
        let staged = try #require(snapshot.staged.first), unstaged = try #require(snapshot.unstaged.first)
        content.selectEntry(staged, staged: true)
        await content.diffTaskForTesting?.value
        #expect(content.diffText == "staged a.txt")
        #expect(content.isSelected(staged, staged: true))
        #expect(!content.isSelected(unstaged, staged: false))
        content.selectEntry(unstaged, staged: false)
        await content.diffTaskForTesting?.value
        #expect(content.diffText == "unstaged a.txt")
    }

    @Test func aClickOnTheOtherGroupSwitchesInsteadOfClosing() async {
        let (content, _) = makeContent()
        defer { content.tearDown() }
        content.selectEntry(entry, staged: false)
        await content.diffTaskForTesting?.value
        content.selectEntry(entry, staged: true)
        #expect(content.isSelected(entry, staged: true))
        #expect(!content.isSelected(entry, staged: false))
        #expect(content.isDiffLoading)
        #expect(content.diffPeek == nil)
        await content.diffTaskForTesting?.value
        #expect(content.diffText == "staged a.txt")
    }

    @Test(arguments: [true, false])
    func aSecondClickOnTheSameRowCloses(_ staged: Bool) async {
        let (content, _) = makeContent()
        defer { content.tearDown() }
        content.selectEntry(entry, staged: staged)
        await content.diffTaskForTesting?.value
        content.selectEntry(entry, staged: staged)
        #expect(content.selection == nil)
        #expect(content.diffPeek == nil)
        #expect(!content.isDiffLoading)
    }

    @Test func aLateDiffOfTheOtherGroupIsDropped() async {
        let (content, source) = makeContent()
        defer { content.tearDown() }
        source.holdsStaged = true
        content.selectEntry(entry, staged: true)
        let late = content.diffTaskForTesting
        #expect(await source.waitUntilHeld())
        content.selectEntry(entry, staged: false)
        await content.diffTaskForTesting?.value
        source.release()
        await late?.value
        #expect(content.diffText == "unstaged a.txt")
    }

    // MARK: The open diff follows

    private func makeFollowing(_ unstaged: [GitStatusFileEntry]? = nil) -> (GitStatusPaneContent, HeldDiffSource) {
        let source = HeldDiffSource()
        let content = GitStatusPaneContent(directoryPath: "/repo", source: source)
        content.setUp(visible: true)
        source.deliver(state(unstaged ?? [entry]))
        return (content, source)
    }

    private func state(staged: [GitStatusFileEntry] = [], _ unstaged: [GitStatusFileEntry]) -> GitStatusPaneState {
        .snapshot(GitStatusSnapshot(repoName: "repo", repositoryToplevel: "/repo", staged: staged, unstaged: unstaged))
    }

    /// Opens the row and answers its first read.
    private func openRow(_ content: GitStatusPaneContent, _ source: HeldDiffSource, showing text: String) async {
        content.selectEntry(entry, staged: false)
        #expect(await source.asked.next() != nil)
        let read = content.diffTaskForTesting
        source.answer(text)
        await read?.value
        #expect(content.diffText == text)
    }

    @Test func anOpenDiffFollowsTheNextScan() async throws {
        let scanner = DiffTextScanner()
        let content = await scanner.content()
        defer { content.tearDown() }
        guard case .snapshot(let snapshot) = content.state else { Issue.record("no snapshot"); return }
        content.selectEntry(try #require(snapshot.unstaged.first), staged: false)
        await content.diffTaskForTesting?.value
        #expect(content.diffText == "old")
        scanner.diffText = "new"
        await content.source.refresh()
        await content.diffTaskForTesting?.value
        #expect(content.diffText == "new")
    }

    @Test func aDiffLoadingWhileTheSessionIsSwitchedAwayDoesNotSpinForGood() async throws {
        let content = await DiffTextScanner().content()
        defer { content.tearDown() }
        guard case .snapshot(let snapshot) = content.state else { Issue.record("no snapshot"); return }
        content.selectEntry(try #require(snapshot.unstaged.first), staged: false)
        content.setVisible(false)
        content.setVisible(true)
        await content.source.refresh()
        await content.diffTaskForTesting?.value
        #expect(!content.isDiffLoading)
        #expect(content.diffText == "old")
    }

    @Test func theOldDiffStaysWhileTheNewOneLoads() async {
        let (content, source) = makeFollowing()
        defer { content.tearDown() }
        await openRow(content, source, showing: "old")
        source.deliver(state([entry]))
        #expect(await source.asked.next() == 2)
        #expect(content.diffText == "old")
        #expect(!content.isDiffLoading)
        let read = content.diffTaskForTesting
        source.answer("new")
        await read?.value
        #expect(content.diffText == "new")
    }

    @Test func anEqualDiffIsNotWritten() async {
        let (content, source) = makeFollowing()
        defer { content.tearDown() }
        await openRow(content, source, showing: "old")
        nonisolated(unsafe) var changed = false
        withObservationTracking {
            _ = (content.state, content.selection, content.diffPeek, content.isDiffLoading)
        } onChange: { changed = true }
        source.deliver(state([entry]))
        #expect(await source.asked.next() == 2)
        let read = content.diffTaskForTesting
        source.answer("old")
        await read?.value
        #expect(!changed)
    }

    @Test func theDiffClosesWhenItsRowIsGone() async {
        let (content, source) = makeFollowing()
        defer { content.tearDown() }
        await openRow(content, source, showing: "old")
        source.deliver(state(staged: [entry], []))
        #expect(content.selection == nil)
        #expect(content.diffPeek == nil)
        #expect(content.diffTaskForTesting == nil)
    }

    /// A failed scan has no rows to look in.
    @Test func aFailedScanKeepsTheRowForTheNextOne() async {
        let (content, source) = makeFollowing()
        defer { content.tearDown() }
        await openRow(content, source, showing: "old")
        source.deliver(.scanFailed("bad index"))
        #expect(content.diffTaskForTesting == nil)
        #expect(content.isSelected(entry, staged: false))
        source.deliver(state([entry]))
        #expect(await source.asked.next() == 2)
        source.answer("new")
    }

    @Test func theDiffStaysWhenOnlyTheKindChanges() async {
        let (content, source) = makeFollowing()
        defer { content.tearDown() }
        await openRow(content, source, showing: "old")
        let deleted = GitStatusFileEntry(path: entry.path, statusKind: .deleted)
        source.deliver(state([deleted]))
        #expect(content.isSelected(deleted, staged: false))
        #expect(content.diffText == "old")
        #expect(await source.asked.next() == 2)
        #expect(source.entries.last == deleted)
        source.answer("new")
    }

    @Test func aScanDuringAReadAsksOnceMore() async {
        let (content, source) = makeFollowing()
        defer { content.tearDown() }
        content.selectEntry(entry, staged: false)
        #expect(await source.asked.next() == 1)
        let reads = content.diffTaskForTesting
        for _ in 0..<3 { source.deliver(state([entry])) }
        source.answer("first")
        #expect(await source.asked.next() == 2)
        #expect(content.diffText == "first")
        #expect(!content.isDiffLoading)
        source.answer("second")
        await reads?.value
        #expect(content.diffText == "second")
        #expect(source.entries.count == 2)
        #expect(content.diffTaskForTesting == nil)
    }

    /// Every read takes longer than the time between two scans.
    @Test func quickScansNeverStarveASlowDiff() async {
        let (content, source) = makeFollowing()
        defer { content.tearDown() }
        content.selectEntry(entry, staged: false)
        #expect(await source.asked.next() == 1)
        for number in 1...5 {
            source.deliver(state([entry]))
            source.deliver(state([entry]))
            source.answer("diff \(number)")
            #expect(await source.asked.next() == number + 1)
            #expect(content.diffText == "diff \(number)")
        }
        source.answer("last")
    }

    @Test func showingAgainAsksForADiffThatNeverCame() async {
        let (content, source) = makeFollowing()
        defer { content.tearDown() }
        content.selectEntry(entry, staged: false)
        #expect(await source.asked.next() == 1)
        let late = content.diffTaskForTesting
        content.setVisible(false)
        source.answer("late")
        await late?.value
        #expect(content.diffPeek == nil)
        content.setVisible(true)
        #expect(await source.asked.next() == 2)
        let read = content.diffTaskForTesting
        source.answer("new")
        await read?.value
        #expect(content.diffText == "new")
        #expect(!content.isDiffLoading)
    }
}
