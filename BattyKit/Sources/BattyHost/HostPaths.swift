// HostPaths.swift

import Foundation

/// The user's folders, for BattyHost only: it has no bundle identifier, which
/// is what the app's `UserDataFolders` goes by. In the executable and not in
/// its libraries, so a test process can't reach the user's files through it.
nonisolated enum HostPaths {
    static var applicationSupport: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }
}
