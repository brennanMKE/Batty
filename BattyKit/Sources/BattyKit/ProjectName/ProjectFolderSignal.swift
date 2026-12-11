// ProjectFolderSignal.swift

import Foundation

/// Whether a folder counts as a project for the settle pick (#0924, #0928):
/// it has a project file, it is a git root, or it is inside a git work tree.
/// Broader than `SessionSymbolConfidence.hasProjectSignal`, which #0725
/// keeps for its own per-`cd` symbol.
enum ProjectFolderSignal {
    struct Resolution: Equatable {
        /// The folder the model is shown: the cwd when it has a project
        /// file, otherwise the git root.
        let root: String
        let gitRoot: String?
        let ruleID: String?
    }

    private static let maxWalkDepth = 64

    static func resolve(cwd: String, home: String, fileManager: FileManager = .default) -> Resolution? {
        let cwdPath = (cwd as NSString).standardizingPath
        let entries = (try? fileManager.contentsOfDirectory(atPath: cwdPath)) ?? []
        let cwdRule = ProjectNameResolver.shared.matchedRuleID(entries: entries)
        let gitRoot = findGitRoot(from: cwdPath, home: home, fileManager: fileManager)
        if let cwdRule {
            return Resolution(root: cwd, gitRoot: gitRoot, ruleID: cwdRule)
        }
        guard let gitRoot else { return nil }
        let rootRule = gitRoot == cwdPath
            ? nil
            : ProjectNameResolver.shared.matchedRuleID(entries: (try? fileManager.contentsOfDirectory(atPath: gitRoot)) ?? [])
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
    private static func findGitRoot(from cwd: String, home: String, fileManager: FileManager) -> String? {
        let homePath = (home as NSString).standardizingPath
        guard cwd != homePath, cwd != "/" else { return nil }
        if hasGitEntry(cwd, fileManager: fileManager) { return cwd }
        let values = try? URL(fileURLWithPath: cwd).resourceValues(forKeys: [.volumeIsLocalKey, .volumeIdentifierKey])
        guard values?.volumeIsLocal == true, let volume = values?.volumeIdentifier as? NSObject else { return nil }
        var current = cwd
        for _ in 0..<maxWalkDepth {
            let parent = (current as NSString).deletingLastPathComponent
            guard parent != current, parent != "/", parent != homePath, !parent.isEmpty else { return nil }
            let parentVolume = (try? URL(fileURLWithPath: parent).resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
            guard parentVolume == volume else { return nil }
            if hasGitEntry(parent, fileManager: fileManager) { return parent }
            current = parent
        }
        return nil
    }

    /// A `.git` directory, or a `.git` file in a worktree or submodule.
    private static func hasGitEntry(_ folder: String, fileManager: FileManager) -> Bool {
        fileManager.fileExists(atPath: (folder as NSString).appendingPathComponent(".git"))
    }
}
