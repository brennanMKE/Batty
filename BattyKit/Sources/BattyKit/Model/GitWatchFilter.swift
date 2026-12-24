// GitWatchFilter.swift

import CoreServices
import Foundation

public nonisolated enum GitWatchEvent: Sendable, Equatable {
    /// Git's own state changed: a commit, `git add`, a branch switch.
    case git
    /// Something changed in the working tree.
    case files
}

public nonisolated enum GitWatchStream: Sendable, Equatable {
    case files
    case git
}

/// Which file system changes call for a scan. In the git folders only named
/// files count, so nothing else that git or a tool writes there, now or in a
/// later version, can make a scan cause the next one.
public nonisolated struct GitWatchFilter: Sendable, Equatable {
    public var plan: GitWatchPlan
    public var branch: String?
    /// As `git status` prints it: `origin/main`, or `main` for a local one.
    public var upstream: String?

    public init(plan: GitWatchPlan, branch: String? = nil, upstream: String? = nil) {
        self.plan = plan
        self.branch = branch
        self.upstream = upstream
    }

    public func event(path rawPath: String, flags: FSEventStreamEventFlags, in stream: GitWatchStream) -> GitWatchEvent? {
        func has(_ flag: Int) -> Bool { flags & FSEventStreamEventFlags(flag) != 0 }
        if has(kFSEventStreamEventFlagHistoryDone) { return nil }
        let whole: GitWatchEvent = stream == .git ? .git : .files
        if has(kFSEventStreamEventFlagUserDropped) || has(kFSEventStreamEventFlagKernelDropped)
            || has(kFSEventStreamEventFlagRootChanged) {
            return whole
        }
        let path = GitWatchPath.trimmed(rawPath)
        let everythingBelow = has(kFSEventStreamEventFlagMustScanSubDirs)
        switch plan {
        case .folder(let folder):
            let gitFolder = folder == "/" ? "/.git" : folder + "/.git"
            if path == folder || path == gitFolder { return .files }
            return everythingBelow && GitWatchPath.relative(folder, to: path) != nil ? .files : nil
        case .repository(_, let gitFolder, let commonFolder):
            if everythingBelow { return whole }
            switch stream {
            case .files:
                return countsInFiles(path) ? .files : nil
            case .git:
                if let own = GitWatchPath.relative(path, to: gitFolder), countsAsOwn(own) { return .git }
                if let common = GitWatchPath.relative(path, to: commonFolder), countsAsCommon(common, flags: flags) { return .git }
                return nil
            }
        }
    }

    private func countsInFiles(_ path: String) -> Bool {
        if plan.filesExclusions.contains(where: { GitWatchPath.relative(path, to: $0) != nil }) { return false }
        let relative = GitWatchPath.relative(path, to: plan.filesRoot) ?? path
        let parts = relative.split(separator: "/")
        guard let nested = parts.firstIndex(of: ".git"), nested + 1 < parts.count else { return true }
        return !["objects", "logs", "lfs", "fsmonitor--daemon"].contains(parts[nested + 1])
    }

    private func countsAsOwn(_ name: String) -> Bool {
        switch name {
        case "index", "HEAD", "MERGE_HEAD", "CHERRY_PICK_HEAD", "rebase-merge", "rebase-apply", "config.worktree":
            return true
        default:
            return Self.isReftable(name)
        }
    }

    private func countsAsCommon(_ name: String, flags: FSEventStreamEventFlags) -> Bool {
        if name.hasSuffix(".lock") { return false }
        // The main worktree's `HEAD` is on the Worktrees list.
        if ["HEAD", "refs/stash", "packed-refs", "config", "info/exclude"].contains(name) || Self.isReftable(name) { return true }
        if let branch, name == "refs/heads/" + branch { return true }
        if let upstream, name == "refs/remotes/" + upstream || name == "refs/heads/" + upstream { return true }
        let parts = name.split(separator: "/")
        switch parts.first {
        case "worktrees" where parts.count == 2:
            let comesOrGoes = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                | kFSEventStreamEventFlagItemRenamed
            return flags & FSEventStreamEventFlags(comesOrGoes) != 0
        case "worktrees" where parts.count == 3:
            return ["HEAD", "gitdir", "locked"].contains(parts[2])
        case "worktrees" where parts.count > 3:
            return Self.isReftable(parts[2...].joined(separator: "/"))
        case "modules":
            return countsInSubmodule(parts.dropFirst(2))
        default:
            return false
        }
    }

    /// `parts` follow `modules/<first part of the submodule's name>`; a name
    /// may have more, which can't be told from folders.
    private func countsInSubmodule(_ parts: ArraySlice<Substring>) -> Bool {
        guard let last = parts.last,
              !parts.contains(where: { ["objects", "logs", "lfs", "hooks", "fsmonitor--daemon"].contains($0) }) else { return false }
        return last == "index" || last == "HEAD" || last == "packed-refs"
            || parts.dropLast().contains("refs") || parts.dropLast().contains("reftable")
    }

    private static func isReftable(_ name: String) -> Bool {
        name.hasPrefix("reftable/") && !name.hasSuffix(".lock")
    }
}
