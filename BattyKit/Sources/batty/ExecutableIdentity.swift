// ExecutableIdentity.swift

import Darwin
import Foundation

/// Tells a replaced file from the one that was there, also under the same version number.
nonisolated struct ExecutableIdentity: Equatable, Sendable {
    let device: Int64
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int

    /// Of the file that a link at `url` leads to; nil when there is none.
    static func read(_ url: URL) -> ExecutableIdentity? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return ExecutableIdentity(
            device: Int64(info.st_dev), inode: UInt64(info.st_ino), size: Int64(info.st_size),
            modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec)
    }
}
