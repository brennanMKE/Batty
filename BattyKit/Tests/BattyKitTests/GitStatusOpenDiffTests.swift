// GitStatusOpenDiffTests.swift

import Foundation
import Testing
@testable import BattyKit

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
}
