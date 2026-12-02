// UserToolPath.swift

import Foundation

/// A Finder- or Dock-launched app inherits launchd's `PATH`, which lacks the
/// package-manager directories where tools a child spawns (`git-lfs`, for one)
/// usually live. The directories are appended, not prepended, so whatever the
/// inherited `PATH` already resolves keeps resolving the same way.
public nonisolated enum UserToolPath {
    public static let standardDirectories = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
    static let defaultPATH = "/usr/bin:/bin:/usr/sbin:/sbin"

    public static func augmentedPATH(_ basePath: String?, appending directories: [String] = standardDirectories) -> String {
        let base = (basePath?.isEmpty ?? true) ? defaultPATH : basePath!
        var components = base.split(separator: ":", omittingEmptySubsequences: true).map(String.init)
        for directory in directories where !components.contains(directory) {
            components.append(directory)
        }
        return components.joined(separator: ":")
    }

    public static func environment(base: [String: String], appending directories: [String] = standardDirectories) -> [String: String] {
        var environment = base
        environment["PATH"] = augmentedPATH(base["PATH"], appending: directories)
        return environment
    }
}
