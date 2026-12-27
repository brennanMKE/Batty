// ExecutableFileMark.swift

import Darwin
import Foundation

/// The file that was at a path when a helper started, so the helper can tell
/// later that another one took its place. `ExecutableReplacementWatcher` can't
/// when a folder above the file is moved away: the file itself is unchanged.
public nonisolated struct ExecutableFileMark: Sendable {
    public let path: String
    private let file: File

    private struct File: Equatable {
        var device: dev_t
        var inode: ino_t

        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    /// Nil when there is no file at `path`.
    public init?(path: String) {
        guard let file = File(path: path) else { return nil }
        self.path = path
        self.file = file
    }

    /// False while nothing is at the path: nothing could be started instead.
    public var isReplaced: Bool {
        guard let current = File(path: path) else { return false }
        return current != file
    }
}
