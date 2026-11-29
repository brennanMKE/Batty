// WorkingDirectoryArgument.swift

import Foundation

/// `--cwd` resolution shared by `tab new`, `pane split` and `server start`.
nonisolated enum WorkingDirectoryArgument {
    enum Failure: Error, Equatable {
        case notADirectory(String)
    }

    /// Absolute, standardized path, or an error when it isn't an existing
    /// directory: libghostty would otherwise silently start the shell in
    /// its default directory.
    static func resolve(_ raw: String, currentDirectory: String) -> Result<String, Failure> {
        let expanded = (raw as NSString).expandingTildeInPath
        let url = expanded.hasPrefix("/")
            ? URL(fileURLWithPath: expanded)
            : URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: currentDirectory, isDirectory: true))
        let path = url.standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure(.notADirectory(path))
        }
        return .success(path)
    }
}
