// PathArgument.swift

import Foundation

/// The one rule for a path on this Mac given on the command line.
public nonisolated enum PathArgument {
    /// Absolute and standardized, with `~` and `~name` expanded; nil for an
    /// empty or blank value, which would otherwise mean `currentDirectory`.
    public static func absolute(_ path: String, currentDirectory: String) -> String? {
        guard !EmptyArgument.isBlank(path) else { return nil }
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: currentDirectory, isDirectory: true)).standardizedFileURL.path
    }
}
