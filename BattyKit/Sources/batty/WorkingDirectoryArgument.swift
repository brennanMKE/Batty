// WorkingDirectoryArgument.swift

import BattyCLICore
import Foundation

/// `--cwd` resolution shared by `tab new`, `pane split` and `server start`.
nonisolated enum WorkingDirectoryArgument {
    enum Failure: Error, Equatable {
        case empty
        case notADirectory(String)

        var message: String {
            switch self {
            case .empty: EmptyArgument.message("", "--cwd") ?? ""
            case let .notADirectory(path): "--cwd is not a directory: \(path)"
            }
        }
    }

    /// Absolute, standardized path, or an error when it isn't an existing
    /// directory: libghostty would otherwise silently start the shell in
    /// its default directory.
    static func resolve(_ raw: String, currentDirectory: String) -> Result<String, Failure> {
        guard let path = PathArgument.absolute(raw, currentDirectory: currentDirectory) else { return .failure(.empty) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure(.notADirectory(path))
        }
        return .success(path)
    }
}
