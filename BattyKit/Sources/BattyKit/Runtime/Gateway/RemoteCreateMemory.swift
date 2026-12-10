// RemoteCreateMemory.swift

import Foundation

/// The server and folder last used to create a remote terminal from this
/// Mac. Device state: never synced.
nonisolated enum RemoteCreateMemory {
    static let lastServerPinKey = "co.sstools.Batty.remoteTerminals.lastServerPin"
    static let lastFolderByServerKey = "co.sstools.Batty.remoteTerminals.lastFolderByServer"

    static func lastServerPin(_ defaults: UserDefaults) -> String? {
        defaults.string(forKey: lastServerPinKey)
    }

    static func lastFolder(forPin pin: String, defaults: UserDefaults) -> String? {
        folders(defaults)[pin]
    }

    /// An empty or nil folder forgets the server's folder.
    static func record(pin: String, folder: String?, defaults: UserDefaults) {
        if lastServerPin(defaults) != pin {
            defaults.set(pin, forKey: lastServerPinKey)
        }
        var folders = folders(defaults)
        let before = folders
        folders[pin] = RemoteCreateRule.nonEmpty(folder)
        if folders != before {
            defaults.set(folders, forKey: lastFolderByServerKey)
        }
    }

    private static func folders(_ defaults: UserDefaults) -> [String: String] {
        defaults.dictionary(forKey: lastFolderByServerKey) as? [String: String] ?? [:]
    }
}
