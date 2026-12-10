// RemoteCreateMemory.swift

import Foundation

/// The server and folder last used to create a remote terminal from this
/// Mac, and the default server the user chose in Settings. Device state:
/// never synced.
nonisolated enum RemoteCreateMemory {
    static let lastServerPinKey = "co.sstools.Batty.remoteTerminals.lastServerPin"
    static let lastFolderByServerKey = "co.sstools.Batty.remoteTerminals.lastFolderByServer"

    static let defaultServerPinKey = "co.sstools.Batty.remoteTerminals.defaultServerPin"

    /// Nil for a missing or empty value, so an `@AppStorage` `""` reads as no default.
    static func defaultServerPin(_ defaults: UserDefaults) -> String? {
        guard let pin = defaults.string(forKey: defaultServerPinKey), !pin.isEmpty else { return nil }
        return pin
    }

    /// Nil or empty forgets the default.
    static func setDefaultServerPin(_ pin: String?, defaults: UserDefaults) {
        if let pin, !pin.isEmpty {
            if defaultServerPin(defaults) != pin { defaults.set(pin, forKey: defaultServerPinKey) }
        } else if defaults.object(forKey: defaultServerPinKey) != nil {
            defaults.removeObject(forKey: defaultServerPinKey)
        }
    }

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
