// RemoteProjectTabMemory.swift

import Foundation

/// Which saved Project Tab each of this Mac's remote terminals belongs to,
/// by server key pin. Device state, never synced. It finds a terminal whose
/// tag couldn't be written, or whose server has no tags. When a tag differs,
/// `SavedProjectTabs.owner` says which counts.
nonisolated final class RemoteProjectTabMemory: @unchecked Sendable {
    static let defaultsKey = "co.sstools.Batty.remoteTerminals.projectTabs"
    static let limitPerServer = 500

    private static let terminalKey = "terminal"
    private static let tabKey = "tab"

    private let lock = NSLock()
    private let defaults: UserDefaults
    /// Per pin, oldest first.
    private var servers: [String: [(terminalID: String, tabID: UUID)]]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let stored = defaults.dictionary(forKey: Self.defaultsKey) as? [String: [[String: String]]] ?? [:]
        servers = stored.mapValues { entries in
            entries.compactMap { entry in
                guard let terminalID = entry[Self.terminalKey], let tabID = entry[Self.tabKey].flatMap(UUID.init(uuidString:)) else { return nil }
                return (terminalID, tabID)
            }
        }
    }

    func tabID(pin: String, terminalID: String) -> UUID? {
        lock.withLock { servers[pin]?.last { $0.terminalID == terminalID }?.tabID }
    }

    /// Every saved Tab it has a terminal for, running or not.
    var tabIDs: Set<UUID> {
        lock.withLock { Set(servers.values.joined().map(\.tabID)) }
    }

    func remember(_ tabID: UUID, pin: String, terminalID: String) {
        lock.withLock {
            var entries = servers[pin] ?? []
            if let index = entries.firstIndex(where: { $0.terminalID == terminalID }) {
                guard entries[index].tabID != tabID else { return }
                entries.remove(at: index)
            }
            entries.append((terminalID, tabID))
            servers[pin] = Array(entries.suffix(Self.limitPerServer))
            let stored = servers.mapValues { $0.map { [Self.terminalKey: $0.terminalID, Self.tabKey: $0.tabID.uuidString.lowercased()] } }
            defaults.set(stored, forKey: Self.defaultsKey)
        }
    }
}
