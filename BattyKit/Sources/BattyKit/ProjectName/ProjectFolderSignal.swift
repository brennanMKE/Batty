// ProjectFolderSignal.swift

import Foundation

/// Whether a folder counts as a project for the settle pick (#0924, #0928):
/// it has a project file, it is a git root, or it is inside a git work tree.
/// Broader than `SessionSymbolConfidence.hasProjectSignal`, which #0725
/// keeps for its own per-`cd` symbol.
/// Reads the disk only through the `FolderDisk` it is given.
nonisolated enum ProjectFolderSignal {
    nonisolated struct Resolution: Equatable, Sendable {
        /// The folder the model is shown: the cwd when it has a project
        /// file, otherwise the git root.
        let root: String
        let gitRoot: String?
        let ruleID: String?
    }

    private static let maxWalkDepth = 64

    /// `cwdRule` is the rule that matches `cwd` itself, from its listing.
    static func resolve(cwd: String, home: String, ruleID cwdRule: String?, resolver: ProjectNameResolver.Resolver, disk: FolderDisk) -> Resolution? {
        let cwdPath = (cwd as NSString).standardizingPath
        let gitRoot = findGitRoot(from: cwdPath, home: home, disk: disk)
        if let cwdRule {
            return Resolution(root: cwd, gitRoot: gitRoot, ruleID: cwdRule)
        }
        guard let gitRoot else { return nil }
        let rootRule = gitRoot == cwdPath
            ? nil
            : resolver.matchedRuleID(entries: disk.list(gitRoot) ?? [])
        return Resolution(root: gitRoot == cwdPath ? cwd : gitRoot, gitRoot: gitRoot, ruleID: rootRule)
    }

    /// The walk lists nothing: for each ancestor it reads only the volume
    /// identifier and checks for `<ancestor>/.git`. The git root it finds
    /// is then listed, by `resolve` for its rule and by the model as the
    /// folder it is shown; that root is on the cwd's volume and adds no
    /// privacy scope beyond the cwd's own listing (#0674).
    /// The walk stops before home: a dotfiles repository at `~` would
    /// otherwise make every folder under it a project. It also stops at a
    /// volume boundary and never runs on a non-local volume, so it doesn't
    /// touch the network.
    private static func findGitRoot(from cwd: String, home: String, disk: FolderDisk) -> String? {
        let homePath = (home as NSString).standardizingPath
        guard cwd != homePath, cwd != "/" else { return nil }
        if hasGitEntry(cwd, disk: disk) { return cwd }
        guard let volume = disk.volume(cwd), volume.isLocal else { return nil }
        var current = cwd
        for _ in 0..<maxWalkDepth {
            let parent = (current as NSString).deletingLastPathComponent
            guard parent != current, parent != "/", parent != homePath, !parent.isEmpty else { return nil }
            guard disk.volume(parent) == volume else { return nil }
            if hasGitEntry(parent, disk: disk) { return parent }
            current = parent
        }
        return nil
    }

    /// A `.git` directory, or a `.git` file in a worktree or submodule.
    private static func hasGitEntry(_ folder: String, disk: FolderDisk) -> Bool {
        disk.stampIfThere((folder as NSString).appendingPathComponent(".git")) != nil
    }
}
