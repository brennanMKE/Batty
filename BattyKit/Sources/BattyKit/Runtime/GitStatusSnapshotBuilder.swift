// GitStatusSnapshotBuilder.swift

import BattyServe
import Foundation

/// A scan ready to show, with what to watch from now on.
nonisolated struct GitStatusBuiltScan: Sendable, Equatable {
    var state: GitStatusPaneState
    var filter: GitWatchFilter
}

/// Turns a raw scan into what a Git Status Pane shows. It parses a list that
/// may be huge and reads the disk, which may not answer, so it runs only in
/// the background: the source and the view never do either.
public nonisolated struct GitStatusSnapshotBuilder: Sendable {
    /// A path with its symlinks resolved.
    var resolveLinks: @Sendable (String) -> String = { GitWorktreeListParser.resolvingLinks($0) }
    var fileExists: @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }

    public init() {}

    /// On a GCD thread: a disk that doesn't answer would hold one of the few
    /// that Swift concurrency has.
    func buildInBackground(_ result: GitStatusScanResult, path: String) async -> GitStatusBuiltScan {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: build(result, path: path))
            }
        }
    }

    func build(_ result: GitStatusScanResult, path: String) -> GitStatusBuiltScan {
        switch result {
        case .notARepository:
            return GitStatusBuiltScan(state: .notARepository(path: path), filter: GitWatchFilter(plan: Self.planWithoutGit(for: path)))
        case .scanFailed(let message):
            return GitStatusBuiltScan(state: .scanFailed(message), filter: GitWatchFilter(plan: Self.planWithoutGit(for: path)))
        case .snapshot(let raw):
            let parsed = GitStatusPorcelainParser.parse(raw.statusOutput)
            return GitStatusBuiltScan(
                state: .snapshot(snapshot(raw, parsed)),
                filter: GitWatchFilter(plan: raw.watchPlan, branch: parsed.branch, upstream: parsed.upstream))
        }
    }

    private func snapshot(_ raw: GitStatusRawScan, _ parsed: GitStatusPorcelainParser.Result) -> GitStatusSnapshot {
        let operationState: GitRepositoryOperationState = switch raw.operationMarker {
        case .none: .none
        case .rebase: .rebase
        case .cherryPick: .cherryPick
        case .merge: .merge(conflictCount: parsed.conflicted.count + parsed.omitted.conflicted)
        }
        return GitStatusSnapshot(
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
            worktrees: worktrees(raw),
            omitted: parsed.omitted
        )
    }

    private func worktrees(_ raw: GitStatusRawScan) -> [GitWorktreeEntry] {
        GitWorktreeListParser.ordered(
            GitWorktreeListParser.parse(raw.worktreeListOutput ?? ""),
            currentPath: raw.repositoryToplevel, resolve: resolveLinks
        ).map { worktree in
            var checked = worktree
            checked.folderIsMissing = worktree.isPrunable && !fileExists(worktree.path)
            return checked
        }
    }

    /// What to watch when git named no repository. If a `.git` is there all
    /// the same, git itself may have failed (an Xcode license that isn't
    /// accepted yet), so any change in that checkout asks again.
    static func planWithoutGit(for path: String) -> GitWatchPlan {
        let folder = StaticFilePathResolver.realPath(path) ?? path
        var top = folder
        while top.hasPrefix("/") {
            if let gitFolder = StaticFilePathResolver.realPath((top as NSString).appendingPathComponent(".git")) {
                return .repository(top: top, gitFolder: gitFolder, commonFolder: gitFolder)
            }
            if top == "/" { break }
            top = (top as NSString).deletingLastPathComponent
        }
        return .folder(folder)
    }
}
