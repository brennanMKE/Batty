// CallerFolder.swift

import Darwin
import Foundation

/// The folder this process runs in, as its user knows it.
nonisolated enum CallerFolder {
    /// `$PWD` when it names the working directory, since that keeps a link the user went through;
    /// the real path otherwise. A parent can leave an old `$PWD` behind.
    static func current(environment: [String: String], currentDirectory: String = FileManager.default.currentDirectoryPath) -> String {
        guard let shown = environment["PWD"], shown.hasPrefix("/"), let there = identity(shown), let here = identity(currentDirectory), there == here
        else { return currentDirectory }
        return shown
    }

    private static func identity(_ path: String) -> [UInt64]? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return [UInt64(bitPattern: Int64(info.st_dev)), info.st_ino]
    }
}
