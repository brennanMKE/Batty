// GitWatchPlan.swift

import Foundation

/// The folders a local Git Status Pane watches. Paths are real paths, spelled
/// as the disk spells them, because FSEvents reports those.
public nonisolated enum GitWatchPlan: Sendable, Equatable {
    /// `gitFolder` holds the checkout's own `index` and `HEAD`, `commonFolder`
    /// the branches. They are one folder except in a linked worktree.
    case repository(top: String, gitFolder: String, commonFolder: String)
    /// No repository was found, and there is no `.git` here or above.
    case folder(String)

    /// Watched at the level of folders.
    public var filesRoot: String {
        switch self {
        case .repository(let top, _, _): return top
        case .folder(let path): return path
        }
    }

    /// Watched at the level of files, so that names can be told apart.
    public var gitRoots: [String] {
        guard case .repository(_, let gitFolder, let commonFolder) = self else { return [] }
        if GitWatchPath.relative(gitFolder, to: commonFolder) != nil { return [commonFolder] }
        return [commonFolder, gitFolder]
    }

    /// Left out of the files stream by FSEvents itself.
    public var filesExclusions: [String] {
        guard case .repository(let top, let gitFolder, let commonFolder) = self else { return [] }
        var folders: [String] = []
        for folder in [commonFolder, gitFolder] where !folders.contains(folder) {
            guard let inside = GitWatchPath.relative(folder, to: top), !inside.isEmpty else { continue }
            folders.append(folder)
        }
        return folders
    }

    /// Left out of the git stream by FSEvents itself, which takes at most 8.
    public var gitExclusions: [String] {
        guard case .repository(_, let gitFolder, let commonFolder) = self else { return [] }
        var folders = ["objects", "logs", "lfs", "hooks", "fsmonitor--daemon"].map { commonFolder + "/" + $0 }
        if gitFolder != commonFolder {
            folders += ["logs", "fsmonitor--daemon"].map { gitFolder + "/" + $0 }
        }
        return folders
    }
}

nonisolated enum GitWatchPath {
    static func trimmed(_ path: String) -> String {
        path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
    }

    /// `""` for the folder itself, nil when `path` lies outside it.
    static func relative(_ path: String, to folder: String) -> String? {
        if path == folder { return "" }
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil
    }
}
