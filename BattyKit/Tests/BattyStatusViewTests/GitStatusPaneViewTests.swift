// GitStatusPaneViewTests.swift

import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
struct GitStatusPaneViewTests {
    private let source = FakeGitStatusSource()

    private func show(_ state: GitStatusPaneState, _ read: (HeaderSnapshot) async throws -> Void) async rethrows {
        let content = GitStatusPaneContent(directoryPath: "/tmp/plain-folder", source: source)
        content.setUp(visible: true)
        source.deliver(state)
        let snapshot = HeaderSnapshot(GitStatusPaneView(content: content), size: CGSize(width: 600, height: 400))
        defer { snapshot.probe.tearDown(); content.tearDown() }
        await snapshot.probe.settleConverged()
        try await read(snapshot)
    }

    private func snapshot(worktrees: [String]) -> GitStatusPaneState {
        .snapshot(GitStatusSnapshot(
            repoName: "repo", repositoryToplevel: "/repo", branch: "main", detachedSHA: nil, ahead: 0, behind: 0, hasUpstream: false,
            stashCount: 0, submoduleParentName: nil, isWorktree: false, operationState: .none, conflicted: [], staged: [], unstaged: [],
            untracked: [], worktrees: worktrees.map { GitWorktreeEntry(path: $0, branch: "main", isCurrent: $0 == "/repo") }))
    }

    @Test func aSingleCheckoutHasNoWorktreesGroup() async {
        let clean = "Nothing to show \u{2014} working tree clean."
        await show(snapshot(worktrees: ["/repo"])) { shown in
            await shown.wait { shown.text(clean) != nil }
            #expect(shown.text("Worktrees (1)") == nil, "\(shown.texts)")
        }
        await show(snapshot(worktrees: ["/repo", "/linked"])) { shown in
            await shown.wait { shown.text("Worktrees (2)") != nil }
        }
    }

    @Test func aFolderWithoutARepositoryIsNamed() async {
        await show(.notARepository(path: "/tmp/plain-folder")) { shown in
            await shown.wait { shown.text("Not a Git Repository") != nil && shown.text("/tmp/plain-folder") != nil }
        }
    }
}
