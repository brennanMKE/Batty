// LocalFolder.swift

import Foundation

/// A folder on this Mac. Code that reads this Mac's files or remembered
/// names, colors and symbols for a Tab takes this, not a `String`, because a
/// remote Tab reports a path on its server.
nonisolated struct LocalFolder: Hashable, Sendable {
    let path: String

    /// Only for a path known to be on this Mac; a Tab's folder comes from
    /// ``TabRuntime/localFolder``. Nil for a nil or empty path.
    init?(onThisMac path: String?) {
        guard let path, !path.isEmpty else { return nil }
        self.path = path
    }
}
