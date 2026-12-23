// RemoteCreateMemory.swift

import Foundation
import GatewayProtocol

/// The server and folder last used to create a remote terminal from this
/// Mac, the default server, whether any server was paired, and this Mac's own
/// server keys. Device state: never synced. The default
/// server's pin mirrors the default in this Mac's shared Belfry client
/// store, written from each `.servers` reply that says which it is.
nonisolated enum RemoteCreateMemory {
    static let lastServerPinKey = "co.sstools.Batty.remoteTerminals.lastServerPin"
    static let lastFolderByServerKey = "co.sstools.Batty.remoteTerminals.lastFolderByServer"

    static let hadPairedServersKey = "co.sstools.Batty.remoteTerminals.hadPairedServers"

    static let ownServerKeyHashesKey = "co.sstools.Batty.remoteTerminals.ownServerKeyHashes"

    static let defaultServerPinKey = GatewayPairedServer.defaultServerPinKey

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

    /// Mirrors the default from a `.servers` list. A list from a gateway that doesn't say
    /// which is the default (no server carries `isDefault`) leaves the mirror as it is.
    static func mirrorDefault(from list: [GatewayPairedServer], defaults: UserDefaults) {
        guard list.contains(where: { $0.isDefault != nil }) else { return }
        setDefaultServerPin(list.first { $0.isDefault == true }?.pin, defaults: defaults)
    }

    /// Whether the last list of paired servers this Mac loaded had any; nil
    /// when it never loaded one.
    static func hadPairedServers(_ defaults: UserDefaults) -> Bool? {
        defaults.object(forKey: hadPairedServersKey) as? Bool
    }

    static func setHadPairedServers(_ had: Bool, defaults: UserDefaults) {
        if hadPairedServers(defaults) != had { defaults.set(had, forKey: hadPairedServersKey) }
    }

    /// The key hashes this Mac's own Belfry has reported, also while it is quiet.
    static func ownServerKeyHashes(_ defaults: UserDefaults) -> Set<String> {
        Set(defaults.stringArray(forKey: ownServerKeyHashesKey) ?? [])
    }

    static func setOwnServerKeyHashes(_ hashes: Set<String>, defaults: UserDefaults) {
        guard ownServerKeyHashes(defaults) != hashes else { return }
        defaults.set(hashes.sorted(), forKey: ownServerKeyHashesKey)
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
