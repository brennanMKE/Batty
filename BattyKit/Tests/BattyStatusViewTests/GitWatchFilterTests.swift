// GitWatchFilterTests.swift

import CoreServices
import Foundation
import Testing
@testable import BattyKit

nonisolated struct GitWatchFilterTests {
    /// A linked worktree inside the main checkout, on `feature/one`.
    private static let linked = GitWatchFilter(
        plan: .repository(top: "/r/wt/a", gitFolder: "/r/.git/worktrees/a", commonFolder: "/r/.git"),
        branch: "feature/one", upstream: "origin/feature/one")
    private static let plain = GitWatchFilter(
        plan: .repository(top: "/r", gitFolder: "/r/.git", commonFolder: "/r/.git"), branch: "main", upstream: "origin/main")

    private func git(_ filter: GitWatchFilter, _ path: String, _ flags: Int = kFSEventStreamEventFlagItemModified) -> Bool {
        filter.event(path: path, flags: FSEventStreamEventFlags(flags), in: .git) == .git
    }

    private func files(_ filter: GitWatchFilter, _ path: String, _ flags: Int = 0) -> Bool {
        filter.event(path: path, flags: FSEventStreamEventFlags(flags), in: .files) == .files
    }

    @Test(arguments: ["index", "HEAD", "MERGE_HEAD", "CHERRY_PICK_HEAD", "rebase-merge", "rebase-apply", "config.worktree"])
    func theOwnIndexAndHeadCount(_ name: String) {
        #expect(git(Self.linked, "/r/.git/worktrees/a/" + name))
        #expect(git(Self.plain, "/r/.git/" + name))
    }

    @Test func anotherWorktreesIndexDoesNotCount() {
        #expect(!git(Self.linked, "/r/.git/worktrees/b/index"))
        #expect(!git(Self.plain, "/r/.git/worktrees/a/index"))
        #expect(!git(Self.linked, "/r/.git/index"))
        #expect(!git(Self.linked, "/r/.git/worktrees/ab/index"))
    }

    @Test func anotherWorktreesHeadCounts() {
        for name in ["HEAD", "gitdir", "locked"] {
            #expect(git(Self.linked, "/r/.git/worktrees/b/" + name))
        }
        #expect(git(Self.linked, "/r/.git/HEAD"))
        #expect(git(Self.plain, "/r/.git/worktrees/b", kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsDir))
        #expect(git(Self.plain, "/r/.git/worktrees/b", kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsDir))
        #expect(!git(Self.plain, "/r/.git/worktrees/b", kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemIsDir))
        #expect(!git(Self.plain, "/r/.git/worktrees/b/ORIG_HEAD"))
    }

    @Test func onlyTheOwnBranchAndItsUpstreamCount() {
        #expect(git(Self.plain, "/r/.git/refs/heads/main"))
        #expect(git(Self.plain, "/r/.git/refs/remotes/origin/main"))
        #expect(!git(Self.plain, "/r/.git/refs/heads/feature/one"))
        #expect(!git(Self.plain, "/r/.git/refs/remotes/origin/feature/one"))
        #expect(!git(Self.plain, "/r/.git/refs/tags/main"))
        let detached = GitWatchFilter(plan: Self.plain.plan)
        #expect(!git(detached, "/r/.git/refs/heads/main"))
        let localUpstream = GitWatchFilter(plan: Self.plain.plan, branch: "topic", upstream: "main")
        #expect(git(localUpstream, "/r/.git/refs/heads/main"))
    }

    @Test func aBranchNameWithSlashesMatchesWhole() {
        #expect(git(Self.linked, "/r/.git/refs/heads/feature/one"))
        #expect(!git(Self.linked, "/r/.git/refs/heads/feature"))
        #expect(!git(Self.linked, "/r/.git/refs/heads/one"))
        #expect(!git(Self.linked, "/r/.git/refs/heads/feature/one/more"))
    }

    @Test func stashPackedRefsAndReftableCount() {
        for name in ["refs/stash", "packed-refs", "reftable/tables.list", "config", "info/exclude"] {
            #expect(git(Self.linked, "/r/.git/" + name), "\(name)")
        }
        #expect(git(Self.linked, "/r/.git/worktrees/a/reftable/tables.list"))
    }

    @Test func lockFilesNeverCount() {
        for name in ["index.lock", "HEAD.lock", "config.lock", "refs/heads/main.lock", "packed-refs.lock",
                     "reftable/tables.list.lock", "worktrees/a/HEAD.lock", "modules/sub/index.lock", "modules/sub/refs/heads/main.lock"] {
            #expect(!git(Self.plain, "/r/.git/" + name), "\(name)")
        }
    }

    @Test func objectsAndLogsNeverCount() {
        for name in ["objects/ab/cdef", "logs/HEAD", "logs/refs/heads/main", "lfs/objects/x", "hooks/pre-commit", "FETCH_HEAD",
                     "COMMIT_EDITMSG", "gc.log", "modules/sub/objects/ab/cdef", "modules/sub/logs/HEAD", "modules/sub/logs/refs/heads/main"] {
            #expect(!git(Self.plain, "/r/.git/" + name), "\(name)")
        }
    }

    @Test func theFsmonitorFolderNeverCounts() {
        #expect(!git(Self.plain, "/r/.git/fsmonitor--daemon/cookies/1-2"))
        #expect(!git(Self.plain, "/r/.git/fsmonitor--daemon.ipc"))
        #expect(!git(Self.linked, "/r/.git/worktrees/a/fsmonitor--daemon/cookies/1-2"))
        #expect(!files(Self.plain, "/r/.git/fsmonitor--daemon/cookies/"))
        #expect(!files(Self.plain, "/r/nested/.git/fsmonitor--daemon/cookies/"))
    }

    @Test func aSubmodulesHeadCounts() {
        for name in ["sub/HEAD", "sub/index", "sub/refs/heads/main", "vendor/lib/HEAD", "vendor/lib/index"] {
            #expect(git(Self.plain, "/r/.git/modules/" + name), "\(name)")
        }
        #expect(!git(Self.plain, "/r/.git/modules/sub/FETCH_HEAD"))
    }

    @Test func aNestedRepositorysObjectsDoNotCount() {
        for name in ["objects/ab/", "logs/refs/", "lfs/tmp/"] {
            #expect(!files(Self.plain, "/r/nested/.git/" + name), "\(name)")
        }
        #expect(files(Self.plain, "/r/nested/.git/"))
        #expect(files(Self.plain, "/r/nested/objects/"))
        #expect(files(Self.plain, "/r/"))
        #expect(!files(Self.plain, "/r/.git/"))
    }

    @Test(arguments: [kFSEventStreamEventFlagUserDropped, kFSEventStreamEventFlagKernelDropped,
                      kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagRootChanged])
    func droppedEventsAlwaysCount(_ flag: Int) {
        #expect(git(Self.plain, "/r/.git/objects/ab", flag))
        #expect(files(Self.plain, "/", flag))
        #expect(files(GitWatchFilter(plan: .folder("/home")), "/", flag))
    }

    @Test func theEndOfTheHistoryDoesNotCount() {
        #expect(!git(Self.plain, "/r/.git/HEAD", kFSEventStreamEventFlagHistoryDone))
        #expect(!files(Self.plain, "/r/", kFSEventStreamEventFlagHistoryDone))
    }

    @Test func outsideARepositoryOnlyTheFolderAndItsGitCount() {
        let filter = GitWatchFilter(plan: .folder("/home"))
        #expect(files(filter, "/home/"))
        #expect(files(filter, "/home/.git/"))
        #expect(!files(filter, "/home/.git/objects/"))
        #expect(!files(filter, "/home/Library/"))
        #expect(!files(filter, "/home/Library/", kFSEventStreamEventFlagMustScanSubDirs))
    }

    @Test func thePlanLeavesTheGitFoldersToTheirOwnStream() {
        #expect(Self.plain.plan.filesExclusions == ["/r/.git"])
        #expect(Self.plain.plan.gitRoots == ["/r/.git"])
        #expect(Self.linked.plan.filesExclusions.isEmpty)
        #expect(Self.linked.plan.gitRoots == ["/r/.git"])
        let apart = GitWatchPlan.repository(top: "/w", gitFolder: "/own", commonFolder: "/common")
        #expect(apart.gitRoots == ["/common", "/own"])
        #expect(GitWatchPlan.folder("/home").gitRoots.isEmpty)
        for plan in [Self.plain.plan, Self.linked.plan, apart] { #expect(plan.gitExclusions.count <= 8) }
    }
}
